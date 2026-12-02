import AudioToolbox
import Foundation
#if os(iOS)
import UIKit
#endif

enum AgentTapbackSound {
    private static let sound: SystemSoundID? = {
        guard let url = Bundle.module.url(forResource: "Tapback", withExtension: "wav") else { return nil }
        var id: SystemSoundID = 0
        return AudioServicesCreateSystemSoundID(url as CFURL, &id) == noErr ? id : nil
    }()

    static func play() {
        if let sound { AudioServicesPlaySystemSound(sound) }
        #if os(iOS)
        UISelectionFeedbackGenerator().selectionChanged()
        #endif
    }
}
