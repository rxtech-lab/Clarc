/// Longest-edge capture limits for the mobile screen viewer, in pixels.
public enum ScreenShareResolution: Int, CaseIterable, Sendable {
    case hd = 1280
    case fullHD = 1920
    case quadHD = 2560
    case ultraHD = 3840
}

public enum ScreenShareMotion: Int, CaseIterable, Sendable {
    case dataSaver = 4
    case smooth = 30
}

/// Adapts to end-to-end frame delivery time, including relay and viewer latency.
public struct ScreenShareFrameSizing {
    public private(set) var maxDimension: Int
    public let framesPerSecond: Int
    private let adaptive: Bool
    private let autoCeiling: Int
    private var consecutiveFastFrames = 0

    public init(request: ScreenShareRequestPayload) {
        adaptive = request.adaptiveResolution == true
        let fps = request.framesPerSecond
        framesPerSecond = fps == Double(ScreenShareMotion.smooth.rawValue) ? 30 : 4
        let smooth = framesPerSecond == ScreenShareMotion.smooth.rawValue
        let autoStart: ScreenShareResolution = smooth ? .fullHD : .hd
        autoCeiling = fps == nil ? ScreenShareResolution.ultraHD.rawValue : autoStart.rawValue
        maxDimension = adaptive ? autoStart.rawValue
            : min(max(320, request.maxDimension ?? 1024), ScreenShareResolution.ultraHD.rawValue)
    }

    public mutating func recordDelivery(_ elapsed: Duration) {
        guard adaptive else { return }
        let tiers = ScreenShareResolution.allCases.map(\.rawValue)
        if elapsed >= .milliseconds(450) {
            maxDimension = tiers.last { $0 < maxDimension } ?? tiers[0]
            consecutiveFastFrames = 0
        } else if elapsed < .milliseconds(150) {
            consecutiveFastFrames += 1
            if consecutiveFastFrames == 8 {
                maxDimension = tiers.first { $0 > maxDimension && $0 <= autoCeiling } ?? maxDimension
                consecutiveFastFrames = 0
            }
        } else {
            consecutiveFastFrames = 0
        }
    }
}
