import RxCodeCore
import RxCodeSync
import SwiftUI
import UIKit

@MainActor @Observable
final class MobileAgentScreen {
    var status: ScreenShareStatePayload?
    var image: UIImage?
    private(set) var frameDisplayID: UInt32?
    var watching = false
    var error: String?
    private var frameSequence: UInt64 = 0
    private var inputSequence: UInt64 = 0
    @ObservationIgnored private var keepAliveTask: Task<Void, Never>?
    @ObservationIgnored private var inputQueue: AsyncStream<RemoteInputPayload>.Continuation?
    @ObservationIgnored private var inputSender: Task<Void, Never>?

    var hasControl: Bool {
        watching && status?.status == .active && status?.controlGranted == true && status?.sessionID != nil
    }

    func reset() {
        keepAliveTask?.cancel()
        keepAliveTask = nil
        stopSendingInput()
        frameDisplayID = nil
        watching = false
        status = nil
        image = nil
        frameSequence = 0
        inputSequence = 0
        error = nil
    }

    func start(state: MobileAppState, dimension: Int, motion: ScreenShareMotion = .dataSaver) {
        guard !watching else { return }
        reset()
        watching = true
        let tier = ScreenShareResolution(rawValue: dimension)
        keepAliveTask = Task {
            do {
                try await state.sendAgentPayload(.screenShareRequest(.init(
                    action: .start, sessionID: nil, maxDimension: tier?.rawValue, adaptiveResolution: tier == nil,
                    framesPerSecond: Double(motion.rawValue)
                )))
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(5))
                    guard let status else { error = "The Mac did not respond."; continue }
                    guard status.status == .active else { break }
                    try await state.sendAgentPayload(.screenShareRequest(.init(action: .keepAlive, sessionID: status.sessionID)))
                }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    func stop(state: MobileAppState) {
        let id = status?.sessionID
        let peer = state.pairedDesktopPubkey
        reset()
        if let id { Task { try? await state.client.send(.screenShareRequest(.init(action: .stop, sessionID: id)), toHex: peer) } }
    }

    func receive(_ next: ScreenShareStatePayload, state: MobileAppState) {
        guard watching else {
            if next.status == .active, let sessionID = next.sessionID {
                Task { try? await state.sendAgentPayload(.screenShareRequest(.init(action: .stop, sessionID: sessionID))) }
            }
            return
        }
        if let id = status?.sessionID, next.sessionID != id { return }
        status = next
        if next.status != .active || (next.activeDisplayID != nil && next.activeDisplayID != frameDisplayID) {
            image = nil
            frameDisplayID = nil
        }
        if !hasControl {
            stopSendingInput()
        } else if inputQueue == nil {
            // The Mac discards out-of-order sequence numbers. Send taps and keystrokes in one stream.
            let (events, queue) = AsyncStream<RemoteInputPayload>.makeStream()
            inputQueue = queue
            inputSender = Task { [client = state.client, peer = state.pairedDesktopPubkey] in
                for await event in events {
                    guard !Task.isCancelled else { return }
                    try? await client.send(.remoteInput(event), toHex: peer)
                }
            }
        }
    }

    func receive(_ frame: ScreenFramePayload, state: MobileAppState) {
        guard watching, status?.status == .active, status?.sessionID == frame.sessionID, frame.seq > frameSequence else { return }
        frameSequence = frame.seq

        Task { try? await state.sendAgentPayload(.screenFrameAck(.init(sessionID: frame.sessionID, seq: frame.seq))) }
        guard status?.activeDisplayID == nil || status?.activeDisplayID == frame.displayID else { return }
        image = UIImage(data: frame.jpeg)
        frameDisplayID = frame.displayID
    }

    private func stopSendingInput() {
        inputSender?.cancel()
        inputQueue?.finish()
        inputSender = nil
        inputQueue = nil
    }

    func input(_ kind: RemoteInputPayload.Kind, x: Double? = nil, y: Double? = nil,
               text: String? = nil, key: String? = nil) {
        guard hasControl, image != nil, let frameDisplayID, let id = status?.sessionID, let inputQueue else { return }
        inputSequence += 1
        let event = RemoteInputPayload(sessionID: id, seq: inputSequence, kind: kind, displayID: frameDisplayID, x: x, y: y, text: text, key: key)
        inputQueue.yield(event)
    }

    func insertText(_ text: String) {
        switch text {
        case "\n", "\r", "\r\n": input(.key, key: "return")
        case "\t": input(.key, key: "tab")
        default:
            var remaining = text[...]
            while !remaining.isEmpty {
                let chunk = remaining.prefix(RemoteInputPayload.textLimit)
                input(.text, text: String(chunk))
                remaining = remaining[chunk.endIndex...]
            }
        }
    }
}

struct MobileAgentScreenView: View {
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("remoteScreenResolution") private var preferredDimension = 0
    @AppStorage("remoteScreenMotion") private var preferredMotion = ScreenShareMotion.dataSaver
    @State private var showingResolution = false
    @State private var resolutionError: String?
    @State private var showingDisplays = false
    @State private var selectionError: String?
    @State private var showingKeyboard = false
    private var screen: MobileAgentScreen { state.agentScreen }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            screenContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea(.container)
        }
        .overlay(alignment: .top) { topControls }
        .overlay(alignment: .bottom) {
            if screen.hasControl { controlActions }
        }
        .sheet(isPresented: $showingResolution) { resolutionSheet }
        .alert("Couldn’t Change Stream Quality", isPresented: Binding(
            get: { resolutionError != nil }, set: { if !$0 { resolutionError = nil } }
        )) {
            Button("OK") { resolutionError = nil }
        } message: { Text(resolutionError ?? "") }
        .sheet(isPresented: $showingDisplays) {
            NavigationStack {
                List(screen.status?.displays ?? []) { display in
                    Button {
                        MobileHaptics.buttonTap()
                        showingDisplays = false
                        guard let session = screen.status?.sessionID else { return }
                        Task {
                            do {
                                try await state.sendAgentPayload(.screenShareRequest(.init(
                                    action: .selectDisplay, sessionID: session, displayID: display.id
                                )))
                            } catch { selectionError = error.localizedDescription }
                        }
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(display.name)
                                Text("\(display.width) × \(display.height)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if display.id == screen.status?.activeDisplayID {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    .accessibilityAddTraits(display.id == screen.status?.activeDisplayID ? .isSelected : [])
                }
                .navigationTitle("Choose Display")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { showingDisplays = false }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
        .alert("Couldn’t Switch Display", isPresented: Binding(get: { selectionError != nil }, set: { if !$0 { selectionError = nil } })) {
            Button("OK") { selectionError = nil }
        } message: { Text(selectionError ?? "") }
        .background {
            if screen.hasControl && showingKeyboard {
                MobileRemoteKeyboard(
                    onText: screen.insertText,
                    onDelete: { screen.input(.key, key: "delete") },
                    onDismiss: { showingKeyboard = false }
                )
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote-mac-viewer")
        .tint(.white)
        .preferredColorScheme(.dark)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onChange(of: screen.hasControl) { _, granted in showingKeyboard = granted }
        .onAppear { screen.start(state: state, dimension: preferredDimension, motion: preferredMotion) }
        .onChange(of: scenePhase) { _, phase in if phase == .background { dismiss() } }
    }

    @ViewBuilder
    private var screenContent: some View {
        if let image = screen.image {
            MobileZoomableImage(image: image, label: String(localized: "Mac Screen"), onTap: sendClick)
                .id(screen.frameDisplayID)
        } else if let message = screen.status?.message ?? screen.error {
            ContentUnavailableView("Screen Unavailable", systemImage: "display", description: Text(message))
        } else {
            switch screen.status?.status {
            case .stopped: ContentUnavailableView("Screen Sharing Ended", systemImage: "display")
            case .denied, .failed: ContentUnavailableView("Screen Unavailable", systemImage: "display")
            default: ProgressView("Connecting to Mac…")
            }
        }
    }

    private func sendClick(_ point: CGPoint) {
        guard screen.hasControl else { return }
        MobileHaptics.buttonTap()
        screen.input(.click, x: Double(point.x), y: Double(point.y))
    }

    private var topControls: some View {
        HStack(spacing: 8) {
            Button("Close Mac Screen", systemImage: "xmark") {
                MobileHaptics.buttonTap()
                dismiss()
            }
            .labelStyle(.iconOnly)
            .buttonBorderShape(.circle)
            Spacer()
            if screen.status?.status == .active, screen.status?.captureMaxDimension != nil {
                Button("Stream Quality", systemImage: "slider.horizontal.3") {
                    MobileHaptics.buttonTap()
                    showingResolution = true
                }
                .labelStyle(.iconOnly)
                .buttonBorderShape(.circle)
            }
            if let status = screen.status, status.status == .active, status.displays.count > 1 {
                Button("Choose Display", systemImage: "display.2") {
                    MobileHaptics.buttonTap()
                    showingDisplays = true
                }
                .labelStyle(.iconOnly)
                .buttonBorderShape(.circle)
            }
            if !screen.hasControl && screen.status?.status == .active && state.agentHub.remoteAccess.allowsControl {
                Button("Control", systemImage: "cursorarrow.click") {
                    sendControlRequest(.requestControl)
                }
            }
        }
        .buttonStyle(.glass)
        .controlSize(.large)
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }

    private var resolutionSheet: some View {
        NavigationStack {
            List {
                if screen.status?.targetFramesPerSecond != nil {
                    Section("Frame Rate") {
                        ForEach(ScreenShareMotion.allCases, id: \.rawValue) { mode in
                            Button {
                                applySettings(dimension: 0, motion: mode)
                            } label: {
                                HStack {
                                    Text(mode == .smooth ? "Smooth" : "Data Saver")
                                    Spacer()
                                    Text("\(mode.rawValue) FPS").foregroundStyle(.secondary)
                                    if preferredMotion == mode { Image(systemName: "checkmark") }
                                }
                            }
                            .accessibilityIdentifier("remote-frame-rate-\(mode.rawValue)")
                            .accessibilityAddTraits(preferredMotion == mode ? .isSelected : [])
                        }
                    }
                }
                Section {
                    resolutionRow("Auto", dimension: 0)
                    ForEach(ScreenShareResolution.allCases, id: \.rawValue) { tier in
                        resolutionRow(tier.label, dimension: tier.rawValue)
                    }
                    if let image = screen.image?.cgImage {
                        LabeledContent("Current Frame", value: "\(image.width) × \(image.height)")
                    }
                } header: {
                    Text("Resolution")
                } footer: {
                    Text("Auto adjusts the stream resolution as your connection speed changes.")
                }
            }
            .navigationTitle("Stream Quality")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { showingResolution = false }
                }
            }
        }
        .presentationDetents([.large])
    }

    private func resolutionRow(_ title: LocalizedStringKey, dimension: Int) -> some View {
        Button {
            applySettings(dimension: dimension, motion: preferredMotion)
        } label: {
            HStack {
                Text(title)
                Spacer()
                if preferredDimension == dimension { Image(systemName: "checkmark") }
            }
        }
        .accessibilityAddTraits(preferredDimension == dimension ? .isSelected : [])
    }

    private func applySettings(dimension: Int, motion: ScreenShareMotion) {
        guard let session = screen.status?.sessionID else { return }
        MobileHaptics.buttonTap()
        showingResolution = false
        let tier = ScreenShareResolution(rawValue: dimension)
        Task {
            do {
                try await state.sendAgentPayload(.screenShareRequest(.init(
                    action: .setResolution, sessionID: session, maxDimension: tier?.rawValue,
                    adaptiveResolution: tier == nil, framesPerSecond: Double(motion.rawValue)
                )))
                preferredDimension = dimension
                preferredMotion = motion
            } catch { resolutionError = error.localizedDescription }
        }
    }

    private var controlActions: some View {
        HStack(spacing: 8) {
            Button(showingKeyboard ? "Hide Keyboard" : "Show Keyboard",
                   systemImage: showingKeyboard ? "keyboard.chevron.compact.down" : "keyboard") {
                MobileHaptics.buttonTap()
                showingKeyboard.toggle()
            }
            .labelStyle(.iconOnly)
            .buttonBorderShape(.circle)
            Button {
                sendControlRequest(.releaseControl)
            } label: {
                Label {
                    Text("screen.control.release", tableName: nil, comment: "Button to give up remote control of the Mac.")
                } icon: {
                    Image(systemName: "hand.raised")
                }
            }
        }
        .buttonStyle(.glass)
        .controlSize(.large)
        .padding(.bottom, 8)
    }

    private func sendControlRequest(_ action: ScreenShareRequestPayload.Action) {
        MobileHaptics.buttonTap()
        let request = ScreenShareRequestPayload(action: action, sessionID: screen.status?.sessionID)
        Task { try? await state.sendAgentPayload(.screenShareRequest(request)) }
    }
}

private extension ScreenShareResolution {
    var label: LocalizedStringKey {
        switch self {
        case .hd: "720p"
        case .fullHD: "1080p"
        case .quadHD: "1440p"
        case .ultraHD: "4K"
        }
    }
}
