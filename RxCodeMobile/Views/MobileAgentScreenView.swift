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
    private var frameSequence: UInt64 = 0
    private var inputSequence: UInt64 = 0
    @ObservationIgnored private var inputQueue: AsyncStream<RemoteInputPayload>.Continuation?
    @ObservationIgnored private var inputSender: Task<Void, Never>?

    var hasControl: Bool {
        watching && status?.status == .active && status?.controlGranted == true && status?.sessionID != nil
    }

    func reset() {
        stopSendingInput()
        frameDisplayID = nil
        watching = false
        status = nil
        image = nil
        frameSequence = 0
        inputSequence = 0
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
    @State private var showingDisplays = false
    @State private var selectionError: String?
    @State private var showingKeyboard = false
    @State private var error: String?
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
        .preferredColorScheme(.dark)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onChange(of: screen.hasControl) { _, granted in showingKeyboard = granted }
        .task {
            screen.reset()
            screen.watching = true
            do {
                try await state.sendAgentPayload(.screenShareRequest(.init(action: .start)))
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(5))
                    guard let status = screen.status else { error = "The Mac did not respond."; continue }
                    guard status.status == .active else { break }
                    try await state.sendAgentPayload(.screenShareRequest(.init(action: .keepAlive, sessionID: status.sessionID)))
                }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
        .onChange(of: scenePhase) { _, phase in if phase == .background { dismiss() } }
        .onDisappear {
            let id = screen.status?.sessionID
            let peer = state.pairedDesktopPubkey
            screen.reset()
            if let id { Task { try? await state.client.send(.screenShareRequest(.init(action: .stop, sessionID: id)), toHex: peer) } }
        }
    }

    @ViewBuilder
    private var screenContent: some View {
        if let image = screen.image {
            MobileZoomableImage(image: image, label: String(localized: "Mac Screen"), onTap: sendClick)
                .id(screen.frameDisplayID)
        } else if let message = screen.status?.message ?? error {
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
