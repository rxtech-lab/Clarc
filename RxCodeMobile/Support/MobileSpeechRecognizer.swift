import AVFAudio
import Foundation
import RxCodeChatKit

typealias MobileSpeechRecognizer = ComposerSpeechRecognizer

extension MobileAudioSession: DictationAudioSession {
    func activateDictation(for id: UUID) -> Task<Void, Error> {
        activate(for: id, category: .record, mode: .measurement, options: .duckOthers)
    }
}
