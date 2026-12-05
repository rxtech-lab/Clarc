import Foundation
import RxCodeCore

nonisolated enum DesignSimulatorStatus: Equatable {
    case idle, booting(String), installingPlayer, loading(Int), viewing(Int), disconnected, failed(String)
    var label: String? {
        switch self {
        case .idle: nil
        case .booting(let name): String(localized: "Booting \(name)…")
        case .installingPlayer: String(localized: "Installing player…")
        case .loading(let n): String(localized: "Loading v\(n)… Tap Open in Simulator if prompted.")
        case .viewing(let n): String(localized: "Simulator: Viewing v\(n)")
        case .disconnected: String(localized: "Simulator disconnected")
        case .failed: String(localized: "Simulator setup failed")
        }
    }
}

nonisolated struct DesignSimulatorDevice: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let runtime: String
    let booted: Bool
    let supported: Bool
    var target: DesignTarget { .init(platform: .iOS, identifier: id, name: name) }
}

actor DesignSimulatorSession {
    struct Connection: Sendable {
        let deviceID: String
        let request: DesignPlayerRequest
        let documents: URL
    }
    typealias Run = @Sendable ([String], Int) async throws -> Data
    private let run: Run
    private let player: URL?
    private let acknowledgmentTimeout: Duration

    init(player: URL? = Bundle.main.url(forResource: "RxCodeDesignPlayer", withExtension: "app"),
         acknowledgmentTimeout: Duration = .seconds(60),
         run: @escaping Run = { args, timeout in try await DesignCommand.run("/usr/bin/xcrun", ["simctl"] + args, timeout: timeout) }) {
        self.player = player
        self.acknowledgmentTimeout = acknowledgmentTimeout
        self.run = run
    }

    func devices() async throws -> [DesignSimulatorDevice] {
        async let deviceData = run(["list", "devices", "--json"], 25)
        async let runtimeData = run(["list", "runtimes", "--json"], 25)
        let groups = try await JSONDecoder().decode(JSONValue.self, from: deviceData)["devices"]?.objectValue ?? [:]
        let runtimes = try await JSONDecoder().decode(JSONValue.self, from: runtimeData)["runtimes"]?.arrayValue ?? []
        var found: [DesignSimulatorDevice] = []
        for runtime in runtimes {
            guard let id = runtime["identifier"]?.stringValue, id.contains(".iOS-"), runtime["isAvailable"]?.boolValue == true,
                  let version = runtime["version"]?.stringValue, let major = Int(version.split(separator: ".").first ?? "") else { continue }
            for device in groups[id]?.arrayValue ?? [] {
                let type = device["deviceTypeIdentifier"]?.stringValue ?? ""
                guard (type.contains(".iPhone-") || type.contains(".iPad-")), !type.contains("iPhone-Duo"),
                      device["isAvailable"]?.boolValue == true, let udid = device["udid"]?.stringValue,
                      let name = device["name"]?.stringValue else { continue }
                found.append(.init(id: udid, name: name, runtime: version, booted: device["state"]?.stringValue == "Booted", supported: major >= 26))
            }
        }
        return found.sorted { lhs, rhs in
            if lhs.booted != rhs.booted { return lhs.booted }
            if lhs.name != rhs.name { return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending }
            return lhs.id < rhs.id
        }
    }

    func open(_ device: DesignSimulatorDevice) async throws {
        let output = try await DesignCommand.run("/usr/bin/xcode-select", ["--print-path"])
        let path = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let arguments = try Self.openArguments(for: device.id, developerDirectory: URL(filePath: path, directoryHint: .isDirectory))
        _ = try await DesignCommand.run("/usr/bin/open", arguments)
    }

    static func openArguments(for deviceID: String, developerDirectory: URL) throws -> [String] {
        let hub = developerDirectory.deletingLastPathComponent().appending(path: "Applications/DeviceHub.app")
        if FileManager.default.fileExists(atPath: hub.path) {
            let url = URL(string: "devices://device/open")!.appending(queryItems: [.init(name: "id", value: deviceID)])
            return ["-a", hub.path, url.absoluteString]
        }
        let simulator = developerDirectory.appending(path: "Applications/Simulator.app")
        guard FileManager.default.fileExists(atPath: simulator.path) else {
            throw DesignFormatError("Could not find Device Hub or Simulator in the selected Xcode installation (\(developerDirectory.path)). Check Xcode → Settings → Locations → Command Line Tools.")
        }
        return ["-a", simulator.path, "--args", "-CurrentDeviceUDID", deviceID]
    }

    func boot(_ device: DesignSimulatorDevice) async throws {
        guard device.supported else { throw DesignFormatError("The design player requires iOS 26 or later.") }
        _ = try await run(["bootstatus", device.id, "-b"], 150)
    }

    private func container(_ device: String, _ kind: String) async throws -> URL {
        let data = try await run(["get_app_container", device, DesignPlayerRequest.bundleID, kind], 25)
        let path = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.hasPrefix("/") else { throw DesignFormatError("The simulator did not return the player's container.") }
        return URL(fileURLWithPath: path)
    }

    private func sameBuild(_ a: URL, _ b: URL) -> Bool {
        guard let first = Bundle(url: a), let second = Bundle(url: b),
              let number = first.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              number == second.object(forInfoDictionaryKey: "CFBundleVersion") as? String else { return false }
        // Local builds can reuse a build number. The signature seals resources including the Debug dylib.
        guard let executable = first.executableURL, let installed = second.executableURL else { return false }
        return FileManager.default.contentsEqual(atPath: executable.path, andPath: installed.path)
            && FileManager.default.contentsEqual(atPath: a.appending(path: "_CodeSignature/CodeResources").path,
                                                 andPath: b.appending(path: "_CodeSignature/CodeResources").path)
    }

    func load(_ version: DesignVersion, on device: DesignSimulatorDevice,
              status: @Sendable (DesignSimulatorStatus) async -> Void) async throws -> Connection {
        guard device.supported, device.booted else { throw DesignFormatError("Boot a supported iOS Simulator to load this version.") }
        guard let player else { throw DesignFormatError("The bundled Design Player could not be found.") }
        let installed = try? await container(device.id, "app")
        if installed.map({ sameBuild($0, player) }) != true {
            try Task.checkCancellation()
            await status(.installingPlayer)
            _ = try await run(["install", device.id, player.path], 90)
        }
        try Task.checkCancellation()
        await status(.loading(version.number))
        let request = DesignPlayerRequest(plan: version.planID, version: version.id)
        let documents = try await container(device.id, "data").appending(path: "Documents")
        try FileManager.default.createDirectory(at: request.directory(in: documents), withIntermediateDirectories: true)
        try version.data.write(to: request.designFile(in: documents), options: .atomic)
        _ = try await run(["openurl", device.id, request.url.absoluteString], 30)
        let ack = request.acknowledgment(in: documents)
        defer { try? FileManager.default.removeItem(at: ack) }
        let deadline = ContinuousClock.now.advanced(by: acknowledgmentTimeout)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if let data = try? Data(contentsOf: ack), (try? JSONDecoder().decode(DesignPlayerRequest.self, from: data)) == request {
                return Connection(deviceID: device.id, request: request, documents: documents)
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw DesignFormatError("The player did not confirm v\(version.number) in time. Open the simulator window, accept the Design Player prompt if shown, then reconnect.")
    }

    func display(_ connection: Connection) throws -> DesignPlayerRequest.Display {
        let data = try Data(contentsOf: DesignPlayerRequest.displayFile(in: connection.documents))
        return try JSONDecoder().decode(DesignPlayerRequest.Display.self, from: data)
    }

    func show(_ screenID: String, in connection: Connection) async throws {
        var components = URLComponents(url: connection.request.url, resolvingAgainstBaseURL: false)!
        components.queryItems?.append(.init(name: "screen", value: screenID))
        guard let url = components.url else { throw DesignFormatError("Invalid screen address.") }
        _ = try await run(["openurl", connection.deviceID, url.absoluteString], 25)
    }
}

