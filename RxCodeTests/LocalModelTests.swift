import XCTest
import ImageIO
import AVFoundation
import os
import RxAgentCore
import RxAgentHarness
import enum RxCodeCore.IDEToolRegistry
import struct RxCodeCore.VideoGenerationSettings
@testable import RxCode

final class LocalModelTests: XCTestCase {
    func testHubMetadataPersistsAndClassifiesVideoWithoutGrantingRuntimeSupport() throws {
        var model = LocalModelInfo(repoID: "example/new-video", author: "example", files: ["weights.gguf"],
            sizeBytes: 1, parameterCount: nil, contextLength: nil, architecture: nil,
            quantization: nil, downloadedAt: Date())
        XCTAssertFalse(model.isVideoModel)
        model.huggingFaceMetadata = HFModelSummary(id: model.repoID, author: model.author,
            downloads: 10, likes: 2, parameterCount: nil, contextLength: nil, architecture: nil,
            lastModified: nil, pipelineTag: "text-to-video", libraryName: "diffusers", tags: ["license:apache-2.0"])
        let restored = try JSONDecoder().decode(LocalModelInfo.self, from: JSONEncoder().encode(model))
        XCTAssertEqual(restored.huggingFaceMetadata, model.huggingFaceMetadata)
        XCTAssertTrue(restored.isVideoModel)
        XCTAssertFalse(LocalVideoRecipe.supports(restored))
        model.huggingFaceMetadata?.pipelineTag = "video-classification"
        XCTAssertFalse(model.isVideoModel)
        model.huggingFaceMetadata = nil
        let legacy = try JSONDecoder().decode(LocalModelInfo.self, from: JSONEncoder().encode(model))
        XCTAssertNil(legacy.huggingFaceMetadata)
        XCTAssertFalse(legacy.isVideoModel)
    }

    func testVideoClassificationDoesNotFallBackToH3Names() {
        var model = LocalModelInfo(repoID: "unsloth/MiniMax-H3-GGUF", author: "unsloth",
            files: ["minimax_h3_ref2va_pruned-Q2_K.gguf"], sizeBytes: 1, parameterCount: nil,
            contextLength: nil, architecture: nil, quantization: nil, downloadedAt: Date())
        XCTAssertTrue(LocalVideoRecipe.supports(model))
        XCTAssertFalse(model.isVideoModel)
        model.huggingFaceMetadata = HFModelSummary(id: model.repoID, author: model.author,
            downloads: 0, likes: 0, parameterCount: nil, contextLength: nil, architecture: nil,
            lastModified: nil)
        XCTAssertFalse(model.isVideoModel)
        model.huggingFaceMetadata?.pipelineTag = "text-to-video"
        XCTAssertTrue(model.isVideoModel)
    }

    func testModelSheetLinksRoundTripAndRejectInvalidTargets() throws {
        for format in LocalModelWeightFormat.allCases {
            let request = LocalModelSheetRequest(repoID: "example/My-Model.v2", format: format)
            XCTAssertEqual(LocalModelSheetRequest.parse(request.url), request)
        }
        for raw in ["https://models/open?repo=a/b&format=gguf",
                    "rxcode://models/delete?repo=a/b&format=gguf",
                    "rxcode://models/open?repo=../b&format=gguf",
                    "rxcode://models/open?repo=a/b/c&format=gguf",
                    "rxcode://models/open?repo=a/b&format=unknown"] {
            XCTAssertNil(LocalModelSheetRequest.parse(try XCTUnwrap(URL(string: raw))))
        }
    }

