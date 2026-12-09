import CoreFoundation
import Foundation
import Network
import RxCodeCore
import os

extension IDEMCPServer {
    // MARK: - Reply

    func reply(id: Any, result: Any, on connection: NWConnection) async {
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "result": result
        ]
        await send(json: body, on: connection)
    }

    func replyError(id: Any, code: Int, message: String, on connection: NWConnection) async {
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "error": ["code": code, "message": message]
        ]
        await send(json: body, on: connection)
    }

    private func send(json: [String: Any], on connection: NWConnection) async {
        guard
            JSONSerialization.isValidJSONObject(json),
            var bytes = try? JSONSerialization.data(withJSONObject: json, options: [])
        else {
            Self.logger.error("[IDE] failed to encode response, dropping")
            return
        }
        bytes.append(0x0A)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            connection.send(content: bytes, completion: .contentProcessed { _ in
                continuation.resume()
            })
        }
    }
}

// MARK: - JSONValue <-> Any helpers

extension JSONValue {
    nonisolated static func fromAny(_ any: Any) -> JSONValue {
        if let s = any as? String { return .string(s) }
        // Foundation also bridges numeric 0/1 to Bool. Only CFBoolean is a JSON Boolean.
        if let n = any as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }
            return .number(n.doubleValue)
        }
        if let arr = any as? [Any] {
            return .array(arr.map { Self.fromAny($0) })
        }
        if let dict = any as? [String: Any] {
            var out: [String: JSONValue] = [:]
            for (k, v) in dict { out[k] = Self.fromAny(v) }
            return .object(out)
        }
        return .null
    }

    nonisolated func toAny() -> Any? {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .number(let n): return n
        case .string(let s): return s
        case .array(let arr): return arr.map { $0.toAny() ?? NSNull() }
        case .object(let dict):
            var out: [String: Any] = [:]
            for (k, v) in dict { out[k] = v.toAny() ?? NSNull() }
            return out
        }
    }
}
