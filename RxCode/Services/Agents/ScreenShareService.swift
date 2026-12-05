import Foundation
import RxCodeCore
import RxCodeSync
import ScreenCaptureKit

/// A viewer is bound to one authenticated pairing and a fresh session ID.
@MainActor
final class ScreenShareService {
    private var peer: String?
    private var session: UUID?
    private var displayID: UInt32?
    private var displays: [ScreenShareDisplay] = []
    private var granted = false
    private var inputSequence: UInt64 = 0
    private var acknowledged: UInt64 = 0
    private var sizing = ScreenShareFrameSizing(request: .init(action: .start))
    private var pendingSample: (seq: UInt64, sent: ContinuousClock.Instant)?
    private var lastContact = Date.distantPast
    private var captureTask: Task<Void, Never>?
    private var inputTask: Task<Void, Never>?
    private var policy = AgentRemoteAccessPolicy()

    func apply(_ policy: AgentRemoteAccessPolicy) {
        self.policy = policy
        if !policy.allowsViewing { stop() }
        else if !policy.allowsControl && granted {
            granted = false
            inputTask?.cancel()
            publishState()
        }
    }

    func stop(message: String? = nil) {
        captureTask?.cancel()
        inputTask?.cancel()
        if let peer, let session {
            let state = ScreenShareStatePayload(sessionID: session, status: message == nil ? .stopped : .failed, message: message)
            Task { await MobileSyncService.shared.send(.screenShareState(state), toHex: peer) }
        }
        session = nil
        peer = nil
        granted = false
    }

    private func publishState() {
        guard let peer, let session else { return }
        let state = ScreenShareStatePayload(sessionID: session, status: .active, controlGranted: granted, displays: displays, activeDisplayID: displayID, captureMaxDimension: sizing.maxDimension, targetFramesPerSecond: sizing.framesPerSecond)
        Task { await MobileSyncService.shared.send(.screenShareState(state), toHex: peer) }
    }

    @discardableResult
    private func refreshDisplays(preferred: UInt32? = nil) -> Bool {
        let available = ComputerControl.displays().map {
            ScreenShareDisplay(id: $0.id, name: $0.name, width: Int($0.frame.width), height: Int($0.frame.height))
        }
        let selected = [preferred, displayID].compactMap { $0 }.first { id in
            available.contains { $0.id == id }
        } ?? available.first?.id
        let changed = displays != available || displayID != selected
        if selected != displayID { inputTask?.cancel() }
        displays = available
        displayID = selected
        return changed
    }

    func handle(_ request: ScreenShareRequestPayload, from sender: String) async {
        if request.action == .start {
            guard policy.allowsViewing, ComputerControl.hasScreenRecordingAccess, peer == nil || peer == sender else {
                await MobileSyncService.shared.send(.screenShareState(.init(sessionID: nil, status: .denied,
                    message: "Enable screen sharing and Screen Recording permission on the Mac, and close any other viewer.")), toHex: sender)
                return
            }
            stop()
            let id = UUID()
            peer = sender
            session = id
            displayID = nil
            refreshDisplays(preferred: request.displayID)
            inputSequence = 0
            acknowledged = 0
            pendingSample = nil
            sizing = ScreenShareFrameSizing(request: request)
            lastContact = .now
            captureTask = Task { await capture(sessionID: id, peer: sender) }
            publishState()
            return
        }
        guard peer == sender, let session, request.sessionID == session else { return }
        lastContact = .now
        switch request.action {
        case .stop: stop()
        case .setResolution:
            sizing = ScreenShareFrameSizing(request: request)
            pendingSample = nil
            publishState()
        case .selectDisplay:
            refreshDisplays(preferred: request.displayID)
            publishState()
        case .keepAlive:
            if refreshDisplays() { publishState() }
        case .requestControl, .releaseControl:
            granted = request.action == .requestControl && policy.allowsControl && ComputerControl.hasAccessibilityAccess()
            if !granted { inputTask?.cancel() }
            publishState()
        default: break
        }
    }

    func acknowledge(_ ack: ScreenFrameAckPayload, from sender: String) {
        guard peer == sender, session == ack.sessionID else { return }
        acknowledged = max(acknowledged, ack.seq)
        if let sample = pendingSample, sample.seq <= ack.seq {
            pendingSample = nil
            recordDelivery(sample.sent.duration(to: .now))
        }
    }

    private func recordDelivery(_ duration: Duration) {
        let previous = sizing.maxDimension
        sizing.recordDelivery(duration)
        if previous != sizing.maxDimension { publishState() }
    }