    func testHuggingFaceCategoryCombinesWithFormatAndAuthor() throws {
        for format in LocalModelWeightFormat.allCases {
            let url = HuggingFaceClient.searchURL("  video  ", format: format, author: "my-account", category: "text-to-video")
            let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            XCTAssertTrue(items.contains(URLQueryItem(name: "filter", value: format.rawValue)))
            XCTAssertTrue(items.contains(URLQueryItem(name: "pipeline_tag", value: "text-to-video")))
            XCTAssertTrue(items.contains(URLQueryItem(name: "author", value: "my-account")))
            XCTAssertTrue(items.contains(URLQueryItem(name: "search", value: "video")))
            XCTAssertEqual(items.filter { $0.name == "pipeline_tag" }.count, 1)
        }
        let all = HuggingFaceClient.searchURL("", format: .mlx)
        let items = try XCTUnwrap(URLComponents(url: all, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertFalse(items.contains { $0.name == "pipeline_tag" })
        XCTAssertFalse(items.contains { $0.name == "search" })
    }

    func testLocalCompactionUsesPreparedPromptAndReservesOutput() throws {
        var request = HarnessModelRequest(model: "local", system: "Instructions", messages: [
            .user("hi"), .assistant("hello"), .user("who are you")
        ])
        XCTAssertNoThrow(try LocalModelContext.checkCompaction(request, promptTokens: 3741, contextSize: 32768))
        XCTAssertThrowsError(try LocalModelContext.checkCompaction(request, promptTokens: 25000, contextSize: 32768))
        request.mode = .generation
        XCTAssertNoThrow(try LocalModelContext.checkCompaction(request, promptTokens: 25000, contextSize: 32768))
    }

    func testLargeToolCatalogDoesNotCompactTwoShortHarnessTurns() async throws {
        let store = InMemoryHarnessSessionStore()
        let agent = HarnessAgent(configuration: await LocalAgentBackendFactory.configuration(store: store))
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = LocalCompactionProbe(directory: directory)
        for prompt in ["hi", "who are u"] {
            let input = HarnessTurnInput(sessionID: "regression", prompt: prompt, workingDirectory: directory,
                model: model, modelName: "local", extraTools: [LargeCatalogFixtureTool()])
            for try await event in await agent.run(input) {
                if case .compactionStarted = event { XCTFail("Short prepared prompts must not compact") }
                if case .failed(let message) = event { XCTFail(message) }
            }
        }
        let counts = await model.counts()
        XCTAssertEqual(counts.calls, 2)
        XCTAssertGreaterThan(counts.raw, 32768)
        XCTAssertLessThan(counts.prepared, 24576)
        let session = try await store.load(id: "regression")
        XCTAssertNil(session?.summary)
        XCTAssertEqual(session?.compactedThrough, 0)
    }

    func testNativeMLXFullHarnessTwoTurnCache() async throws {
        guard let path = ProcessInfo.processInfo.environment["RXCODE_MLX_SMOKE_DIRECTORY"] else {
            throw XCTSkip("Set TEST_RUNNER_RXCODE_MLX_SMOKE_DIRECTORY to exercise local weights.")
        }
        let directory = URL(filePath: path)
        let model = LocalModelInfo(repoID: directory.lastPathComponent, author: "local", files: ["config.json"],
            sizeBytes: 0, parameterCount: nil, contextLength: 32768, architecture: nil,
            quantization: nil, downloadedAt: Date(), format: .mlx)
        let manager = LlamaServerManager()
        let backend = NativeMLXHarnessModel(manager: manager, model: model,
            modelsRoot: directory.deletingLastPathComponent(), contextWindow: 32768)
        let store = InMemoryHarnessSessionStore()
        var config = await LocalAgentBackendFactory.configuration(store: store)
        config.maxOutputTokens = 256
        config.temperature = 0
        let agent = HarnessAgent(configuration: config)
        do {
            var usage: [UsageInfo] = []
            for prompt in ["hi /no_think", "who are u /no_think"] {
                let input = HarnessTurnInput(sessionID: "live-cache-regression", prompt: prompt,
                    workingDirectory: FileManager.default.temporaryDirectory,
                    model: backend, modelName: model.id, extraTools: [LargeCatalogFixtureTool()])
                for try await event in await agent.run(input) {
                    if case .compactionStarted = event { XCTFail("Unexpected compaction") }
                    if case .turnFinished(let result) = event { usage.append(result.usage) }
                    if case .failed(let message) = event { XCTFail(message) }
                }
            }
            XCTAssertEqual(usage.count, 2)
            if usage.count == 2 {
                XCTAssertEqual(usage[0].cacheReadTokens, 0)
                XCTAssertGreaterThan(usage[1].cacheReadTokens, 100)
                print("MLX harness follow-up: cached=\(usage[1].cacheReadTokens) input=\(usage[1].inputTokens)")
            }
            let session = try await store.load(id: "live-cache-regression")
            XCTAssertNil(session?.summary)
            await manager.stop()
        } catch { await manager.stop(); throw error }
    }

    func testModelCardStripsYAMLFrontMatter() {
        XCTAssertEqual(
            HuggingFaceClient.stripFrontMatter("---\nlicense: mit\ntags:\n- gguf\n---\n# Model\nBody"),
            "# Model\nBody"
        )
        XCTAssertEqual(HuggingFaceClient.stripFrontMatter("# Model\n---\nBody"), "# Model\n---\nBody")
        XCTAssertEqual(HuggingFaceClient.stripFrontMatter("---\nunterminated"), "---\nunterminated")
    }

    func testModelCardConvertsInlineHTMLToMarkdown() {
        let card = """
        <p align="center">
          <img src="logo.png" alt="Logo" width="200">
        </p>
        <p align="center">  <a href="https://prismml.com"><b>Website</b></a> &nbsp;|&nbsp; <a href="https://x.dev"><b>Demo &amp; Examples</b></a> </p>

        > \\~9.4x smaller <!-- note -->
        Use `<b>raw</b>` and <think> tags.
        ```html
        <p>kept</p>
        ```
        """
        XCTAssertEqual(ModelCardMarkdown.normalize(card), """
        ![Logo](logo.png)

        [Website](https://prismml.com) | [Demo & Examples](https://x.dev)

        > ~9.4x smaller
        Use `<b>raw</b>` and <think> tags.
        ```html
        <p>kept</p>
        ```
        """)
    }

    func testNativeMLXCacheMatchesOnlyExactTokenPrefixes() {
        XCTAssertEqual(NativeMLXPromptCache.reusablePrefix(cached: [1, 2, 3], incoming: [1, 2, 3, 4]), 3)
        XCTAssertEqual(NativeMLXPromptCache.reusablePrefix(cached: [1, 2, 3], incoming: [1, 2, 3]), 2)
        XCTAssertEqual(NativeMLXPromptCache.reusablePrefix(cached: [1, 2, 3], incoming: [1, 9, 3]), 1)
        XCTAssertEqual(NativeMLXPromptCache.reusablePrefix(cached: [1, 2, 3], incoming: [1, 2]), 1)
        XCTAssertEqual(NativeMLXPromptCache.reusablePrefix(cached: [1, 2], incoming: [9, 2]), 0)
        XCTAssertEqual(NativeMLXPromptCache.reusablePrefix(cached: [1], incoming: []), 0)
    }

    func testGGUFHeaderFindsArchitectureAfterArraysAndRejectsMissingMetadata() async throws {
        func le<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        func string(_ value: String) -> Data { le(UInt64(value.utf8.count)) + Data(value.utf8) }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        var chat = Data("GGUF".utf8) + le(UInt32(3)) + le(UInt64(0)) + le(UInt64(3))
        chat += string("tokenizer.ggml.tokens") + le(UInt32(9)) + le(UInt32(8)) + le(UInt64(2)) + string("a") + string("bc")
        chat += string("general.file_type") + le(UInt32(4)) + le(UInt32(10))
        chat += string("general.architecture") + le(UInt32(8)) + string("qwen3")
        let chatURL = directory.appending(path: "chat.gguf")
        try chat.write(to: chatURL)
        XCTAssertEqual(try GGUFHeader.architecture(of: chatURL), "qwen3")

        // The shape of a diffusion component: tensors but no metadata.
        let weights = Data("GGUF".utf8) + le(UInt32(3)) + le(UInt64(532)) + le(UInt64(0))
        let weightsURL = directory.appending(path: "weights.gguf")
        try weights.write(to: weightsURL)
        XCTAssertNil(try GGUFHeader.architecture(of: weightsURL))

        // The server must refuse it before launching, with a readable message.
        let model = LocalModelInfo(
            repoID: "local/weights", author: "local", files: ["weights.gguf"], sizeBytes: Int64(weights.count),
            parameterCount: nil, contextLength: nil, architecture: nil, quantization: nil, downloadedAt: Date()
        )
        let root = directory.appending(path: "root")
        try FileManager.default.createDirectory(at: model.directory(in: root), withIntermediateDirectories: true)
        try weights.write(to: model.primaryFile(in: root))
        do {
            _ = try await LlamaServerManager().ensureServer(
                for: model, modelsRoot: root, runtime: URL(filePath: "/usr/bin/true"), contextSize: 4096)
            XCTFail("A GGUF without an architecture must not start a server")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("no model architecture metadata"), "\(error)")
        }
        let failure = LocalAgentBackendFactory.ResolveFailure(message: "readable")
        XCTAssertEqual(String(describing: failure), "readable")
    }

    func testNativeMLXContextBudgetRejectsOverflowAndCapsOutput() throws {
        XCTAssertEqual(try NativeMLXInference.outputBudget(promptTokens: 100, contextSize: 128, requested: 64), 28)
        XCTAssertEqual(try NativeMLXInference.outputBudget(promptTokens: 100, contextSize: 8192, requested: nil), 4096)
        XCTAssertThrowsError(try NativeMLXInference.outputBudget(promptTokens: 128, contextSize: 128, requested: nil)) {
            guard case HarnessModelError.contextOverflow = $0 else { return XCTFail("Expected context overflow") }
        }
    }

    func testNativeMLXPreservesToolHistoryAndStructuredArguments() throws {
        let request = HarnessModelRequest(model: "local", system: "System", messages: [
            .user("Read the file"),
            .assistant("", toolCalls: [.init(id: "call-1", name: "read", argumentsJSON: "{\"path\":\"a.swift\"}")]),
            .toolResult(callID: "call-1", name: "read", text: "contents"),
        ], tools: [.init(name: "read", description: "Read a file", parameters: .object([
            "type": .string("object"), "required": .array([.string("path")])
        ]))])
        let messages = NativeMLXInference.messages(request)
        XCTAssertEqual(messages.count, 4)
        XCTAssertEqual(messages[0]["content"] as? String, "System")
        let calls = try XCTUnwrap(messages[2]["tool_calls"] as? [[String: any Sendable]])
        XCTAssertEqual(calls[0]["id"] as? String, "call-1")
        let function = try XCTUnwrap(calls[0]["function"] as? [String: any Sendable])
        let arguments = try XCTUnwrap(function["arguments"] as? [String: any Sendable])
        XCTAssertEqual(arguments["path"] as? String, "a.swift")
        XCTAssertEqual(messages[3]["tool_call_id"] as? String, "call-1")
        let tool = try XCTUnwrap(NativeMLXInference.toolSpecs(request)[0]["function"] as? [String: any Sendable])
        XCTAssertEqual(tool["name"] as? String, "read")
        let schema = try XCTUnwrap(tool["parameters"] as? [String: any Sendable])
        XCTAssertEqual(schema["required"] as? [String], ["path"])
    }

    func testNativeMLXReasoningAcrossChunkBoundaries() {
        var splitter = NativeMLXThinkingSplitter()
        XCTAssertEqual(splitter.feed("<thi"), [])
        XCTAssertEqual(splitter.feed("nk>reason</th"), [.reasoningDelta("reason")])
        XCTAssertEqual(splitter.feed("ink>answer"), [.textDelta("answer")])
        XCTAssertEqual(splitter.finish(), [])
        XCTAssertEqual(splitter.feed("a<"), [.textDelta("a")])
        XCTAssertEqual(splitter.finish(), [.textDelta("<")])
    }

    func testNativeMLXRuntimeDoesNotRequireAnInstalledExecutable() async throws {
        guard LlamaRuntimeInstaller.isAppleSilicon else { return }
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let runtime = try await MLXRuntimeInstaller.install(appSupport: root, onProgress: { _, _ in
            XCTFail("Native MLX must not download a runtime")
        })
        XCTAssertEqual(runtime.version, "Native Swift")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testLlamaRuntimeVersionComparison() {
        XCTAssertTrue(LlamaRuntimeInstaller.isNewer("b12100", than: "b12005"))
        XCTAssertFalse(LlamaRuntimeInstaller.isNewer("b12005", than: "b12005"))
        XCTAssertFalse(LlamaRuntimeInstaller.isNewer("b9999", than: "b12005"))
        XCTAssertFalse(LlamaRuntimeInstaller.isNewer("b12100", than: "homebrew"))
    }

    func testStableDiffusionRuntimeVersionsAndAssets() {
        XCTAssertEqual(StableDiffusionRuntimeInstaller.buildNumber("master-1030-0a06712"), 1030)
        XCTAssertTrue(StableDiffusionRuntimeInstaller.isNewer("master-1031-abc1234", than: "master-1030-0a06712"))
        XCTAssertFalse(StableDiffusionRuntimeInstaller.isNewer("master-1030-0a06712", than: "master-1030-0a06712"))
        // Builds past 9999 must not sort as older.
        XCTAssertTrue(StableDiffusionRuntimeInstaller.isNewer("master-10000-abc1234", than: "master-9999-abc1234"))
        XCTAssertFalse(StableDiffusionRuntimeInstaller.isNewer("master-1031-abc1234", than: "homebrew"))
        XCTAssertTrue(StableDiffusionRuntimeInstaller.isMacAsset("sd-master-0a06712-bin-Darwin-macOS-26.6.2-arm64.zip"))
        XCTAssertFalse(StableDiffusionRuntimeInstaller.isMacAsset("sd-master-0a06712-bin-win-cuda12-x64.zip"))
    }

    func testStableDiffusionRuntimeLocatesNewestManagedCopy() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for version in ["master-999-aaaaaaa", "master-1030-0a06712"] {
            let binary = StableDiffusionRuntimeInstaller.managedRoot(root).appending(path: "\(version)/sd-cli")
            try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: binary.path, contents: Data(), attributes: [.posixPermissions: 0o755])
        }
        let runtime = try XCTUnwrap(StableDiffusionRuntimeInstaller.locate(appSupport: root))
        XCTAssertEqual(runtime.version, "master-1030-0a06712")
        XCTAssertTrue(StableDiffusionRuntimeInstaller.isManaged(runtime, appSupport: root))

        try StableDiffusionRuntimeInstaller.removeManaged(appSupport: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: StableDiffusionRuntimeInstaller.managedRoot(root).path))
    }

    func testRemovingManagedLlamaRuntimeLeavesOtherCopies() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = LlamaRuntimeInstaller.managedRoot(root).appending(path: "b12005/build/bin/llama-server")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: binary.path, contents: Data(), attributes: [.posixPermissions: 0o755])

        let managed = LlamaRuntimeInstaller.Runtime(path: binary.path, version: "b12005")
        XCTAssertTrue(LlamaRuntimeInstaller.isManaged(managed, appSupport: root))
        XCTAssertFalse(LlamaRuntimeInstaller.isManaged(.init(path: "/opt/homebrew/bin/llama-server", version: "homebrew"), appSupport: root))

        try LlamaRuntimeInstaller.removeManaged(appSupport: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: LlamaRuntimeInstaller.managedRoot(root).path))
        XCTAssertNoThrow(try LlamaRuntimeInstaller.removeManaged(appSupport: root))
    }

    @MainActor
    func testSettingsSavedBeforeMLXToggleStillDecode() throws {
        let data = Data(#"{"idleMinutes":30,"defaultModelID":"a/b"}"#.utf8)
        let settings = try JSONDecoder().decode(LocalModelStore.Settings.self, from: data)
        XCTAssertEqual(settings.idleMinutes, 30)
        XCTAssertEqual(settings.defaultModelID, "a/b")
        XCTAssertFalse(settings.mlxDisabled)
    }

    /// The runtime list shows linked package versions; keep them in step with the lockfile.
    func testBuiltInRuntimeVersionsMatchPackageResolved() throws {
        let resolved = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "RxCode.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved")
        guard let data = try? Data(contentsOf: resolved) else { throw XCTSkip("Package.resolved is not readable from the test host.") }
        let pins = try XCTUnwrap((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["pins"] as? [[String: Any]])
        func version(_ identity: String) -> String? {
            (pins.first { $0["identity"] as? String == identity }?["state"] as? [String: Any])?["version"] as? String
        }
        XCTAssertEqual(version("mlx-swift"), LocalRuntimeComponent.mlxSwiftVersion)
        XCTAssertEqual(version("mlx-swift-lm"), LocalRuntimeComponent.mlxSwiftLMVersion)
    }

    func testGPUBufferUsageIncludesOnlyMetalAllocations() {
        let log = """
        load_tensors: Metal model buffer size = 1024.00 MiB
        load_tensors: CPU_Mapped model buffer size = 512.00 MiB
        llama_kv_cache: Metal KV buffer size = 128.50 MiB
        llama_context: Metal compute buffer size = 32.00 MiB
        """
        XCTAssertEqual(LlamaServerManager.gpuBufferBytes(in: log), 1_242_038_272)
        XCTAssertNil(LlamaServerManager.gpuBufferBytes(in: "MLX server ready"))
        XCTAssertNil(LlamaServerManager.gpuBufferBytes(in: "Metal buffer size = invalid MiB"))
    }

    func testLocalContextPreservesContractsAndExternalizesDocumentation() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let longText = String(repeating: "Detailed documentation. ", count: 200)
        let schema: JSONValue = .object([
            "type": .string("object"),
            "required": .array([.string("description")]),
            "properties": .object([
                "description": .object([
                    "type": .string("string"), "description": .string(longText),
                    "enum": .array([.string(longText)]),
                ]),
            ]),
        ])
        let input = HarnessModelRequest(model: "local", system: "Keep all instructions", messages: [.user("hi")],
            tools: [.init(name: "test", description: longText, parameters: schema)])
        let output = try LocalModelContext.compact(input, directory: directory)
        XCTAssertEqual(output.system, input.system)
        XCTAssertEqual(output.messages.count, 1)
        XCTAssertEqual(output.tools.map(\.name), ["test"])
        XCTAssertLessThan(output.tools[0].description.count, longText.count)
        XCTAssertEqual(output.tools[0].parameters["required"], schema["required"])
        XCTAssertEqual(output.tools[0].parameters["properties"]?["description"]?["enum"],
                       schema["properties"]?["description"]?["enum"])
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let full = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: file))
        XCTAssertEqual(full["description"], .string(longText))
        XCTAssertEqual(full["parameters"], schema)

        var discoverable = input
        discoverable.tools.append(.init(name: "read", description: "Read a file", parameters: .object([:])))
        let deferred = try LocalModelContext.compact(discoverable, directory: directory)
        XCTAssertEqual(deferred.tools.map(\.name), ["read"])
        let catalog = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("catalog-") })
        XCTAssertTrue(deferred.system.contains(catalog.lastPathComponent))
        XCTAssertTrue(try String(contentsOf: catalog, encoding: .utf8).contains(file.lastPathComponent))
        XCTAssertTrue(deferred.system.hasPrefix(input.system))
        discoverable.messages.append(.assistant("", toolCalls: [
            .init(id: "read-doc", name: "read", argumentsJSON: "{\"filePath\":\"\(file.path)\"}"),
        ]))
        let activated = try LocalModelContext.compact(discoverable, directory: directory)
        XCTAssertEqual(activated.tools.map(\.name), ["read", "test"])
        XCTAssertEqual(activated.tools[1].parameters, output.tools[0].parameters)
        XCTAssertEqual(activated.system, deferred.system)
    }

    func testStructuredMemoryToolsAreCallableBeforeServiceDiscovery() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let read = HarnessToolSpec(name: "read", description: "Read a file", parameters: .object([:]))
        let memory = IDEToolRegistry.memoryDatabaseTools.map {
            HarnessToolSpec(name: $0.name, description: $0.description, parameters: SDKJSON($0.inputSchema))
        }
        let service = HarnessToolSpec(name: "other_service", description: "Call an external service", parameters: .object([:]))
        let input = HarnessModelRequest(model: "local", system: "Instructions", messages: [.user("Remember a test result")],
            tools: [read, service] + memory)

        let result = try LocalModelContext.compact(input, directory: directory)

        XCTAssertEqual(result.tools, ([read] + memory).sorted { $0.name < $1.name })
    }

    func testSmallServiceToolsDoNotInflateInitialPrompt() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let core = HarnessToolSpec(name: "read", description: "Read a file", parameters: .object([:]))
        let services = (0..<100).map {
            HarnessToolSpec(name: "service_\($0)", description: "Perform a service operation", parameters: .object(["type": .string("object")]))
        }
        let input = HarnessModelRequest(model: "local", system: "Instructions", messages: [.user("hi")], tools: [core] + services)
        let result = try LocalModelContext.compact(input, directory: directory)
        XCTAssertEqual(result.tools, [core])
        XCTAssertLessThan(result.system.count - input.system.count, 1_000)
        XCTAssertFalse(result.system.contains("service_99"))
        let catalog = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("catalog-") })
        let text = try String(contentsOf: catalog, encoding: .utf8)
        XCTAssertTrue(text.contains("service_0:"))
        XCTAssertTrue(text.contains("service_99:"))
        var discovering = input
        discovering.messages.append(.assistant("", toolCalls: [.init(id: "catalog", name: "read", argumentsJSON: catalog.path)]))
        XCTAssertEqual(try LocalModelContext.compact(discovering, directory: directory).tools, [core])
        var reordered = input
        reordered.tools.reverse()
        let reorderedResult = try LocalModelContext.compact(reordered, directory: directory)
        XCTAssertEqual(reorderedResult.system, result.system)
        XCTAssertEqual(reorderedResult.tools, result.tools)
    }

    private let gigabyte: Int64 = 1_073_741_824

    func testQuantizationIsParsedFromFileNames() {
        XCTAssertEqual(LocalModelFormat.quantization(from: "Qwen3-8B-Q4_K_M.gguf"), "Q4_K_M")
        XCTAssertEqual(LocalModelFormat.quantization(from: "gpt-oss-20b-MXFP4.gguf"), "MXFP4")
        XCTAssertEqual(LocalModelFormat.quantization(from: "model-UD-Q4_K_XL.gguf"), "UD-Q4_K_XL")
        XCTAssertEqual(LocalModelFormat.quantization(from: "model-IQ4_XS.gguf"), "IQ4_XS")
        XCTAssertNil(LocalModelFormat.quantization(from: "model.gguf"))
    }

    func testParameterCountsFormatCompactly() {
        XCTAssertEqual(LocalModelFormat.parameters(8_190_735_360), "8.2B")
        XCTAssertEqual(LocalModelFormat.parameters(30_532_122_624), "31B")
        XCTAssertEqual(LocalModelFormat.parameters(600_000_000), "600M")
        XCTAssertNil(LocalModelFormat.parameters(nil))
    }

    func testSplitFilesAreGroupedIntoOneVariant() {
        let variants = HuggingFaceClient.group([
            ("Q4_K_M/model-Q4_K_M-00002-of-00002.gguf", 5),
            ("Q4_K_M/model-Q4_K_M-00001-of-00002.gguf", 10),
            ("model-Q8_0.gguf", 30),
        ])
        XCTAssertEqual(variants.count, 2)
        let split = try? XCTUnwrap(variants.first { $0.files.count == 2 })
        XCTAssertEqual(split?.files.first, "Q4_K_M/model-Q4_K_M-00001-of-00002.gguf")
        XCTAssertEqual(split?.sizeBytes, 15)
        XCTAssertEqual(split?.quantization, "Q4_K_M")
    }

    func testFitScalesWithGPUBudget() {
        let mac = LocalHardwareProfile(chip: "Test", memoryBytes: 32 * gigabyte, gpuBudgetBytes: 24 * gigabyte)
        XCTAssertEqual(mac.fit(forModelBytes: 5 * gigabyte), .recommended)
        XCTAssertEqual(mac.fit(forModelBytes: 17 * gigabyte), .fits)
        XCTAssertEqual(mac.fit(forModelBytes: 20 * gigabyte), .tight)
        XCTAssertEqual(mac.fit(forModelBytes: 40 * gigabyte), .tooLarge)
        XCTAssertTrue(LocalModelFit.tight.needsWarning)
        XCTAssertFalse(LocalModelFit.fits.needsWarning)
        XCTAssertEqual(mac.defaultContextSize, 32_768)
    }

    func testLocalModelPathsAreScopedPerRepo() {
        let model = LocalModelInfo(
            repoID: "Qwen/Qwen3-8B-GGUF", author: "Qwen", files: ["Qwen3-8B-Q4_K_M.gguf"],
            sizeBytes: 1, parameterCount: nil, contextLength: nil, architecture: nil,
            quantization: "Q4_K_M", downloadedAt: Date()
        )
        let root = URL(filePath: "/tmp/models")
        XCTAssertEqual(model.primaryFile(in: root).path, "/tmp/models/Qwen__Qwen3-8B-GGUF/Qwen3-8B-Q4_K_M.gguf")
        XCTAssertEqual(model.displayName, "Qwen3-8B · Q4_K_M")
    }

    func testNextPageIsReadFromTheLinkHeader() {
        let header = #"<https://huggingface.co/api/models?filter=mlx&cursor=abc>; rel="next""#
        XCTAssertEqual(HuggingFaceClient.nextPageURL(fromLinkHeader: header)?.absoluteString,
                       "https://huggingface.co/api/models?filter=mlx&cursor=abc")
        XCTAssertNil(HuggingFaceClient.nextPageURL(fromLinkHeader: #"<https://x>; rel="prev""#))
        XCTAssertNil(HuggingFaceClient.nextPageURL(fromLinkHeader: nil))
    }

    func testMLXSummaryReadsSafetensorsAndConfig() throws {
        let summary = try XCTUnwrap(HuggingFaceClient.summary([
            "id": "mlx-community/Qwen3-8B-4bit",
            "author": "mlx-community",
            "downloads": 10,
            "safetensors": ["total": 8_190_735_360],
            "config": ["model_type": "qwen3"],
        ], format: .mlx))
        XCTAssertEqual(summary.format, .mlx)
        XCTAssertEqual(summary.parameterCount, 8_190_735_360)
        XCTAssertEqual(summary.architecture, "qwen3")
    }

    func testMLXFilesSkipDocsAndKeepWeights() {
        let files = HuggingFaceClient.mlxFiles([
            ["type": "file", "path": ".gitattributes", "size": 1],
            ["type": "file", "path": "README.md", "size": 1],
            ["type": "file", "path": "config.json", "size": 2],
            ["type": "file", "path": "model.safetensors", "size": 1, "lfs": ["size": 100]],
            ["type": "directory", "path": "assets"],
        ])
        XCTAssertEqual(files.map(\.path), ["config.json", "model.safetensors"])
        XCTAssertEqual(files.reduce(0) { $0 + $1.size }, 102)
    }

    func testMLXQuantizationAndNames() {
        XCTAssertEqual(LocalModelFormat.mlxQuantization(repoID: "mlx-community/Qwen3-8B-4bit", bits: nil), "4-bit")
        XCTAssertEqual(LocalModelFormat.mlxQuantization(repoID: "mlx-community/Qwen3-8B-bf16", bits: nil), "BF16")
        XCTAssertEqual(LocalModelFormat.mlxQuantization(repoID: "lmstudio-community/Qwen3-8B-MLX", bits: 6), "6-bit")
        let model = LocalModelInfo(
            repoID: "mlx-community/Qwen3-8B-4bit", author: "mlx-community", files: ["config.json", "model.safetensors"],
            sizeBytes: 1, parameterCount: nil, contextLength: nil, architecture: nil,
            quantization: "4-bit", downloadedAt: Date(), format: .mlx
        )
        XCTAssertEqual(model.id, "mlx-community/Qwen3-8B-4bit")
        XCTAssertEqual(model.displayName, "Qwen3-8B-4bit")
        XCTAssertEqual(model.primaryFile(in: URL(filePath: "/tmp/models")).path, "/tmp/models/mlx-community__Qwen3-8B-4bit")
    }

    func testModelsSavedBeforeMLXDecodeAsGGUF() throws {
        let json = #"{"repoID":"Qwen/Qwen3-8B-GGUF","author":"Qwen","files":["a.gguf"],"sizeBytes":1,"downloadedAt":0}"#
        let model = try JSONDecoder().decode(LocalModelInfo.self, from: Data(json.utf8))
        XCTAssertEqual(model.format, .gguf)
    }
}

nonisolated private struct LargeCatalogFixtureTool: HarnessTool {
    let name = "large_service_fixture"
    var description: String { String(repeating: "Long service documentation. ", count: 8000) }
    let parameters: JSONValue = .object(["type": .string("object")])
    func execute(_ input: JSONValue, context: HarnessToolContext) async throws -> HarnessToolOutput {
        throw HarnessModelError.unavailable("This fixture must not be invoked.")
    }
}

private actor LocalCompactionProbe: HarnessModel {
    nonisolated let contextWindow: Int? = 32768
    let directory: URL
    private var calls = 0
    private var raw = 0
    private var prepared = 0
    init(directory: URL) { self.directory = directory }
    func counts() -> (calls: Int, raw: Int, prepared: Int) { (calls, raw, prepared) }
    nonisolated func send(_ request: HarnessModelRequest) -> AsyncThrowingStream<HarnessModelChunk, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let count = try await capture(request)
                    continuation.yield(.textDelta("Hello"))
                    continuation.yield(.usage(.init(inputTokens: count, outputTokens: 1)))
                    continuation.yield(.finished(reason: "stop"))
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    private func capture(_ request: HarnessModelRequest) throws -> Int {
        calls += 1
        raw = TokenEstimator.estimate(system: request.system, messages: request.messages, tools: request.tools)
        let actual = try LocalModelContext.compact(request, directory: directory)
        prepared = TokenEstimator.estimate(system: actual.system, messages: actual.messages, tools: actual.tools)
        try LocalModelContext.checkCompaction(actual, promptTokens: prepared, contextSize: 32768)
        return prepared
    }
}
