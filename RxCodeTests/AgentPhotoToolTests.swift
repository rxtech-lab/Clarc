import CryptoKit
import ImageIO
import RxCodeCore
import XCTest
@testable import RxCode

private struct AgentPhotoToolFixture: Encodable {
    let message: ChatMessage
    let ciphertext: Data
}

private actor PhotoUploadCalls {
    private(set) var data: [Data] = []
    func record(_ photo: Data) { data.append(photo) }
}

@MainActor
final class AgentPhotoToolTests: XCTestCase {
    private let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+lm1sAAAAASUVORK5CYII=")!
    private let photoToolName = IDEToolRegistry.sendAttachmentTool.name

    func testRegisteredToolDispatchSendsOneNativeMessageAndRestoresClaudeHistory() async throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("synthetic.png")
        let input = try makeLandscapePNG()
        try input.write(to: source)
        let (state, summary) = makeState(folder: folder)
        let uploads = PhotoUploadCalls()
        let webP = try XCTUnwrap(WebPEncoder.encode(imageData: input))
        let key = SymmetricKey(size: .bits256)
        let ciphertext = try XCTUnwrap(AES.GCM.seal(webP, using: key).combined)
        let reference = AgentPhotoReference(ticket: "synthetic-tool-ticket", key: key.withUnsafeBytes { Data($0) },
                                            filename: "Mountain study.webp", size: webP.count,
                                            expiresAt: .now.addingTimeInterval(7 * 24 * 60 * 60))
        state.agentPhotoUploader = { bytes in
            await uploads.record(bytes)
            return reference
        }

        let tools = await state.ideAvailableTools(forSession: summary.id)
        XCTAssertTrue(tools.contains { $0.name == "send_attachment" })
        let localTools = await state.inProcessAgentTools(sessionKey: summary.id, role: .mainAgent)
        XCTAssertTrue(localTools.tools.contains { $0.name == photoToolName })
        let caption = "Here’s the mountain study."
        let arguments: JSONValue = .object([
            "path": .string(source.path), "request_id": .string("fixture-one"), "caption": .string(caption),
        ])
        let sent = try await state.ideHandleToolCall(name: photoToolName, arguments: arguments, sessionKey: summary.id)
        try FileManager.default.removeItem(at: source)
        let retried = try await state.ideHandleToolCall(name: photoToolName, arguments: arguments, sessionKey: summary.id)
        XCTAssertEqual(sent, retried)

        let messages = state.stateForSession(summary.id).messages
        let photo = try XCTUnwrap(messages.last)
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(photo.role, .assistant)
        XCTAssertEqual(photo.agentPhoto, reference)
        XCTAssertEqual(photo.attachmentPaths, [])
        XCTAssertEqual(photo.content, caption)
        XCTAssertTrue(photo.toolCalls.isEmpty)
        let uploaded = await uploads.data
        XCTAssertEqual(uploaded, [input])
        let publicResult = try XCTUnwrap(sent["content"]?[0]?["text"]?.stringValue)
        XCTAssertFalse(publicResult.contains(source.path))
        XCTAssertFalse(publicResult.contains(reference.ticket))

        // CLI-owned sessions have no RxCode JSON transcript. The persisted photo
        // still appears on reopen and in the next mobile Agent transcript snapshot.
        let reader = ThreadStoreReader(container: state.threadStore.container)
        let persistence = PersistenceService(metaStore: state.core.metaStore, cliStore: state.core.cliStore,
                                             baseURL: folder, threadReader: reader)
        let reopened = await persistence.loadFullSession(summary: summary, cwd: folder.path)
        XCTAssertEqual(reopened?.messages, [photo])
        let mobile = await state.fullMobileMessages(for: summary.id)
        XCTAssertEqual(mobile, [photo])
        if let path = ProcessInfo.processInfo.environment["RXCODE_AGENT_PHOTO_TEST_EXPORT"] {
            let projected = try XCTUnwrap(mobile?.first)
            let fixture = AgentPhotoToolFixture(message: projected, ciphertext: ciphertext)
            try JSONEncoder().encode(fixture).write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }

    func testToolRetriesARealPhotoWithinTheSameTurnAndKeepsFailuresOutOfChat() async throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try png.write(to: folder.appendingPathComponent("synthetic.png"))
        let (state, summary) = makeState(folder: folder)
        state.agentPhotoUploader = { _ in throw URLError(.notConnectedToInternet) }
        let arguments: JSONValue = .object(["path": .string("synthetic.png"), "caption": .string("Synthetic preview")])
        do {
            _ = try await state.ideHandleToolCall(name: photoToolName, arguments: arguments, sessionKey: summary.id)
            XCTFail("Unexpected upload success")
        } catch IDEToolError.handlerFailed { }
        XCTAssertTrue(state.stateForSession(summary.id).messages.isEmpty)

