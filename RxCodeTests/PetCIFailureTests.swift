import AVFoundation
import Foundation
import RxAgentVoice
import RxAgentCore
import Testing
@testable import RxCode
import RxCodeCore

struct PetCIFailureTests {
    @MainActor
    private func deliverFailure(_ payload: CIFailedPayload, to pet: PetController) {
        let app = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let event = AgentHookEvent(occurrenceID: "run", registrationID: UUID(), hook: .ciCompleted,
            occurredAt: .now, fields: ["outcome": "failure", "project_name": payload.projectName,
                                       "workflow": payload.failingWorkflowNames.first,
                                       "url": payload.runURL].compactMapValues { $0 }, projectID: payload.projectId)
        PetCompanionHook(pet: pet).receive(event, completion: nil, controller: app.hookController, notificationsEnabled: true)
    }

    @Test("CI failure uses the existing speech queue")
    @MainActor
    func ciFailureQueuesSpeech() async throws {
        let suite = "PetCISpeechTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var config = PetConfiguration()
        config.isEnabled = true
        config.isMuted = false
        config.proactiveMode = .voiceAndBubble
        config.save(to: defaults)
        let pet = PetController(defaults: defaults)
        // Hold draining so this test observes delivery without starting audio.
        pet.announcementTask = Task {}
        let payload = CIFailedPayload(projectId: nil, projectName: "RxCode", failingWorkflowNames: ["Tests"])
        deliverFailure(payload, to: pet)
        #expect(pet.queuedProactiveSpeech == [payload.spokenSummary])
        pet.announcementTask?.cancel()
        pet.announcementTask = nil
        pet.queuedProactiveSpeech.removeAll()
        pet.bubbleDismissTask?.cancel()
        pet.transientStatusResetTask?.cancel()
    }

    @Test("Muted CI notifications keep the run details in the caption")
    @MainActor
    func ciFailureNotificationSettings() async throws {
        let url = "https://github.com/rxlab/RxCode/actions/runs/100"
        let payload = CIFailedPayload(projectId: UUID(), projectName: "RxCode", failingWorkflowNames: ["Build"], runURL: url)
        for mode in [PetProactiveMode.off, .bubbleOnly, .voiceAndBubble] {
            let suite = "PetCIFailureTests-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            var config = PetConfiguration()
            config.isEnabled = true
            config.isMuted = true
            config.proactiveMode = mode
            config.save(to: defaults)
            let pet = PetController(defaults: defaults)
            pet.announcementTask = Task {}
            deliverFailure(payload, to: pet)
            if mode == .off {
                #expect(pet.petState.bubble == nil)
            } else {
                let bubble = try #require(pet.petState.bubble)
                #expect(bubble.text == "GitHub Actions CI failed in RxCode: Build.")
                #expect(bubble.action == .openURL(try #require(URL(string: url))))
                #expect(pet.petState.mood == .concerned)
            }
            #expect(pet.queuedProactiveSpeech.isEmpty)
            pet.announcementTask?.cancel()
            pet.announcementTask = nil
            pet.bubbleDismissTask?.cancel()
            pet.transientStatusResetTask?.cancel()
        }
    }
}
