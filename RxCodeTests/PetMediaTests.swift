import Foundation
import RxAgentCore
import RxAgentVoice
import Testing
@testable import RxCode
import RxCodeCore

struct PetMediaSelectionTests {
    @Test("Image, video and audio selections persist independently, including None")
    @MainActor
    func mediaPreferencePersistence() throws {
        let suite = "MediaModels-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = MediaGenerationPreferences(defaults: defaults)
        #expect(preferences.selection(.image) == .codex)
        preferences.selections["image"] = .init(provider: .local, model: "local-image")
        preferences.selections["video"] = .init(provider: .flowcy, model: "cloud-video")
        preferences.selections["audio"] = .init(provider: .flowcy, model: "cloud-audio")
        let restored = MediaGenerationPreferences(defaults: defaults)
        #expect(restored.selection(.image)?.model == "local-image")
        #expect(restored.selection(.video)?.model == "cloud-video")
        #expect(restored.selection(.audio)?.model == "cloud-audio")
        restored.selections["image"] = nil
        #expect(MediaGenerationPreferences(defaults: defaults).selection(.image) == nil)
    }

    @Test("Pasted and attached reference images reach the agent as native images")
    func referenceImageAttachments() throws {
        let bytes = Data([1, 2, 3, 4])
        let image = Attachment(type: .image, name: "reference.webp", path: "/tmp/reference.webp", imageData: bytes)
        let file = Attachment(type: .file, name: "notes.md", path: "/tmp/notes.md")
        let resolved = PetLookCreationSession.agentAttachments([image, file])
        #expect(resolved.count == 2)
        guard case .image(let data, let mime) = resolved[0].kind else { Issue.record("Image became a text-only file path"); return }
        #expect(data == bytes)
        #expect(mime == "image/webp")
        guard case .file(let url) = resolved[1].kind else { Issue.record("File attachment was lost"); return }
        #expect(url.path == "/tmp/notes.md")
    }
}

struct FlowcyMediaTransportTests {
    @Test("Real HTTP media transport preserves auth retries, labels and video job handles",
          .enabled(if: ProcessInfo.processInfo.environment["RXCODE_MEDIA_SIMULATION_URL"] != nil))
    @MainActor
    func simulatedHTTP() async throws {
        let address = try #require(ProcessInfo.processInfo.environment["RXCODE_MEDIA_SIMULATION_URL"])
        let baseURL = try #require(URL(string: address))
        var refreshes: [Bool] = []
        let client = FlowcyMediaClient(baseURL: baseURL) { refresh in
            refreshes.append(refresh)
            return refresh ? "fixture-valid" : "fixture-expired"
        }
        let key = UUID().uuidString
        let body: RxCodeCore.JSONValue = .object(["prompt": .string("a transparent pet"), "model": .string("fixture-image")])
        let image = try await client.request("ai/images", body: body, idempotencyKey: key)
        #expect(text(items(image["images"]).first?["mime_type"]) == "image/png")
        #expect(refreshes == [false, true])
        let signedIn = FlowcyMediaClient(baseURL: baseURL) { _ in "fixture-valid" }
        let observed = try await signedIn.request("simulation/requests/\(key)")
        #expect(items(observed["requests"]).count == 2)
        #expect(items(observed["requests"]).allSatisfy { text($0["key"]) == key })
        let models = try await signedIn.allModels()
        #expect(models.count == 6)
        #expect(models.filter { $0.id == "fixture-image" }.count == 1)
        #expect(models.first { $0.id == "fixture-image" }?.labels == ["chat", "image"])
        let video = try await signedIn.request("ai/videos", body: .object([
            "model": .string("fixture-video"), "prompt": .string("a waving pet"),
            "aspect_ratio": .string("16:9"), "duration_seconds": .number(8), "person_generation": .string("allow_adult")
        ]))
        #expect(text(video["job_id"]) == "flowcy-fixture-video")
        let polled = try await signedIn.request("jobs/flowcy-fixture-video")
        #expect(text(polled["status"]) == "running")
    }

