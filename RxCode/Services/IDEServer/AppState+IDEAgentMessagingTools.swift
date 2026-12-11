import Foundation
import os
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import UniformTypeIdentifiers

// MARK: - Messaging tools (Agents tab)

/// The calls themselves are the messages: the conversation and paired phones
/// draw each `AgentMessagingTool` call from the transcript. The handlers check
/// the arguments, so a bad call fails visibly to the agent instead of showing
/// nothing, and prepare the files the agent sends.
extension AppState {
    func handleAgentMessagingTool(
        _ kind: AgentMessagingTool.Kind,
        agent: AgentProfile,
        role: AgentPromptBuilder.Role,
        arguments: JSONValue,
        sessionKey: String
    ) async throws -> JSONValue {
        guard role == .conversation else {
            throw IDEToolError.notSupported("\(kind.rawValue) is only available in the agent's own conversation. Report to the agent that assigned this work instead.")
        }
        switch kind {
        case .text:
            let text = arguments["text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !text.isEmpty else { throw IDEToolError.invalidArguments("text is required: the message to send.") }
            guard text.count <= AgentMessagingTool.textLimit else {
                throw IDEToolError.invalidArguments("The message is too long. Send several short messages, one call each.")
            }
            return textResult("Sent.")
        case .tapback:
            let reaction = arguments["reaction"]?.stringValue?.lowercased() ?? ""
            guard AgentMessagingTool.reactions.contains(reaction) else {
                throw IDEToolError.invalidArguments("reaction must be one of \(AgentMessagingTool.reactions.joined(separator: ", ")).")
            }
            let quote = arguments["message"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !quote.isEmpty else {
                throw IDEToolError.invalidArguments("message is required: the exact text of the user's message you react to.")
            }
            return textResult(reaction == "remove" ? "Reaction removed." : "Reacted.")
        case .image, .attachment:
            let paths = try Self.agentFilePaths(kind, arguments: arguments)
            // Copies and uploads run side by side; the stack keeps the order given.
            let files = try await withThrowingTaskGroup(of: (Int, AgentSentFile).self) { group in
                for (index, path) in paths.enumerated() {
                    group.addTask { (index, try await self.sendAgentFile(kind, path: path, agent: agent)) }
                }
                var sent: [(Int, AgentSentFile)] = []
                for try await file in group { sent.append(file) }
                return sent.sorted { $0.0 < $1.0 }.map(\.1)
            }
            guard let result = AgentSentFile.combined(files) else {
                throw IDEToolError.invalidArguments("path is required: the file to send.")
            }
            return textResult(result.encoded())
        }
    }

    /// The paths a file call sends: `path`, and for images also `paths`.
    private nonisolated static func agentFilePaths(_ kind: AgentMessagingTool.Kind, arguments: JSONValue) throws -> [String] {
        var paths: [String] = []
        if let path = arguments["path"]?.stringValue { paths.append(path) }
        if kind == .image, let list = arguments["paths"]?.arrayValue {
            paths += list.compactMap(\.stringValue)
        }
        var seen = Set<String>()
        paths = paths.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !paths.isEmpty else {
            throw IDEToolError.invalidArguments(kind == .image
                ? "paths is required: the image files to send."
                : "path is required: the file to send.")
        }
        guard paths.count <= AgentMessagingTool.imageLimit else {
            throw IDEToolError.invalidArguments("Send at most \(AgentMessagingTool.imageLimit) images in one call.")
        }
        return paths
    }

    /// Keeps a copy of the file on this Mac and uploads an encrypted copy for
    /// paired phones. Returns what the tool reports to the agent.
    private func sendAgentFile(_ kind: AgentMessagingTool.Kind, path rawPath: String, agent: AgentProfile) async throws -> AgentSentFile {
        let root = URL(fileURLWithPath: agentWorkingDirectory(agent), isDirectory: true)
        let source = URL(fileURLWithPath: (rawPath as NSString).expandingTildeInPath, relativeTo: root)
            .standardizedFileURL.resolvingSymlinksInPath()
        let isImage = kind == .image
        let agentID = agent.id
        let maximum = AgentAttachmentTransfer.maximumSize
        let (copy, pixels) = try await Task.detached(priority: .userInitiated) { () throws -> (URL, CGSize?) in
            let values = try? source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true else {
                throw IDEToolError.invalidArguments("No file at \(source.path).")
            }
            guard (values?.fileSize ?? 0) <= maximum else {
                throw IDEToolError.invalidArguments("\(source.lastPathComponent) is larger than 25 MB.")
            }
            var pixels: CGSize?
            if isImage {
                let ext = source.pathExtension.lowercased()
                let declared = AttachmentFactory.imageExtensions.contains(ext)
                    || UTType(filenameExtension: ext)?.conforms(to: .image) == true
                guard declared else {
                    throw IDEToolError.invalidArguments("\(source.lastPathComponent) is not an image. Send it with ide__agent_send_attachment.")
                }
                // The conversation reserves a horizontal or vertical frame from this.
                pixels = ImagePixelSize.read(at: source)
            }
            return (try AgentSentFileStore.keepCopy(of: source, agentID: agentID), pixels)
        }.value

        var file = AgentSentFile(kind: isImage ? "image" : "file", name: source.lastPathComponent, file: copy.path,
                                 width: pixels.map { Int($0.width) }, height: pixels.map { Int($0.height) })
        guard let token = await rxAuth.accessToken() else { return file }
        do {
            let transfer = try await Self.uploadSentFile(copy, isImage: isImage, token: token)
            AgentSentFileStore.shared.record(transfer, for: copy.path)
            file.expiresAt = transfer.expiresAt
        } catch {
            // The Mac copy is enough for the conversation; the phone asks the
            // Mac for images it can't download.
            logger.error("Uploading an agent file failed: \(error.localizedDescription, privacy: .public)")
        }
        return file
    }

    private nonisolated static func uploadSentFile(_ url: URL, isImage: Bool, token: String) async throws -> AgentFileTransfer {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let prepared = isImage
            ? try AgentAttachmentTransfer.prepareUpload(data, filename: url.lastPathComponent, requiresImage: true)
            : (data: data, filename: url.lastPathComponent, isImage: false)
        let reference = try await AgentAttachmentTransfer.upload(prepared.data, filename: prepared.filename, token: token) { _, _ in }
        let expiresAt = Calendar.current.date(byAdding: .day, value: AgentMessagingTool.fileRetentionDays, to: .now)
        return AgentFileTransfer(ticket: reference.ticket, key: reference.key, size: reference.size,
                                 filename: reference.filename, expiresAt: expiresAt)
    }

    /// Adds the phone copy's capability to the messaging calls of a message
    /// before it goes to paired devices over the encrypted channel.
    func messageWithAgentFileTransfers(_ message: ChatMessage) -> ChatMessage {
        guard message.role == .assistant, message.usesAgentMessagingTools else { return message }
        var result = message
        let store = AgentSentFileStore.shared
        for (index, block) in message.blocks.enumerated() {
            guard let tool = block.toolCall else { continue }
            let files = AgentMessagingTool.sentFiles(of: tool)
            guard files.contains(where: { $0.transfer == nil && store.transfer(for: $0.file) != nil }) else { continue }
            let withTransfers = files.map { file in
                var file = file
                if file.transfer == nil { file.transfer = store.transfer(for: file.file) }
                return file
            }
            guard let combined = AgentSentFile.combined(withTransfers) else { continue }
            result.blocks[index].toolCall?.result = combined.encoded()
        }
        return result
    }
}
