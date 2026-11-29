import AVFAudio
import CallKit
import RxCodeSync
@preconcurrency import WebRTC

@MainActor
protocol MobileCallReporting: AnyObject {
    var coordinator: MobileCallCoordinator? { get set }
    func request(_ action: CXCallAction, completion: @escaping (Error?) -> Void)
    func reportIncoming(_ id: UUID, title: String, completion: @escaping (Error?) -> Void)
    func connecting(_ id: UUID, title: String)
    func connected(_ id: UUID)
    func ended(_ id: UUID, reason: VoiceCallEndReason)
}

@MainActor
final class MobileCallSystem: NSObject, MobileCallReporting, @preconcurrency CXProviderDelegate {
    private let provider: CXProvider
    private let controller = CXCallController()
    weak var coordinator: MobileCallCoordinator?
    private var audioOwner: UUID?
    private var activeAudioOwner: UUID?

    override init() {
        let config = CXProviderConfiguration()
        config.supportsVideo = false
        config.maximumCallGroups = 1
        config.maximumCallsPerCallGroup = 1
        config.supportedHandleTypes = [.generic]
        provider = CXProvider(configuration: config)
        super.init()
        provider.setDelegate(self, queue: .main)
    }

    func request(_ action: CXCallAction, completion: @escaping (Error?) -> Void) {
        controller.request(CXTransaction(action: action)) { error in Task { @MainActor in completion(error) } }
    }
    private func update(_ title: String) -> CXCallUpdate {
        let update = CXCallUpdate()
        update.localizedCallerName = title
        update.remoteHandle = CXHandle(type: .generic, value: title)
        update.hasVideo = false
        update.supportsDTMF = false
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        return update
    }
    func reportIncoming(_ id: UUID, title: String, completion: @escaping (Error?) -> Void) {
        provider.reportNewIncomingCall(with: id, update: update(title)) { error in Task { @MainActor in completion(error) } }
    }
    func connecting(_ id: UUID, title: String) {
        provider.reportCall(with: id, updated: update(title))
        provider.reportOutgoingCall(with: id, startedConnectingAt: .now)
    }
    func connected(_ id: UUID) { provider.reportOutgoingCall(with: id, connectedAt: .now) }
    func ended(_ id: UUID, reason: VoiceCallEndReason) {
        if audioOwner == id { audioOwner = nil }
        let result: CXCallEndedReason
        switch reason {
        case .answeredElsewhere: result = .answeredElsewhere
        case .declined: result = .declinedElsewhere
        case .expired: result = .unanswered
        case .failed, .unpaired, .busy: result = .failed
        case .cancelled, .hungUp: result = .remoteEnded
        }
        provider.reportCall(with: id, endedAt: .now, reason: result)
    }
    func providerDidReset(_ provider: CXProvider) {
        audioOwner = nil
        activeAudioOwner = nil
        coordinator?.reset()
    }
    func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        guard let coordinator else { action.fail(); return }
        coordinator.performStart(action.callUUID) { [weak self] ok in
            if ok { self?.audioOwner = action.callUUID; action.fulfill() } else { action.fail() }
        }
    }
    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        guard let coordinator else { action.fail(); return }
        coordinator.performAnswer(action.callUUID) { [weak self] ok in
            if ok { self?.audioOwner = action.callUUID; action.fulfill() } else { action.fail() }
        }
    }
    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        guard coordinator?.current?.id == action.callUUID else { action.fail(); return }
        coordinator?.performEnd(action.callUUID)
        action.fulfill()
    }
    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        guard coordinator?.setMuted(action.isMuted, for: action.callUUID) == true else { action.fail(); return }
        action.fulfill()
    }
    func provider(_ provider: CXProvider, timedOutPerforming action: CXAction) {
        if let action = action as? CXCallAction { coordinator?.timedOut(action.callUUID) }
    }
    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        guard let id = audioOwner, coordinator?.current?.id == id,
              controller.callObserver.calls.contains(where: { $0.uuid == id && !$0.hasEnded }) else { return }
        activeAudioOwner = id
        RTCAudioSession.sharedInstance().audioSessionDidActivate(audioSession)
        coordinator?.activated(true, id: id)
    }
    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        guard let id = activeAudioOwner else { return }
        activeAudioOwner = nil
        coordinator?.activated(false, id: id)
        RTCAudioSession.sharedInstance().audioSessionDidDeactivate(audioSession)
    }
}

@MainActor
protocol MobileCallAudio: AnyObject {
    func permission() async -> Bool
    func prepare() throws
    func enable(_ active: Bool)
}

@MainActor
final class MobileWebRTCAudio: MobileCallAudio {
    private let rtc = RTCAudioSession.sharedInstance()
    init() { rtc.useManualAudio = true; rtc.isAudioEnabled = false }
    func permission() async -> Bool { await AVAudioApplication.requestRecordPermission() }
    func prepare() throws {
        let config = RTCAudioSessionConfiguration.webRTC()
        config.category = AVAudioSession.Category.playAndRecord.rawValue
        config.mode = AVAudioSession.Mode.voiceChat.rawValue
        config.categoryOptions = [.allowBluetoothHFP]
        RTCAudioSessionConfiguration.setWebRTC(config)
        rtc.lockForConfiguration()
        defer { rtc.unlockForConfiguration() }
        try rtc.setConfiguration(config)
    }
    func enable(_ active: Bool) { rtc.isAudioEnabled = active }
}

#if DEBUG && targetEnvironment(simulator)
/// XCTest exercises the app sheet even on simulators without the system in-call UI.
@MainActor
final class SimulatedCallProvider: MobileCallReporting {
    weak var coordinator: MobileCallCoordinator?

    func request(_ action: CXCallAction, completion: @escaping (Error?) -> Void) {
        guard let coordinator else { completion(CancellationError()); return }
        switch action {
        case is CXStartCallAction:
            coordinator.performStart(action.callUUID) { completion($0 ? nil : CancellationError()) }
        case is CXEndCallAction:
            coordinator.performEnd(action.callUUID)
            completion(nil)
        case let mute as CXSetMutedCallAction:
            completion(coordinator.setMuted(mute.isMuted, for: action.callUUID) ? nil : CancellationError())
        default: completion(CancellationError())
        }
    }
    func reportIncoming(_ id: UUID, title: String, completion: @escaping (Error?) -> Void) { completion(nil) }
    func connecting(_ id: UUID, title: String) {}
    func connected(_ id: UUID) {}
    func ended(_ id: UUID, reason: VoiceCallEndReason) {}
}
#endif
