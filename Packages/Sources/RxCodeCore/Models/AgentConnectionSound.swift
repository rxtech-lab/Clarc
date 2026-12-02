import Foundation

/// Hong Kong telephone ringback: 440 + 480 Hz, two 400 ms rings per four-second cycle.
public enum AgentConnectionSound {
    public static let connectedURL = Bundle.module.url(forResource: "AgentConnected", withExtension: "wav")
    public static let url = Bundle.module.url(forResource: "AgentConnecting", withExtension: "wav")
}
