import NaturalLanguage

nonisolated enum SearchTextEmbedding {
    // Prompts and saved memories can contain entire documents. Bound the
    // model's input by Unicode scalars, including when one grapheme is huge.
    private static let maxScalars = 2_048

    static func vector(for text: String, sentence: NLEmbedding?, word: NLEmbedding?) -> [Float]? {
        let input = String(text.unicodeScalars.prefix(maxScalars))
        if let sentence, let vector = RxCodeEmbeddingVector(sentence, input) {
            return normalize(vector.map(\.floatValue))
        }
        guard let word else { return nil }

        let lowercased = input.lowercased()
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = lowercased
        var sum = [Float](repeating: 0, count: word.dimension)
        var count = 0
        tokenizer.enumerateTokens(in: lowercased.startIndex..<lowercased.endIndex) { range, _ in
            guard let vector = RxCodeEmbeddingVector(word, String(lowercased[range])) else { return true }
            for (index, value) in vector.enumerated() where index < sum.count {
                sum[index] += value.floatValue
            }
            count += 1
            return true
        }
        guard count > 0 else { return nil }
        let scale = 1 / Float(count)
        return normalize(sum.map { $0 * scale })
    }

    private static func normalize(_ vector: [Float]) -> [Float] {
        let length = vector.reduce(Float.zero) { $0 + $1 * $1 }.squareRoot()
        guard length > 0 else { return vector }
        let scale = 1 / length
        return vector.map { $0 * scale }
    }
}
