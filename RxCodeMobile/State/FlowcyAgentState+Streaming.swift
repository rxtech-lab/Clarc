import Foundation
import RxCodeCore

extension FlowcyAgentState {
    func turn(
        conversationID: UUID,
        requestID: UUID,
        tools: FlowcyToolsState,
        cloud: MobileCloudState,
        current: UUID,
        modelID: String?
    ) async throws {
        // Each model step is separated from tool execution so writes can require native consent.
        for _ in 0..<8 {
            try Task.checkCancellation()
            guard generationByConversation[conversationID] == current else { throw CancellationError() }
            setProgress(nil, for: conversationID)

            guard let currentHistory = conversationIndex(for: conversationID).map({ conversations[$0].history }) else {
                throw CancellationError()
            }

            func request(includingLocalTools: Bool, includeMetadata: Bool) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
                let available = tools.tools + (includingLocalTools ? Self.localTools : [])
                let declared = try available.map { tool -> JSONValue in
                    try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(tool))
                }
                var fields: [String: JSONValue] = ["messages": .array(currentHistory), "tools": .array(declared)]
                if let modelID { fields["modelId"] = .string(modelID) }
                if includeMetadata {
                    fields["conversationId"] = .string(conversationID.uuidString)
                    fields["requestId"] = .string(requestID.uuidString)
                }
                let body: JSONValue = .object(fields)
                return try await api.request(path: "agent/chat", body: body)
            }

            let bytes: URLSession.AsyncBytes, response: HTTPURLResponse
            do {
                (bytes, response) = try await request(
                    includingLocalTools: declaresLocalTools,
                    includeMetadata: sendsConversationMetadata
                )
            } catch FlowcyError.transport(400) where sendsConversationMetadata {
                // Retry without metadata first in case an older endpoint validates strict keys.
                sendsConversationMetadata = false
                do {
                    (bytes, response) = try await request(
                        includingLocalTools: declaresLocalTools,
                        includeMetadata: false
                    )
                } catch FlowcyError.transport(400) where declaresLocalTools {
                    (bytes, response) = try await request(includingLocalTools: false, includeMetadata: false)
                    declaresLocalTools = false
                }
            } catch FlowcyError.transport(400) where declaresLocalTools {
                // The request is validated before metering, so retrying without the local tools is free.
                (bytes, response) = try await request(includingLocalTools: false, includeMetadata: false)
                declaresLocalTools = false
            }

            guard response.value(forHTTPHeaderField: "Content-Type")?.contains("application/x-ndjson") == true else {
                throw FlowcyError.protocolError
            }

            let messageID = UUID()
            guard let convIdx = conversationIndex(for: conversationID) else { throw CancellationError() }
            conversations[convIdx].messages.append(.init(id: messageID, role: "assistant", text: ""))
            conversations[convIdx].updatedAt = .now
            if conversationID == activeConversationID { syncActiveConversationSnapshot() }

