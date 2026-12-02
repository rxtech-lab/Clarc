import Foundation
import os
import Security

nonisolated enum KeychainHelper {

    private static let logger = Logger(subsystem: "com.claudework", category: "Keychain")

    /// Above this, the SecItem call almost certainly blocked on a macOS
    /// "wants to use confidential information" permission dialog — a synchronous
    /// keychain read returns in microseconds otherwise. Use this to pin down
    /// which caller triggers the prompt.
    private static let promptSuspicionThreshold: Duration = .milliseconds(250)

    private nonisolated static func describe(_ status: OSStatus) -> String {
        let message = (SecCopyErrorMessageString(status, nil) as String?) ?? "unknown"
        return "\(status) (\(message))"
    }

    /// Emitted immediately *before* a `SecItem` call. A keychain permission
    /// dialog blocks the call synchronously, so when one appears this is the
    /// last `[Keychain]` line logged before the freeze — it identifies the
    /// caller and item that triggered the prompt. Pair it with the `logTiming`
    /// line that follows to see whether the call returned fast (no prompt) or
    /// blocked (prompt shown).
    private nonisolated static func logRequest(
        op: String,
        service: String,
        account: String?,
        caller: String,
        file: String,
        line: Int
    ) {
        let acct = account ?? "<any>"
        logger.debug(
            "[Keychain] → \(op, privacy: .public) requesting service=\(service, privacy: .public) account=\(acct, privacy: .public) caller=\(file, privacy: .public):\(line, privacy: .public) \(caller, privacy: .public)"
        )
    }

    private nonisolated static func logTiming(
        op: String,
        service: String,
        account: String?,
        status: OSStatus,
        elapsed: Duration,
        caller: String,
        file: String,
        line: Int
    ) {
        let acct = account ?? "<any>"
        let location = "\(file):\(line) \(caller)"
        let ms = Double(elapsed.components.attoseconds) / 1e15
            + Double(elapsed.components.seconds) * 1e3
        if elapsed > promptSuspicionThreshold {
            logger.warning(
                "[Keychain] ⚠️ PROMPT-LIKELY \(op, privacy: .public) service=\(service, privacy: .public) account=\(acct, privacy: .public) status=\(describe(status), privacy: .public) elapsed=\(ms, privacy: .public)ms — a permission dialog almost certainly blocked this call (the running binary's code signature no longer matches the item's keychain ACL). caller=\(location, privacy: .public)"
            )
        } else {
            logger.debug(
                "[Keychain] ✓ \(op, privacy: .public) service=\(service, privacy: .public) account=\(acct, privacy: .public) status=\(describe(status), privacy: .public) elapsed=\(ms, privacy: .public)ms caller=\(location, privacy: .public)"
            )
        }
    }

    // MARK: - Read (SecItem API — same process that wrote the item)

    nonisolated static func read(
        service: String,
        account: String? = nil,
        caller: String = #function,
        file: String = #fileID,
        line: Int = #line
    ) -> Data? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if let account {
            query[kSecAttrAccount as String] = account
        }

        logRequest(op: "read", service: service, account: account, caller: caller, file: file, line: line)

        let clock = ContinuousClock()
        let start = clock.now
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        let elapsed = clock.now - start

        logTiming(
            op: "read", service: service, account: account, status: status,
            elapsed: elapsed, caller: caller, file: file, line: line
        )

        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    nonisolated static func readString(
        service: String,
        account: String? = nil,
        caller: String = #function,
        file: String = #fileID,
        line: Int = #line
    ) -> String? {
        guard let data = read(service: service, account: account, caller: caller, file: file, line: line) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Read foreign items (via /usr/bin/security)

    #if os(macOS)

    /// Reads a generic-password item that was written by *another* tool through
    /// the `security` command-line tool — e.g. Claude Code's
    /// `Claude Code-credentials` or go-keyring's `gemini` items.
    ///
    /// Reading such an item with `SecItemCopyMatching` shows the macOS "wants to
    /// use confidential information" prompt, and "Always Allow" doesn't stick:
    /// the owning CLI rewrites the item on every token refresh (resetting its
    /// ACL), and every re-signed RxCode build stops matching the saved
    /// signature anyway. Both CLIs create these items with `/usr/bin/security`,
    /// so that binary is already on the item's ACL. When we shell out to it, the
    /// read runs without a prompt, the same way the owning CLI reads it.
    ///
    /// Blocks while the subprocess runs. Call it off the main thread.
    nonisolated static func readForeign(
        service: String,
        account: String? = nil,
        timeout: TimeInterval = 10,
        caller: String = #function,
        file: String = #fileID,
        line: Int = #line
    ) -> Data? {
        logRequest(op: "readForeign", service: service, account: account, caller: caller, file: file, line: line)

        var arguments = ["find-generic-password", "-s", service]
        if let account { arguments += ["-a", account] }
        arguments.append("-w")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = arguments
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        let clock = ContinuousClock()
        let start = clock.now
        do {
            try process.run()
        } catch {
            logger.error("[Keychain] readForeign failed to launch security: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        // Kill a stalled child so the blocking read below always returns.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { [process] in
            if process.isRunning {
                logger.warning("[Keychain] readForeign timed out service=\(service, privacy: .public)")
                process.terminate()
            }
        }
        // Drain stdout before waiting so a large payload can't fill the pipe
        // buffer and deadlock the child.
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let status = process.terminationStatus
        logger.debug(
            "[Keychain] ✓ readForeign service=\(service, privacy: .public) exit=\(status, privacy: .public) elapsed=\(String(describing: clock.now - start), privacy: .public)"
        )
        guard status == 0 else { return nil }

        var text = String(decoding: output, as: UTF8.self)
        if text.hasSuffix("\n") { text.removeLast() }
        guard !text.isEmpty else { return nil }
        // `security -w` prints non-printable secrets as a bare hex string.
        if let decoded = decodeHex(text) { return decoded }
        return Data(text.utf8)
    }

    nonisolated static func readForeignString(
        service: String,
        account: String? = nil,
        caller: String = #function,
        file: String = #fileID,
        line: Int = #line
    ) -> String? {
        guard let data = readForeign(service: service, account: account, caller: caller, file: file, line: line) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    /// Decodes `text` only when it's an even-length all-hex string (with at
    /// least one a–f letter) whose bytes form valid UTF-8. JSON and
    /// `go-keyring-base64:` payloads never match, so this only catches what
    /// `security -w` hex-encodes.
    private nonisolated static func decodeHex(_ text: String) -> Data? {
        guard text.count.isMultiple(of: 2),
              text.allSatisfy(\.isHexDigit),
              text.contains(where: { !$0.isNumber })
        else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(text.count / 2)
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        let data = Data(bytes)
        // Only accept the decode if it yields text (JSON etc.); otherwise the
        // original string was the secret itself.
        guard String(data: data, encoding: .utf8) != nil else { return nil }
        return data
    }

    #endif

    // MARK: - Write / Delete (SecItem API — own app items)

    nonisolated static func save(
        _ data: Data,
        service: String,
        account: String,
        caller: String = #function,
        file: String = #fileID,
        line: Int = #line
    ) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]

        logRequest(op: "save", service: service, account: account, caller: caller, file: file, line: line)

        let updateAttributes: [String: Any] = [kSecValueData as String: data]
        let clock = ContinuousClock()
        let start = clock.now
        var status = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
        var op = "save(update)"

        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            status = SecItemAdd(addQuery as CFDictionary, nil)
            op = "save(add)"
        }
        let elapsed = clock.now - start

        logTiming(
            op: op, service: service, account: account, status: status,
            elapsed: elapsed, caller: caller, file: file, line: line
        )

        guard status == errSecSuccess else {
            throw KeychainError.operationFailed(status)
        }
    }

    nonisolated static func delete(
        service: String,
        account: String,
        caller: String = #function,
        file: String = #fileID,
        line: Int = #line
    ) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]

        logRequest(op: "delete", service: service, account: account, caller: caller, file: file, line: line)

        let clock = ContinuousClock()
        let start = clock.now
        let status = SecItemDelete(query as CFDictionary)
        let elapsed = clock.now - start

        logTiming(
            op: "delete", service: service, account: account, status: status,
            elapsed: elapsed, caller: caller, file: file, line: line
        )

        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.operationFailed(status)
        }
    }

    enum KeychainError: Error {
        case operationFailed(OSStatus)
    }
}
