import Foundation
import RxCodeSync
@preconcurrency import WebRTC

/// One authenticated audio-only peer per accepted call. The Mac always offers.
@MainActor
final class PairedVoicePeer: NSObject, RTCPeerConnectionDelegate {
    enum PeerError: LocalizedError {
        case unavailable, invalidDescription
        var errorDescription: String? {
            switch self {
            case .unavailable: "The call audio connection is unavailable."
            case .invalidDescription: "The call audio identity could not be verified."
            }
        }
    }
    private static let ssl: Void = { _ = RTCInitializeSSL() }()
    private let factory: RTCPeerConnectionFactory
    private let signal: (VoiceCallMedia.Signal) -> Void
    private let changed: (RTCPeerConnectionState) -> Void
    private var connection: RTCPeerConnection?
    private var track: RTCAudioTrack?
    private var pendingCandidates: [RTCIceCandidate] = []
    private var seenCandidates: Set<String> = []
    private var applyingDescription = false
    private var remoteSDP: String?
    private var localSignal: VoiceCallMedia.Signal?
    private var makingOffer = false

    init(factory makeFactory: @autoclosure () -> RTCPeerConnectionFactory, relay: VoiceCallMedia.Relay?,
         signal: @escaping (VoiceCallMedia.Signal) -> Void, changed: @escaping (RTCPeerConnectionState) -> Void) throws {
        _ = Self.ssl
        self.factory = makeFactory()
        self.signal = signal
        self.changed = changed
        super.init()
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.iceServers = [RTCIceServer(urlStrings: ["stun:stun.cloudflare.com:3478"])]
        if let relay {
            guard relay.expiresAt > .now, !relay.urls.isEmpty, relay.urls.count <= 8,
                  relay.urls.allSatisfy({ $0.hasPrefix("turns:") || $0.hasPrefix("turn:") }),
                  !relay.username.isEmpty, !relay.credential.isEmpty else { throw PeerError.unavailable }
            config.iceServers.append(RTCIceServer(urlStrings: relay.urls, username: relay.username, credential: relay.credential))
        }
        #if DEBUG
        if ProcessInfo.processInfo.environment["RXCODE_TEST_VOICE_RELAY_ONLY"] == "1" { config.iceTransportPolicy = .relay }
        #endif
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let peer = factory.peerConnection(with: config, constraints: constraints, delegate: self) else { throw PeerError.unavailable }
        connection = peer
        #if os(macOS)
        // Assistant PCM is already digital. The phone performs voice processing on its hardware microphone.
        let sourceConstraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: [
            "googEchoCancellation": "false", "googAutoGainControl": "false", "googNoiseSuppression": "false"
        ])
        #else
        let sourceConstraints = constraints
        #endif
        let source = factory.audioSource(with: sourceConstraints)
        let audio = factory.audioTrack(with: source, trackId: "voice")
        audio.isEnabled = false
        track = audio
        guard peer.add(audio, streamIds: ["call"]) != nil else { close(); throw PeerError.unavailable }
    }

    func setSending(_ enabled: Bool) { track?.isEnabled = enabled }

    #if DEBUG
    /// Report only ICE candidate types. Addresses and credentials are unnecessary for a routing check.
    func selectedCandidateTypes() async -> (local: String, remote: String)? {
        guard let connection else { return nil }
        return await withCheckedContinuation { continuation in
            connection.statistics { @Sendable report in
                let stats = report.statistics
                guard let transport = stats.values.first(where: { $0.type == "transport" }),
                      let pairID = transport.values["selectedCandidatePairId"] as? String,
                      let pair = stats[pairID],
                      let localID = pair.values["localCandidateId"] as? String,
                      let remoteID = pair.values["remoteCandidateId"] as? String,
                      let local = stats[localID]?.values["candidateType"] as? String,
                      let remote = stats[remoteID]?.values["candidateType"] as? String else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: (local, remote))
            }
        }
    }
    #endif

    func offer(relay: VoiceCallMedia.Relay?) async throws {
        if let localSignal { signal(localSignal); return }
        guard !makingOffer, let peer = connection else { return }
        makingOffer = true
        defer { makingOffer = false }
        let sdp = try await makeDescription(.offer, peer: peer)
        guard connection === peer, let hash = VoiceCallMedia.fingerprint(of: sdp.sdp) else { throw PeerError.invalidDescription }
        try await peer.setLocalDescription(sdp)
        guard connection === peer else { return }
        let offer = VoiceCallMedia.Signal.offer(sdp: sdp.sdp, fingerprint: hash, relay: relay)
        localSignal = offer
        signal(offer)
    }

    func apply(_ incoming: VoiceCallMedia.Signal) async throws {
        guard let peer = connection else { return }
        let type: RTCSdpType
        let sdp: String
        let hash: String
        switch incoming {
        case .ready: return
        case .candidate(let text, let mid, let line):
            guard line == 0, text.utf8.count < 4096, text.hasPrefix("candidate:"), seenCandidates.count < 256,
                  seenCandidates.insert(text).inserted else { return }
            let candidate = RTCIceCandidate(sdp: text, sdpMLineIndex: line, sdpMid: mid)
            if remoteSDP == nil { pendingCandidates.append(candidate) } else { try await peer.add(candidate) }
            return
        case .offer(let text, let fingerprint, _): (type, sdp, hash) = (.offer, text, fingerprint)
        case .answer(let text, let fingerprint): (type, sdp, hash) = (.answer, text, fingerprint)
        }
        guard VoiceCallMedia.fingerprint(of: sdp) == hash else { throw PeerError.invalidDescription }
        if let remoteSDP {
            guard remoteSDP == sdp else { throw PeerError.invalidDescription }
            if type == .offer, let localSignal { signal(localSignal) }
            return
        }
        guard !applyingDescription else { return }
        applyingDescription = true
        defer { applyingDescription = false }
        try await peer.setRemoteDescription(RTCSessionDescription(type: type, sdp: sdp))
        guard connection === peer else { return }
        remoteSDP = sdp
        let buffered = pendingCandidates
        pendingCandidates.removeAll()
        for candidate in buffered { try await peer.add(candidate) }
        if type == .offer {
            let answer = try await makeDescription(.answer, peer: peer)
            guard connection === peer, let fingerprint = VoiceCallMedia.fingerprint(of: answer.sdp) else { throw PeerError.invalidDescription }
            try await peer.setLocalDescription(answer)
            guard connection === peer else { return }
            let response = VoiceCallMedia.Signal.answer(sdp: answer.sdp, fingerprint: fingerprint)
            localSignal = response
            signal(response)
        }
    }

    private func makeDescription(_ type: RTCSdpType, peer: RTCPeerConnection) async throws -> RTCSessionDescription {
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        return try await withCheckedThrowingContinuation { continuation in
            let done: @Sendable (RTCSessionDescription?, Error?) -> Void = { description, error in
                if let description { continuation.resume(returning: description) }
                else { continuation.resume(throwing: error ?? PeerError.invalidDescription) }
            }
            if type == .offer { peer.offer(for: constraints, completionHandler: done) }
            else { peer.answer(for: constraints, completionHandler: done) }
        }
    }

    func close() {
        track?.isEnabled = false
        let old = connection
        connection = nil
        old?.delegate = nil
        old?.close()
        track = nil
        pendingCandidates.removeAll()
    }
    nonisolated func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCPeerConnectionState) {
        Task { @MainActor [weak self] in if let self, connection === peer { changed(state) } }
    }
    nonisolated func peerConnection(_ peer: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        let value = VoiceCallMedia.Signal.candidate(sdp: candidate.sdp, mid: candidate.sdpMid, line: candidate.sdpMLineIndex)
        Task { @MainActor [weak self] in if let self, connection === peer { signal(value) } }
    }
    nonisolated func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCSignalingState) {}
    nonisolated func peerConnection(_ peer: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    nonisolated func peerConnection(_ peer: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    nonisolated func peerConnectionShouldNegotiate(_ peer: RTCPeerConnection) {}
    nonisolated func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCIceConnectionState) {}
    nonisolated func peerConnection(_ peer: RTCPeerConnection, didChange state: RTCIceGatheringState) {}
    nonisolated func peerConnection(_ peer: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    nonisolated func peerConnection(_ peer: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}