            var calls: [(String, FlowcyTool, JSONValue)] = []
            var finished = false
            var text = ""
            for try await line in bytes.lines {
                try Task.checkCancellation()
                guard generationByConversation[conversationID] == current else { throw CancellationError() }
                if line.isEmpty { continue }
                guard line.utf8.count <= 1_000_000 else { throw FlowcyError.protocolError }
                let event = try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))
                switch event["type"]?.stringValue {
                case "text":
                    let delta = event["text"]?.stringValue ?? ""
                    text += delta
                    guard text.utf8.count <= 1_000_000 else { throw FlowcyError.protocolError }
                    mutateMessage(id: messageID, in: conversationID) { $0.text = text }
                case "tool-call":
                    guard let name = event["name"]?.stringValue, let id = event["id"]?.stringValue,
                          let tool = (tools.tools + Self.localTools).first(where: { $0.name == name }),
                          let arguments = event["arguments"] else { throw FlowcyError.protocolError }
                    calls.append((id, tool, arguments))
                    var input: [String: JSONValue] = ["arguments": arguments]
                    if case .object(let object) = arguments { input = object }
                    mutateMessage(id: messageID, in: conversationID) { message in
                        if message.toolCalls == nil { message.toolCalls = [] }
                        message.toolCalls?.append(ToolCall(id: id, name: name, input: input))
                    }
                case "finish": finished = true
                case "error": throw FlowcyError.message("The agent could not complete its response. Try again.")
                default: throw FlowcyError.protocolError
                }
            }
            guard finished else { throw FlowcyError.message("The reply was interrupted. Retry to continue.") }

            // Ensure replies that emit a `show_ui` card without prose also save an ordinary
            // plain-text summary so older clients and reopens always show a readable answer.
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let convIdx = conversationIndex(for: conversationID),
               let msgIdx = conversations[convIdx].messages.firstIndex(where: { $0.id == messageID }),
               let toolCalls = conversations[convIdx].messages[msgIdx].toolCalls {
                let fallback = Self.resolvedOutcomeText(text: text, toolCalls: toolCalls)
                if !fallback.isEmpty {
                    text = fallback
                    mutateMessage(id: messageID, in: conversationID) { $0.text = fallback }
                }
            }

            var content: [JSONValue] = []
            if !text.isEmpty { content.append(.object(["type": .string("text"), "text": .string(text)])) }
            for (id, tool, arguments) in calls {
                content.append(.object(["type": .string("tool-call"), "toolCallId": .string(id), "toolName": .string(tool.name), "input": arguments]))
            }
            let assistant: JSONValue = .object(["role": .string("assistant"), "content": .array(content)])
            if calls.isEmpty {
                if !content.isEmpty, let convIdx = conversationIndex(for: conversationID) {
                    conversations[convIdx].history.append(assistant)
                }
                return
            }

            var results: [JSONValue] = []
            for (id, tool, arguments) in calls {
                try Task.checkCancellation()
                let allowed: Bool
                if tool.isReadOnly {
                    allowed = true
                } else {
                    markRequestState(.awaitingApproval, requestID: requestID, in: conversationID)
                    MobileHaptics.attentionNeeded()
                    allowed = await withCheckedContinuation { continuation in
                        approvalByConversation[conversationID] = continuation
                        let pending = FlowcyPendingTool(
                            id: id,
                            conversationID: conversationID,
                            requestID: requestID,
                            tool: tool,
                            arguments: arguments
                        )
                        pendingToolByConversation[conversationID] = pending
                        if conversationID == activeConversationID { pendingTool = pending }
                    }
                }
                try Task.checkCancellation()
                setProgress("Running \(tool.name)…", for: conversationID)
                let result: JSONValue
                if JSONUITool.matches(tool.name) {
                    // Drawn by the transcript from the call's arguments; only validation runs here.
                    do {
                        result = .object(["content": .array([.object(["type": .string("text"), "text": .string(try JSONUITool.result(for: arguments, supportsDialog: false))])])])
                    } catch {
                        result = .object(["isError": .bool(true), "content": .array([.object(["type": .string("text"), "text": .string(error.localizedDescription)])])])
                    }
                } else if allowed {
                    do {
                        if !tool.isReadOnly { performedWriteByConversation[conversationID] = true }
                        result = try await tools.call(tool, arguments: arguments)
                        if !tool.isReadOnly && result["isError"]?.boolValue != true {
                            await cloud.refresh()
                            for project in cloud.projects { try? await cloud.loadBoard(project.id) }
                            NotificationCenter.default.post(name: .flowcyDashboardChanged, object: nil)
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        result = .object(["isError": .bool(true), "content": .array([.object(["type": .string("text"), "text": .string(error.localizedDescription)])])])
                    }
                } else {
                    result = .object(["isError": .bool(true), "message": .string("The user denied this tool call.")])
                }
                guard generationByConversation[conversationID] == current else { throw CancellationError() }
                let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let output = String(decoding: try encoder.encode(result), as: UTF8.self)
                mutateMessage(id: messageID, in: conversationID) { message in
                    if let callIndex = message.toolCalls?.firstIndex(where: { $0.id == id }) {
                        message.toolCalls?[callIndex].result = output
                        message.toolCalls?[callIndex].isError = result["isError"]?.boolValue == true
                    }
                }
                results.append(.object(["type": .string("tool-result"), "toolCallId": .string(id), "toolName": .string(tool.name), "output": .object(["type": .string("json"), "value": result])]))
            }
            if let convIdx = conversationIndex(for: conversationID) {
                conversations[convIdx].history.append(assistant)
                conversations[convIdx].history.append(.object(["role": .string("tool"), "content": .array(results)]))
                conversations[convIdx].updatedAt = .now
            }
            persist()
        }
        throw FlowcyError.message("The agent reached its tool limit. Send another prompt to continue.")
    }
}

extension Notification.Name { static let flowcyDashboardChanged = Notification.Name("flowcyDashboardChanged") }