    private func capture(sessionID: UUID, peer: String) async {
        var sequence: UInt64 = 0
        var stream: SCStream?
        var source: ScreenShareCapture?
        var activeDisplay: UInt32?
        var activeDimension = 0
        var activeFPS = 0
        var lastSent = ContinuousClock.now
        defer {
            if let stream { Task { try? await stream.stopCapture() } }
        }
        do {
            while !Task.isCancelled && session == sessionID {
                let tick = ContinuousClock.now
                guard MobileSyncService.shared.isPairedPeer(peer), Date.now.timeIntervalSince(lastContact) < 15 else { stop(); return }
                guard let target = displayID else { throw ComputerControl.ControlError.displayUnavailable }
                let fps = sizing.framesPerSecond
                let dimension = sizing.maxDimension
                let changed = activeDisplay != target || activeDimension != dimension || activeFPS != fps
                if changed {
                    if let previous = stream {
                        stream = nil
                        try? await previous.stopCapture()
                    }
                    try Task.checkCancellation()
                    let next = ScreenShareCapture(quality: fps == 30 ? 0.65 : 0.48)
                    do {
                        stream = try await next.start(displayID: target, maxDimension: dimension, fps: fps)
                    } catch {
                        guard session == sessionID, !Task.isCancelled else { return }
                        if refreshDisplays() { publishState() }
                        if displayID != nil && target != displayID { continue }
                        throw error
                    }
                    source = next
                    activeDisplay = target
                    activeDimension = dimension
                    activeFPS = fps
                    continue
                }

                let timedOut = lastSent.duration(to: tick) >= .seconds(2)
                if let sample = pendingSample, sample.sent.duration(to: tick) >= .seconds(2) {
                    pendingSample = nil
                    recordDelivery(sample.sent.duration(to: tick))
                }
                // A small pipeline lets Smooth span a relay round trip without building a backlog.
                let window: UInt64 = fps == 30 ? 4 : 1
                if sequence - min(sequence, acknowledged) < window || timedOut {
                    let latest: ScreenShareCapture.Frame?
                    do {
                        latest = try source?.latest(resend: timedOut)
                    } catch {
                        if refreshDisplays() { publishState() }
                        if displayID != nil && target != displayID { continue }
                        throw error
                    }
                    if let frame = latest {
                        sequence += 1
                        lastSent = tick
                        if pendingSample == nil { pendingSample = (sequence, tick) }
                        await MobileSyncService.shared.send(.screenFrame(.init(sessionID: sessionID, seq: sequence,
                            displayID: target, jpeg: frame.jpeg, width: frame.width, height: frame.height)), toHex: peer)
                    }
                }
                try await Task.sleep(until: tick + .seconds(1.0 / Double(fps)), clock: .continuous)
            }
        } catch {
            if session == sessionID { stop(message: error.localizedDescription) }
        }
    }

    func input(_ event: RemoteInputPayload, from sender: String) {
        guard granted, peer == sender, session == event.sessionID, event.seq > inputSequence, event.isWellFormed,
              let displayID, event.displayID == nil || event.displayID == displayID else { return }
        inputSequence = event.seq
        let previous = inputTask
        inputTask = Task {
            await previous?.value
            guard !Task.isCancelled, granted, self.displayID == displayID, session == event.sessionID, MobileSyncService.shared.isPairedPeer(sender) else { return }
            do {
                let display = try await ComputerControl.display(id: displayID)
                guard !Task.isCancelled, granted, self.displayID == displayID, session == event.sessionID else { return }
                let point = ComputerControl.point(fractionX: event.x ?? 0.5, y: event.y ?? 0.5, in: display.frame)
                switch event.kind {
                case .click: try await ComputerControl.click(at: point)
                case .doubleClick: try await ComputerControl.click(at: point, count: 2)
                case .rightClick: try await ComputerControl.click(at: point, button: .right)
                case .move: try ComputerControl.move(to: point)
                case .drag:
                    let end = ComputerControl.point(fractionX: event.toX ?? 0, y: event.toY ?? 0, in: display.frame)
                    try await ComputerControl.drag(from: point, to: end)
                case .scroll: try await ComputerControl.scroll(at: point, dx: Int32(event.deltaX ?? 0), dy: Int32(event.deltaY ?? 0))
                case .text: try await ComputerControl.type(event.text ?? "")
                case .key: try ComputerControl.press(event.key ?? "")
                case .unsupported: break
                }
            } catch { if !Task.isCancelled, self.displayID == displayID, session == event.sessionID { stop(message: error.localizedDescription) } }
        }
    }
}
