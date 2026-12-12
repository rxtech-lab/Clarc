import Foundation
import RxCodeCore

extension AppState {
    func handleThreadTempFiles(name: String, arguments: JSONValue, sessionKey: String) async throws -> JSONValue {
        let sessionID = resolveCurrentSessionId(sessionKey)
        guard let streamID = sessionStates[sessionID]?.activeStreamId,
              let scope = cleanupScope(for: sessionID, requestingStream: streamID) else {
            throw IDEToolError.notSupported("Temporary files require an active thread with no background tasks.")
        }
        if name == IDEToolRegistry.listThreadTempFiles.name {
            guard arguments.objectValue?.isEmpty == true else {
                throw IDEToolError.invalidArguments("Listing temporary files takes no arguments.")
            }
            var results = [JSONValue]()
            for item in await scope.items() {
                try Task.checkCancellation()
                let bytes = await item.allocatedBytes()
                results.append(.object([
                    "id": .string(item.id), "path": .string(item.url.path),
                    "directory": .bool(item.isDirectory), "managed": .bool(item.isManaged),
                    "allocated_bytes": bytes.map { .number(Double($0)) } ?? .null
                ]))
            }
            return jsonTextResult(.object(["items": .array(results)]))
        }

        guard name == IDEToolRegistry.cleanThreadTempFiles.name, arguments.objectValue?.count == 1,
              let ids = arguments["ids"]?.arrayValue, (1...10).contains(ids.count),
              Set(ids.compactMap(\.stringValue)).count == ids.count else {
            throw IDEToolError.invalidArguments("Pass 1–10 distinct temporary item IDs from ide__list_thread_temp_files.")
        }
        let requested = Set(ids.compactMap(\.stringValue))
        let selected = await scope.items().filter { requested.contains($0.id) }
        guard selected.count == requested.count else {
            throw IDEToolError.invalidArguments("The selection is unavailable or has changed. List this thread's temporary files again.")
        }
        try Task.checkCancellation()
        let paths = selected.map(\.url.path).joined(separator: "\n")
        let request = ConfirmationTool.Request(
            title: "Move temporary files to Trash?",
            message: "This includes all folder contents. Some items may be shared with other threads. Empty Trash in Finder to reclaim space.\n\n" + paths,
            confirmLabel: "Move to Trash", isDestructive: true
        )
        guard await requestAgentConfirmation(request, sessionKey: sessionKey) else {
            return jsonTextResult(.object(["status": .string("cancelled"), "moved": .array([])]))
        }
        try Task.checkCancellation()
        guard let current = cleanupScope(for: sessionKey, requestingStream: streamID) else {
            throw IDEToolError.handlerFailed("The thread changed while waiting. Nothing was moved.")
        }
        let moved = await current.trash(selected)
        let skipped = selected.filter { !moved.contains($0) }
        return jsonTextResult(.object([
            "status": .string(skipped.isEmpty ? "completed" : "incomplete"),
            "moved": .array(moved.map { .string($0.url.path) }),
            "skipped": .array(skipped.map { .string($0.url.path) })
        ]))
    }
}