    @Test("Pet speech loads Flowcy voices and decodes the selected provider's audio",
          .enabled(if: ProcessInfo.processInfo.environment["RXCODE_MEDIA_SIMULATION_URL"] != nil))
    @MainActor
    func simulatedPetSpeech() async throws {
        let address = try #require(ProcessInfo.processInfo.environment["RXCODE_MEDIA_SIMULATION_URL"])
        let client = FlowcyMediaClient(baseURL: try #require(URL(string: address))) { _ in "fixture-valid" }
        let models = try await client.allModels(capability: "speech")
        #expect(models.count == 4)
        #expect(models.allSatisfy { $0.labels.contains("audio") })
        let hd = try #require(models.first { $0.id == "azure-hd-tts" })
        #expect(try await client.speechVoices(for: hd).map(\.id) == ["en-US-Ava:DragonHDLatestNeural"])
        let azure = try #require(models.first { $0.id == "azure-neural-tts" })
        let azureVoices = try await client.speechVoices(for: azure)
        #expect(azureVoices.map(\.id) == ["fr-FR-DeniseNeural"])
        let gemini = try #require(models.first { $0.provider == "google" })
        let geminiVoices = try await client.speechVoices(for: gemini)
        let gateway = try #require(models.first { $0.provider == "gateway" })
        let selections = [
            FlowcySpeechSelection(model: azure, voice: try #require(azureVoices.first)),
            FlowcySpeechSelection(model: gemini, voice: try #require(geminiVoices.first { $0.id == "Kore" })),
            FlowcySpeechSelection(model: gateway, voice: .init(id: "fixture-speaker", name: "Fixture Speaker"))
        ]
        for selection in selections {
            var config = PetConfiguration()
            config.localTTSModelID = "missing-local-voice"
            config.flowcyVoice = selection
            let synthesis = config.speechSynthesisConfiguration(client: client)
            let synthesizer = PetLocalSpeechSynthesizer { synthesis }
            var audio = Data()
            for try await frame in try await synthesizer.synthesize("Ready & waiting.") {
                #expect(frame.format == VoicePCMFormat(sampleRate: 24_000, channels: 1))
                audio.append(frame.data)
            }
            #expect(audio.contains { $0 != 0 })
        }
        let chosen = try #require(selections.last)
        for (prompt, message) in [("rate-limit", "Speech allowance reached"), ("missing-audio", "no speech audio")] {
            do {
                _ = try await client.speechFrames(text: prompt, selection: chosen)
                Issue.record("Unexpected speech success for \(prompt)")
            } catch { #expect(error.localizedDescription.contains(message)) }
        }
    }

    @Test("Media allowance errors do not retry and non-JSON failures preserve HTTP status",
          .enabled(if: ProcessInfo.processInfo.environment["RXCODE_MEDIA_SIMULATION_URL"] != nil))
    @MainActor
    func simulatedFailures() async throws {
        let address = try #require(ProcessInfo.processInfo.environment["RXCODE_MEDIA_SIMULATION_URL"])
        let baseURL = try #require(URL(string: address))
        let client = FlowcyMediaClient(baseURL: baseURL) { _ in "fixture-valid" }
        let key = UUID().uuidString
        do {
            _ = try await client.request("ai/images", body: .object(["model": .string("fixture-image"), "prompt": .string("rate-limit")]), idempotencyKey: key)
            Issue.record("A media allowance rejection was accepted")
        } catch { #expect(error.localizedDescription.contains("Media rate limit reached")) }
        let observed = try await client.request("simulation/requests/\(key)")
        #expect(items(observed["requests"]).count == 1)
        do {
            _ = try await client.request("ai/images", body: .object(["model": .string("fixture-image"), "prompt": .string("invalid-provider-response")]))
            Issue.record("A non-JSON provider failure was accepted")
        } catch { #expect(error.localizedDescription.contains("HTTP 502")) }
    }
    private func text(_ value: RxCodeCore.JSONValue?) -> String? {
        guard case .string(let text) = value else { return nil }
        return text
    }

    private func items(_ value: RxCodeCore.JSONValue?) -> [RxCodeCore.JSONValue] {
        guard case .array(let items) = value else { return [] }
        return items
    }

}
