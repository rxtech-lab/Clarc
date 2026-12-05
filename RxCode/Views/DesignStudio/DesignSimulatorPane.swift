import AppKit
import RxCodeCore
import RxCodeDesignKit
import SwiftUI

protocol DesignSimulatorServing: Actor {
    func devices() async throws -> [DesignSimulatorDevice]
    func open(_ device: DesignSimulatorDevice) async throws
    func boot(_ device: DesignSimulatorDevice) async throws
    func load(_ version: DesignVersion, on device: DesignSimulatorDevice,
              status: @Sendable (DesignSimulatorStatus) async -> Void) async throws -> DesignSimulatorSession.Connection
    func display(_ connection: DesignSimulatorSession.Connection) async throws -> DesignPlayerRequest.Display
    func show(_ screenID: String, in connection: DesignSimulatorSession.Connection) async throws
}
extension DesignSimulatorSession: DesignSimulatorServing {}

@MainActor @Observable final class StudioSimulator {
    private let session: any DesignSimulatorServing
    private let targets = DesignTargetService()
    var devices: [DesignSimulatorDevice] = []
    var deviceID: String?
    var device: DesignSimulatorDevice? { devices.first { $0.id == deviceID } }
    var image: NSImage?
    var pixels = CGSize.zero
    var inputAvailable = false
    var listing = true
    var error: String?
    var screenID: String?
    var confirmed: DesignVersion?
    var lastConfirmed: DesignVersion?
    private var connection: DesignSimulatorSession.Connection?
    private var generation = UUID()
    private var previousCapture: Data?

    init() {
        #if DEBUG
        if AppSupport.isUnitTesting, ProcessInfo.processInfo.environment["RXCODE_DESIGN_SIM_FIXTURE"] == "1" {
            session = FixtureDesignSimulator()
            return
        }
        #endif
        session = DesignSimulatorSession()
    }