        let reference = makeReference()
        let uploads = PhotoUploadCalls()
        state.agentPhotoUploader = { bytes in
            await uploads.record(bytes)
            return reference
        }
        let first = try await state.ideHandleToolCall(name: photoToolName, arguments: arguments, sessionKey: summary.id)
        let second = try await state.ideHandleToolCall(name: photoToolName, arguments: arguments, sessionKey: summary.id)
        XCTAssertEqual(first, second)
        let uploaded = await uploads.data
        XCTAssertEqual(uploaded.count, 1)
        XCTAssertEqual(state.stateForSession(summary.id).messages.first?.content, "Synthetic preview")
    }

    func testToolRejectsOtherSessionsNonImagesAndSymlinkEscapes() async throws {
        let folder = try makeTempFolder()
        let outside = try makeTempFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: outside)
        }
        let privatePhoto = outside.appendingPathComponent("private.png")
        try png.write(to: privatePhoto)
        try Data("not a photo".utf8).write(to: folder.appendingPathComponent("invalid.png"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("linked.png"), withDestinationURL: privatePhoto)

        let (state, summary) = makeState(folder: folder)
        for path in [privatePhoto.path, "invalid.png", "linked.png"] {
            do {
                _ = try await state.ideHandleToolCall(name: photoToolName, arguments: .object(["path": .string(path)]), sessionKey: summary.id)
                XCTFail("Unauthorized or invalid photo accepted")
            } catch IDEToolError.invalidArguments { }
        }
        do {
            _ = try await state.ideHandleToolCall(name: photoToolName, arguments: .object(["path": .string("linked.png")]), sessionKey: "ordinary-project")
            XCTFail("Tool accepted an unrelated conversation")
        } catch IDEToolError.notSupported { }
        XCTAssertTrue(state.stateForSession(summary.id).messages.isEmpty)
    }

    func testMobileProjectionRemovesToolPathsAndKeepsOrdinaryChatTools() async throws {
        let folder = try makeTempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (state, summary) = makeState(folder: folder)
        let photoCall = ToolCall(id: "tool-call", name: IDEToolRegistry.mcpToolPrefix + photoToolName,
                                 input: ["path": .string("/private/source.png")], result: "Private error data")
        state.updateState(summary.id) { $0.messages = [ChatMessage(role: .assistant, blocks: [.toolCall(photoCall)])] }
        let mobile = await state.fullMobileMessages(for: summary.id)
        XCTAssertEqual(mobile?.first?.blocks.first?.toolCall?.input, [:])
        XCTAssertEqual(mobile?.first?.blocks.first?.toolCall?.result, "Photo sent.")
        XCTAssertEqual(state.stateForSession(summary.id).messages.first?.blocks.first?.toolCall?.input, photoCall.input)
    }

    private func makeState(folder: URL) -> (AppState, ChatSession.Summary) {
        let state = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        state.threadStore = .inMemory(baseURL: folder)
        let agent = AgentProfile(name: "Photo fixture", workingDirectory: folder.path)
        let session = ChatSession(id: UUID().uuidString, projectId: agent.id, agentProvider: .claudeCode, origin: .cliBacked)
        state.agentProfiles = [agent]
        state.agentHubLoaded = true
        state.allSessionSummaries = [session.summary]
        state.registerAgentSession(session.id, projectId: agent.id)
        state.updateState(session.id) {
            $0.agentProvider = .claudeCode
            $0.activeStreamId = UUID()
            $0.isStreaming = true
        }
        return (state, session.summary)
    }

    private func makeLandscapePNG() throws -> Data {
        let width = 420
        let height = 264
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
                                             bitsPerComponent: 8, bytesPerRow: width * 4,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.26, green: 0.55, blue: 0.82, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(red: 1, green: 0.83, blue: 0.49, alpha: 1)
        context.fillEllipse(in: CGRect(x: 310, y: 169, width: 60, height: 60))
        context.setFillColor(red: 0.27, green: 0.37, blue: 0.58, alpha: 1)
        context.move(to: CGPoint(x: 0, y: 58))
        for peak in [CGPoint(x: 128, y: 187), CGPoint(x: 240, y: 74), CGPoint(x: 308, y: 146), CGPoint(x: 420, y: 58)] {
            context.addLine(to: peak)
        }
        context.closePath()
        context.fillPath()
        context.setFillColor(red: 0.14, green: 0.39, blue: 0.40, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: 57))
        let image = try XCTUnwrap(context.makeImage())
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    private func makeTempFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func makeReference() -> AgentPhotoReference {
        .init(ticket: "synthetic-ticket", key: Data(repeating: 1, count: 32), filename: "Photo.webp",
              size: 12, expiresAt: Date.now.addingTimeInterval(7 * 24 * 60 * 60))
    }
}
