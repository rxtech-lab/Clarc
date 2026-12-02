import AVFoundation
import RxAgentVoice
#if DEBUG
import os

nonisolated enum LocalCallAudioMetrics {
    enum Event: Hashable { case driver, microphoneRequest, hardwareStart, soundPlayer, standaloneSpeaker, ringbackStarted, ringbackStopped, connectedCue }
    private static let counts = OSAllocatedUnfairLock(initialState: [Event: Int]())
    static func record(_ event: Event) { counts.withLock { $0[event, default: 0] += 1 } }
    static var snapshot: [Event: Int] { counts.withLock { $0 } }
}
#endif

@MainActor
final class PairedVoiceAudioDriver: VoiceAudioDriver {
    let device = PairedVoiceAudioDevice()
    /// A second software endpoint connects the phone peer directly to the Codex WebRTC peer.
    var realtimeRelay: PairedVoiceAudioDevice?
    private var continuation: AsyncStream<VoiceAudioFrame>.Continuation?
    private var input: (@Sendable (Data) -> Void)?
    private var output = PetSpeechPCMConverter()
    private var outputFormat: VoicePCMFormat?
    private var waitingForNewTurn = false
    private static let peerFormat = VoicePCMFormat(sampleRate: 24_000, channels: 1)

    var heardDuration: Duration { .zero }
    var transmittedDuration: Duration { .seconds(Double(device.transmittedSamples) / 24_000) }

    func start(format: VoicePCMFormat) async throws -> AsyncStream<VoiceAudioFrame> {
        stop()
        guard format.channels == 1, (8_000...96_000).contains(format.sampleRate) else { throw VoiceError.invalidAudio }
        let (stream, continuation) = AsyncStream<VoiceAudioFrame>.makeStream(bufferingPolicy: .bufferingNewest(32))
        self.continuation = continuation
        if let realtimeRelay {
            realtimeRelay.receivePCM = { [weak device] samples in _ = device?.enqueuePCM(samples) }
            input = { [weak realtimeRelay] samples in _ = realtimeRelay?.enqueuePCM(samples) }
            return stream
        }
        let converter = PetSpeechPCMConverter(sampleRate: format.sampleRate)
        let peerFormat = Self.peerFormat
        input = { pcm in
            do {
                for frame in try Self.convert(pcm, from: peerFormat, to: format, using: converter) {
                    continuation.yield(frame)
                }
            } catch { continuation.finish() }
        }
        return stream
    }

    func setCaptureEnabled(_ enabled: Bool) {
        if enabled, let input { device.receivePCM = { pcm in input(pcm) } }
        else {
            device.receivePCM = nil
            realtimeRelay?.flush()
        }
    }

    func play(_ frame: VoiceAudioFrame) throws {
        guard continuation != nil, !waitingForNewTurn else { return }
        if outputFormat != frame.format { output = PetSpeechPCMConverter(); outputFormat = frame.format }
        for chunk in try Self.convert(frame.data, from: frame.format, to: Self.peerFormat, using: output) {
            guard device.enqueuePCM(chunk.data) else { throw VoiceError.unavailable("Call audio exceeded its playback buffer.") }
        }
    }

    private nonisolated static func convert(_ pcm: Data, from source: VoicePCMFormat, to target: VoicePCMFormat,
                                            using converter: PetSpeechPCMConverter) throws -> [VoiceAudioFrame] {
        if source == target { return [try VoiceAudioFrame(data: pcm, format: target)] }
        guard (1...2).contains(source.channels), (8_000...96_000).contains(source.sampleRate),
              pcm.count.isMultiple(of: 2 * source.channels),
              let audio = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(source.sampleRate),
                                        channels: AVAudioChannelCount(source.channels), interleaved: true),
              let buffer = AVAudioPCMBuffer(pcmFormat: audio, frameCapacity: AVAudioFrameCount(pcm.count / (2 * source.channels))),
              let samples = buffer.mutableAudioBufferList.pointee.mBuffers.mData else { throw VoiceError.invalidAudio }
        buffer.frameLength = buffer.frameCapacity
        pcm.copyBytes(to: samples.assumingMemoryBound(to: UInt8.self), count: pcm.count)
        return try converter.convert(buffer)
    }

    private static let toolCue: Data? = {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1),
              let buffer = PetVoiceAudioDriver.makeToolChimeBuffer(format: format),
              let samples = buffer.floatChannelData?[0] else { return nil }
        let pcm = (0..<Int(buffer.frameLength)).map { Int16(samples[$0] * Float(Int16.max)) }
        return pcm.withUnsafeBytes { Data($0) }
    }()

    func playToolCue() {
        guard continuation != nil, !waitingForNewTurn, let cue = Self.toolCue else { return }
        device.playCue(cue)
    }

    func flush() { device.flush(); output = PetSpeechPCMConverter(); outputFormat = nil }

    func userBeganSpeaking() {
        waitingForNewTurn = true
        flush()
    }

    func beginAssistantTurn() { waitingForNewTurn = false }

    func stop() {
        device.receivePCM = nil
        realtimeRelay?.receivePCM = nil
        realtimeRelay?.flush()
        input = nil
        continuation?.finish()
        continuation = nil
        waitingForNewTurn = false
        flush()
    }
}