    func list() async {
        listing = true
        defer { listing = false }
        do {
            let inventory = try await session.devices()
            try Task.checkCancellation()
            devices = inventory
            if !inventory.contains(where: { $0.id == deviceID }) { deviceID = inventory.first(where: \.supported)?.id }
            error = nil
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }

    func boot(room: CodingPlanRoom) async {
        guard let device, device.supported, !device.booted else { return }
        room.designSimulatorStatus = .booting(device.name)
        do {
            try await session.boot(device)
            try Task.checkCancellation()
            await list()
            guard !Task.isCancelled, deviceID == device.id else { return }
            await open()
        } catch {
            if !Task.isCancelled { fail(error, room: room) }
        }
    }

    func open() async {
        guard let device else { return }
        do {
            try await session.open(device)
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }

    func stop(room: CodingPlanRoom) {
        generation = UUID()
        confirmed = nil
        connection = nil
        image = nil
        previousCapture = nil
        screenID = nil
        room.designSimulatorStatus = .idle
    }

    private func fail(_ error: Error, room: CodingPlanRoom) {
        self.error = error.localizedDescription
        confirmed = nil
        room.designSimulatorStatus = .failed(error.localizedDescription)
    }

    func watch(_ version: DesignVersion?, room: CodingPlanRoom) async {
        let run = UUID()
        generation = run
        if connection?.deviceID != deviceID { lastConfirmed = nil }
        connection = nil
        confirmed = nil
        previousCapture = nil
        image = nil
        screenID = nil
        guard let version, let device, device.booted, device.supported else {
            if room.designSimulatorStatus != .disconnected { room.designSimulatorStatus = .idle }
            return
        }
        error = nil
        room.designSimulatorStatus = .loading(version.number)
        inputAvailable = await targets.supportsMirrorInput(device.target)
        do {
            let loaded = try await session.load(version, on: device) { [self, room] status in
                await MainActor.run {
                    guard self.generation == run, !Task.isCancelled else { return }
                    room.designSimulatorStatus = status
                }
            }
            try Task.checkCancellation()
            guard generation == run, let displayed = room.designVersions.first(where: { $0.id == loaded.request.version }),
                  loaded.request.plan == room.plan.id else { return }
            connection = loaded
            lastConfirmed = displayed
            confirmed = displayed
            room.designSimulatorStatus = .viewing(displayed.number)
            await targets.invalidateDesignHierarchy()
            while !Task.isCancelled, generation == run {
                let display = try await session.display(loaded)
                guard display.loaded == loaded.request else { throw DesignFormatError("Another design is open in the player. Reconnect to reload this version.") }
                screenID = display.screenID
                #if DEBUG
                if session is FixtureDesignSimulator { try await Task.sleep(for: .milliseconds(250)); continue }
                #endif
                let data = try await targets.capture(device.target)
                try Task.checkCancellation()
                guard generation == run else { return }
                if data != previousCapture {
                    await targets.invalidateDesignHierarchy()
                    previousCapture = data
                    if let captured = NSImage(data: data), let rep = captured.representations.first {
                        pixels = CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
                        image = captured
                    }
                }
                try await Task.sleep(for: .milliseconds(650))
            }
        } catch {
            guard generation == run, !Task.isCancelled else { return }
            if let inventory = try? await session.devices(), inventory.first(where: { $0.id == device.id })?.booted != true {
                guard generation == run, !Task.isCancelled else { return }
                devices = inventory
                confirmed = nil
                room.designSimulatorStatus = .disconnected
            } else if generation == run, !Task.isCancelled { fail(error, room: room) }
        }
    }

    func show(_ screen: String) async {
        guard let connection, confirmed != nil else { return }
        do { try await session.show(screen, in: connection) } catch { self.error = error.localizedDescription }
    }

    func click(_ fraction: CGPoint, picking: Bool, selected: (DesignVersion, String?) -> Void) async {
        guard let device, let version = confirmed, let connection else { return }
        guard let display = try? await session.display(connection), display.loaded == connection.request else {
            confirmed = nil
            error = String(localized: "The player changed. Reconnect to confirm the design.")
            return
        }
        do {
            if picking {
                let id = try await targets.designNodeID(device.target, at: fraction, pixels: pixels)
                guard confirmed?.id == version.id, self.connection?.request == connection.request else { return }
                selected(version, id)
            } else if inputAvailable {
                try await targets.tap(device.target, at: fraction, pixels: pixels)
            }
        } catch {
            if picking && confirmed?.id == version.id { selected(version, nil) }
            else { self.error = error.localizedDescription }
        }
    }
}

struct DesignSimulatorPane: View {
    let simulator: StudioSimulator
    let room: CodingPlanRoom
    let interaction: DesignInteraction
    let retry: () -> Void
    let pick: (DesignVersion, String?) -> Void

    var body: some View {
        VStack(spacing: 10) {
            if let device = simulator.device {
                if device.booted {
                    HStack {
                        if !simulator.inputAvailable {
                            Text("Tap in the Simulator window. Install Maestro or idb to tap here.").font(.callout)
                        }
                        Spacer()
                        Button("Open in Simulator", systemImage: "arrow.up.forward.app") { Task { await simulator.open() } }
                    }.padding(.horizontal, 12)
                }
                if let image = simulator.image {
                    GeometryReader { proxy in
                        let scale = min(proxy.size.width / simulator.pixels.width, proxy.size.height / simulator.pixels.height)
                        let size = CGSize(width: simulator.pixels.width * scale, height: simulator.pixels.height * scale)
                        Image(nsImage: image).resizable().frame(width: size.width, height: size.height)
                            .contentShape(Rectangle())
                            .onTapGesture(coordinateSpace: .local) { point in
                                let select = interaction == .select || NSEvent.modifierFlags.contains(.option)
                                Task { await simulator.click(CGPoint(x: point.x / size.width, y: point.y / size.height), picking: select, selected: pick) }
                            }
                            .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                    }
                } else if !device.booted, device.supported {
                    ContentUnavailableView {
                        Label(device.name, systemImage: "iphone")
                    } actions: {
                        Button("Boot \(device.name)") { Task { await simulator.boot(room: room) } }
                            .disabled({ if case .booting = room.designSimulatorStatus { true } else { false } }())
                    }
                } else if !device.supported {
                    ContentUnavailableView("The design player requires iOS 26 or later.", systemImage: "iphone.slash")
                } else { Spacer() }
            } else if simulator.listing { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            else {
                ContentUnavailableView("No compatible simulators", systemImage: "ipad.and.iphone",
                                       description: Text("Install an iOS Simulator in Xcode → Settings → Components."))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .top) {
            if let error = simulator.error {
                VStack {
                    Text(error).font(.callout).textSelection(.enabled)
                    Button("Reconnect", action: retry)
                }.padding().background(.regularMaterial, in: .rect(cornerRadius: 10))
            } else if room.designSimulatorStatus == .disconnected {
                Button("Reconnect", action: retry).padding()
            }
        }
    }
}

