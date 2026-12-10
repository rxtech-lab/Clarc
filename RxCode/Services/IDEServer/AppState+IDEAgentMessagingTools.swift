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
            let file = try await sendAgentFile(kind, agent: agent, arguments: arguments)
            return textResult(file.encoded())
        }
    }

    /// Keeps a copy of the file on this Mac and uploads an encrypted copy for
    /// paired phones. Returns what the tool reports to the agent.
    private func sendAgentFile(_ kind: AgentMessagingTool.Kind, agent: AgentProfile, arguments: JSONValue) async throws -> AgentSentFile {
        let rawPath = arguments["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !rawPath.isEmpty else { throw IDEToolError.invalidArguments("path is required: the file to send.") }
        let root = URL(fileURLWithPath: agentWorkingDirectory(agent), isDirectory: true)
        let source = URL(fileURLWithPath: (rawPath as NSString).expandingTildeInPath, relativeTo: root)
            .standardizedFileURL.resolvingSymlinksInPath()
        let isImage = kind == .image
        let agentID = agent.id
        let maximum = AgentAttachmentTransfer.maximumSize
        let copy = try await Task.detached(priority: .userInitiated) { () throws -> URL in
            let values = try? source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true else {
                throw IDEToolError.invalidArguments("No file at \(source.path).")
            }
            guard (values?.fileSize ?? 0) <= maximum else {
                throw IDEToolError.invalidArguments("The file is larger than 25 MB.")
            }
            if isImage {
                let ext = source.pathExtension.lowercased()
                let declared = AttachmentFactory.imageExtensions.contains(ext)
                    || UTType(filenameExtension: ext)?.conforms(to: .image) == true
                guard declared else {
                    throw IDEToolError.invalidArguments("\(source.lastPathComponent) is not an image. Send it with ide__agent_send_attachment.")
                }
            }
            return try AgentSentFileStore.keepCopy(of: source, agentID: agentID)
        }.value

        var file = AgentSentFile(kind: isImage ? "image" : "file", name: source.lastPathComponent, file: copy.path)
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
        for (index, block) in message.blocks.enumerated() {
            guard let tool = block.toolCall, var file = AgentMessagingTool.sentFile(of: tool), file.transfer == nil,
                  let transfer = AgentSentFileStore.shared.transfer(for: file.file) else { continue }
            file.transfer = transfer
            result.blocks[index].toolCall?.result = file.encoded()
        }
        return result
    }
}
