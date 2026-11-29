import Foundation

extension FileHandle {
    /// Stream newline-delimited lines using a Dispatch-backed `readabilityHandler`.
    ///
    /// Use this instead of `FileHandle.AsyncBytes.lines` for pipes to long-lived
    /// child processes. `AsyncBytes` funnels every iterator through one shared
    /// serial IO queue that performs a blocking `read()`: while one reader waits
    /// on an idle pipe, every other `bytes` reader in the app starves, so a new
    /// agent's replies sit in its pipe and never wake the `for await`. A
    /// readability handler gets its own per-handle dispatch source instead.
    nonisolated func lineStream() -> AsyncStream<String> {
        AsyncStream { continuation in
            // `buffer` is touched only from the readabilityHandler, which Dispatch
            // serializes onto a single internal queue per FileHandle — no lock needed.
            nonisolated(unsafe) var buffer = Data()
            readabilityHandler = { fh in
                let chunk = fh.availableData
                if chunk.isEmpty {
                    // EOF — flush any trailing non-terminated line, then finish.
                    if !buffer.isEmpty, let trailing = String(data: buffer, encoding: .utf8) {
                        continuation.yield(trailing)
                        buffer.removeAll(keepingCapacity: false)
                    }
                    fh.readabilityHandler = nil
                    continuation.finish()
                    return
                }
                buffer.append(chunk)
                while let newlineIdx = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer[buffer.startIndex..<newlineIdx]
                    buffer.removeSubrange(buffer.startIndex...newlineIdx)
                    if let line = String(data: lineData, encoding: .utf8) {
                        continuation.yield(line)
                    }
                }
            }
            continuation.onTermination = { _ in
                self.readabilityHandler = nil
            }
        }
    }

    /// Collect everything written to this handle until EOF without blocking a
    /// thread.
    ///
    /// `Task.detached { readDataToEndOfFile() }` parks a Swift concurrency
    /// thread for the child's whole lifetime. The cooperative pool has only
    /// one thread per CPU core, so a few slow or hung children (a login shell,
    /// `claude -p`, a user script) starve every other async task in the app.
    /// A readability handler waits on a Dispatch source instead.
    nonisolated func readToEndAsync() async -> Data {
        await withCheckedContinuation { (continuation: CheckedContinuation<Data, Never>) in
            // Touched only from the readabilityHandler, which Dispatch serializes.
            nonisolated(unsafe) var buffer = Data()
            nonisolated(unsafe) var finished = false
            readabilityHandler = { fh in
                guard !finished else { return }
                let chunk = fh.availableData
                if chunk.isEmpty {
                    finished = true
                    fh.readabilityHandler = nil
                    continuation.resume(returning: buffer)
                } else {
                    buffer.append(chunk)
                }
            }
        }
    }
}
