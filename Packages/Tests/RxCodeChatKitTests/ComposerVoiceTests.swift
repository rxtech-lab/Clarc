#if os(macOS)
import AppKit
import RxCodeCore
import Speech
import SwiftUI
import Testing
import ViewInspector
@testable import RxCodeChatKit

@MainActor
@Suite(.serialized)
struct ComposerVoiceTests {
    @Test func deniedSpeechDoesNotStartMicrophone() async {
        var asked = false
        let speech = ComposerSpeechRecognizer(authorizeSpeech: { .denied }, authorizeMicrophone: {
            asked = true
            return true
        })
        await speech.start(localeIdentifier: "en-US")
        #expect(!asked)
        #expect(speech.deniedPermission == .speech)
        #expect(speech.phase == .idle)
    }

    @Test func cancelledPermissionCannotRestartCapture() async {
        var answer: CheckedContinuation<Bool, Never>?
        let speech = ComposerSpeechRecognizer(authorizeSpeech: { .authorized }, authorizeMicrophone: {
            await withCheckedContinuation { answer = $0 }
        })
        let session = ComposerVoiceSession(speech: speech)
        session.begin(draft: "Keep this", locale: "en-US")
        for _ in 0..<100 where answer == nil { await Task.yield() }
        #expect(answer != nil)
        #expect(session.discard() == "Keep this")
        answer?.resume(returning: false)
        await Task.yield()
        #expect(speech.errorMessage == nil)
        #expect(speech.phase == .idle)
        #expect(!session.isPresented)
    }

    @Test func languageSelectionUsesApplesLocaleIdentifier() throws {
        var selected = "fr-FR"
        var selectionCount = 0
        let picker = VoiceLanguageView(selection: Binding(get: { selected }, set: { selected = $0 })) {
            selectionCount += 1
        }
        try picker.inspect().find(viewWithAccessibilityIdentifier: "voice-input-locale-en-US").button().tap()
        #expect(VoiceLocale.normalized(selected) == "en-US")
        #expect(selectionCount == 1)
    }

    #if DEBUG
    @Test func languagePickerPausesCaptureAndKeepsTheTranscript() async {
        let session = ComposerVoiceSession()
        session.speech.simulatedTranscript = "First sentence."
        session.begin(draft: "Draft", locale: "en-US")
        for _ in 0..<100 where session.speech.phase != .recording { await Task.yield() }
        session.openSettings()
        session.captureEnded()
        #expect(session.mode == .recording)
        #expect(session.speech.phase == .idle)
        session.showingSettings = false
        session.resume(locale: "fr-FR")
        for _ in 0..<100 where session.speech.phase != .recording { await Task.yield() }
        #expect(session.speech.phase == .recording)
        session.speech.transcript += "\nBonjour."
        session.stop()
        session.captureEnded()
        #expect(session.mode == .review)
        #expect(session.recordedLevels.count == 32)
        #expect(session.draft == "Draft\nFirst sentence.\nBonjour.")
        #expect(session.discard() == "Draft")
        #expect(session.mode == .idle)
    }

    @Test func desktopComposerReviewsEditsAndSendsOnlyOnRequest() async throws {
        _ = NSApplication.shared
        let state = WindowState()
        let bridge = ChatBridge()
        var sent: [String] = []
        bridge.sendHandler = { sent.append(state.inputText) }
        let voice = ComposerVoiceSession()
        let message = "Summarize the changes in this branch."
        voice.speech.simulatedTranscript = message
        let host = NSHostingView(rootView: InputBarView(
            windowState: state, chatBridge: bridge, voice: voice, accessory: EmptyView()
        ) { EmptyView() }.environment(\.isAgentConversation, true).padding(12).frame(width: 640, height: 180).background(.background))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 640, height: 180),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(250))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        func press(_ id: String) async throws {
            let control = try host.rootView.inspect().find(viewWithAccessibilityIdentifier: id)
            try control.find(ViewType.Button.self).tap()
            try await settle()
        }
        func capture(_ name: String, in view: NSView) throws {
            guard let output = ProcessInfo.processInfo.environment["RXCODE_VOICE_SCREENSHOTS"] else { return }
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: URL(filePath: output).appending(path: "\(name).png"))
        }

        try await settle()
        try capture("composer", in: host)
        try await press("voice-input-button")
        #expect(voice.speech.phase == .recording)
        try capture("recording", in: host)
        try await press("voice-input-settings")
        #expect(voice.speech.phase == .idle)
        let sheet = try #require(window.attachedSheet?.contentView)
        try await settle()
        try capture("languages", in: sheet)
        voice.showingSettings = false
        try await settle()
        try await settle()
        #expect(voice.speech.phase == .recording)
        try await press("voice-input-stop")
        #expect(voice.mode == .review)
        #expect(state.inputText.isEmpty)
        #expect(sent.isEmpty)
        try await settle()
        try capture("review", in: host)
        try await press("voice-input-transcript")
        #expect(state.inputText == message)
        #expect(sent.isEmpty)
        state.inputText = ""
        try await settle()
        try await press("voice-input-button")
        try await press("voice-input-cancel")
        #expect(state.inputText.isEmpty)
        try await press("voice-input-button")
        state.currentSessionId = "second"
        try await settle()
        #expect(voice.mode == .idle)
        #expect(voice.speech.phase == .idle)
        #expect(state.inputText.isEmpty)
        try await press("voice-input-button")
        try await press("voice-input-stop")
        try await press("voice-input-send")
        #expect(sent == [message])
    }
    #endif
}
#endif
