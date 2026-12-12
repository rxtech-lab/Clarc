/// Holds out-of-order messages until a contiguous prefix can be delivered and marked read.
struct CloudConversationReconciler: Sendable {
    private var pending: [Int: CloudMessage] = [:]
    private var earlyReads: [Int: CloudAgentReadReceipt] = [:]
    private(set) var lastReceivedSeq: Int
    private(set) var isLoadingHistory = false

    init(lastReceivedSeq: Int) {
        self.lastReceivedSeq = max(lastReceivedSeq, 0)
    }

    var hasGap: Bool {
        !pending.isEmpty && pending[lastReceivedSeq + 1] == nil
    }

    /// Keep receiving frames while history loads. Both sources are merged by sequence.
    mutating func beginHistory() {
        isLoadingHistory = true
    }

    mutating func receive(_ message: CloudMessage) -> [CloudMessage] {
        insert(message)
        return isLoadingHistory ? [] : drain()
    }

    mutating func finishHistory(_ history: [CloudMessage]) -> [CloudMessage] {
        for message in history {
            insert(message)
        }
        isLoadingHistory = false
        return drain()
    }

    /// Activity and message broadcasts can arrive in either order. Never
    /// advance the stream cursor or create a message from a receipt.
    mutating func receiveRead(_ receipt: CloudAgentReadReceipt) -> CloudConversationEvent? {
        guard let date = receipt.date else { return nil }
        if let seq = receipt.seq, seq > lastReceivedSeq {
            if date < (earlyReads[seq]?.date ?? .distantFuture) { earlyReads[seq] = receipt }
            return nil
        }
        return .agentRead(receipt)
    }

    private mutating func insert(_ message: CloudMessage) {
        guard message.seq > lastReceivedSeq, pending[message.seq] == nil else { return }
        pending[message.seq] = message
    }

    private mutating func drain() -> [CloudMessage] {
        var messages: [CloudMessage] = []
        while let next = pending.removeValue(forKey: lastReceivedSeq + 1) {
            let receipt = earlyReads.removeValue(forKey: next.seq)
            messages.append(receipt.flatMap { next.applying($0) } ?? next)
            lastReceivedSeq = next.seq
        }
        return messages
    }
}
