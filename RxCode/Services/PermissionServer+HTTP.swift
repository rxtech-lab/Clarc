import Foundation
import Network

extension PermissionServer {
    /// Generate the hook settings JSON that should be passed to `claude --settings`.
    static func generateHookSettings(url: String) -> String {
        let settings: [String: Any] = [
            "hooks": [
                "PreToolUse": [
                    [
                        "matcher": "^(Bash|Edit|Write|MultiEdit|AskUserQuestion|ExitPlanMode|exit_plan_mode|mcp__.*)$",
                        "hooks": [
                            [
                                "type": "http",
                                "url": url,
                                "timeout": 300
                            ]
                        ]
                    ]
                ]
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]),
              let json = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return json
    }

    // MARK: - TCP / HTTP Helpers

    /// Read raw bytes from the connection until we have a complete HTTP request.
    func readHTTPRequest(_ connection: NWConnection) async throws -> Data {
        var buffer = Data()
        let headerEnd = Data("\r\n\r\n".utf8)

        // Phase 1: Read until we find the end of headers.
        while !buffer.contains(headerEnd) {
            let chunk = try await readChunk(connection, maxLength: 8192)
            guard !chunk.isEmpty else { throw PermissionServerError.connectionClosed }
            buffer.append(chunk)
        }

        // Phase 2: If there's a Content-Length, read the body too.
        guard let headerRange = buffer.range(of: headerEnd) else {
            throw PermissionServerError.malformedRequest
        }
        let headerData = buffer[buffer.startIndex..<headerRange.lowerBound]
        let headerString = String(data: headerData, encoding: .utf8) ?? ""
        let contentLength = parseContentLength(from: headerString)

        if contentLength > 0 {
            let bodyStart = headerRange.upperBound
            let bodyBytesRead = buffer.count - buffer.distance(from: buffer.startIndex, to: bodyStart)
            var remaining = contentLength - bodyBytesRead
            while remaining > 0 {
                let chunk = try await readChunk(connection, maxLength: min(remaining, 8192))
                guard !chunk.isEmpty else { throw PermissionServerError.connectionClosed }
                buffer.append(chunk)
                remaining -= chunk.count
            }
        }

        return buffer
    }

    /// Read a single chunk from the connection.
    private func readChunk(_ connection: NWConnection, maxLength: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maxLength) { data, _, _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
    }

    /// Parse the HTTP request into method, path, and body.
    func parseHTTPRequest(_ data: Data) throws -> (method: String, path: String, body: String) {
        let headerEnd = Data("\r\n\r\n".utf8)
        guard let headerRange = data.range(of: headerEnd) else {
            throw PermissionServerError.malformedRequest
        }

        let headerData = data[data.startIndex..<headerRange.lowerBound]
        let bodyData = data[headerRange.upperBound...]

        guard let headerString = String(data: headerData, encoding: .utf8) else {
            throw PermissionServerError.malformedRequest
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            throw PermissionServerError.malformedRequest
        }

        // "POST /hook/pre-tool-use/{secret}/{token} HTTP/1.1"
        let parts = requestLine.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else {
            throw PermissionServerError.malformedRequest
        }

        let method = parts[0]
        let path = parts[1]
        let body = String(data: bodyData, encoding: .utf8) ?? ""

        return (method, path, body)
    }

    /// Extract Content-Length from raw headers string.
    private func parseContentLength(from headers: String) -> Int {
        for line in headers.components(separatedBy: "\r\n") {
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:") {
                let value = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                return Int(value) ?? 0
            }
        }
        return 0
    }

    /// Send a complete HTTP response and close the connection.
    func sendHTTPResponse(_ connection: NWConnection, status: String, body: String) async {
        let bodyData = Data(body.utf8)
        let response = [
            "HTTP/1.1 \(status)",
            "Content-Type: application/json",
            "Content-Length: \(bodyData.count)",
            "Connection: close",
            "",
            ""
        ].joined(separator: "\r\n")

        var payload = Data(response.utf8)
        payload.append(bodyData)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            connection.send(content: payload, completion: .contentProcessed { _ in
                connection.cancel()
                continuation.resume()
            })
        }
    }
}

// MARK: - Data Extension

private extension Data {
    nonisolated func contains(_ other: Data) -> Bool {
        range(of: other) != nil
    }
}
