import Foundation

/// The token ids and attention mask for one sentence, padded to the model's length.
package struct VoiceGateTokens: Equatable, Sendable {
    package var ids: [Int32]
    package var mask: [Int32]

    package init(ids: [Int32], mask: [Int32]) {
        self.ids = ids
        self.mask = mask
    }
}

/// The SentencePiece Unigram tokenizer of the voice gate, read from `Resources/voice-gate/tokenizer.json` and `config.json`. It
/// matches the Python `tokenizers` library on the parity fixture: NFKC, split on whitespace, a `▁` before every word, the
/// best-scoring split of each word into vocabulary pieces, runs of unknown characters fused into one `<unk>`, a cut that keeps
/// `<s>` and `</s>`, and padding.
package struct VoiceGateTokenizer: Sendable {
    package enum Failure: Error { case unreadable(String) }

    package let maxLength: Int
    /// The labels in the order of the model's output.
    package let labels: [String]
    private let pieces: [String: (id: Int32, score: Double)]
    private let longestPiece: Int
    private let unknownID: Int32
    private let unknownScore: Double

    private static let begin: Int32 = 0
    private static let pad: Int32 = 1
    private static let end: Int32 = 2
    private static let marker: Character = "\u{2581}"

    package init(tokenizerJSON: Data, configJSON: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: tokenizerJSON) as? [String: Any],
              let model = root["model"] as? [String: Any],
              let vocab = model["vocab"] as? [[Any]],
              let config = try JSONSerialization.jsonObject(with: configJSON) as? [String: Any],
              let maxLength = config["maxlen"] as? Int,
              let labels = config["labels"] as? [String]
        else { throw Failure.unreadable("tokenizer.json or config.json has an unexpected shape") }
        guard maxLength >= 3 else { throw Failure.unreadable("maxlen \(maxLength) leaves no room for the special tokens") }
        let unk = (model["unk_id"] as? Int) ?? 3
        var table: [String: (id: Int32, score: Double)] = [:]
        var longest = 1
        var lowest = 0.0
        for (index, entry) in vocab.enumerated() {
            guard entry.count == 2, let piece = entry[0] as? String, let score = (entry[1] as? NSNumber)?.doubleValue else {
                throw Failure.unreadable("vocabulary entry \(index) is not [piece, score]")
            }
            // The special tokens are never produced from text.
            if index <= 3 { continue }
            table[piece] = (Int32(index), score)
            longest = max(longest, piece.unicodeScalars.count)
            lowest = min(lowest, score)
        }
        self.pieces = table
        self.longestPiece = longest
        self.unknownID = Int32(unk)
        // An unknown character costs more than any piece, as in SentencePiece.
        self.unknownScore = lowest - 10
        self.maxLength = maxLength
        self.labels = labels
    }

    package func encode(_ text: String) -> VoiceGateTokens {
        var ids: [Int32] = []
        for word in text.precomposedStringWithCompatibilityMapping.split(whereSeparator: { $0.isWhitespace }) {
            for id in split(String(Self.marker) + word) {
                if id == unknownID, ids.last == unknownID { continue }
                ids.append(id)
            }
        }
        ids = [Self.begin] + ids.prefix(maxLength - 2) + [Self.end]
        let count = ids.count
        let mask = [Int32](repeating: 1, count: count) + [Int32](repeating: 0, count: maxLength - count)
        return VoiceGateTokens(ids: ids + [Int32](repeating: Self.pad, count: maxLength - count), mask: mask)
    }

    /// The best-scoring pieces for one word, by Viterbi over its characters.
    private func split(_ word: String) -> [Int32] {
        let characters = word.unicodeScalars.map { String($0) }
        let n = characters.count
        var best = [Double](repeating: -.infinity, count: n + 1)
        var back = [(start: Int, id: Int32)](repeating: (0, 0), count: n + 1)
        best[0] = 0
        for start in 0..<n where best[start] > -.infinity {
            var single = false
            var piece = ""
            for length in 1...min(longestPiece, n - start) {
                piece += characters[start + length - 1]
                guard let found = pieces[piece] else { continue }
                if length == 1 { single = true }
                let score = best[start] + found.score
                if score > best[start + length] { best[start + length] = score; back[start + length] = (start, found.id) }
            }
            if !single {
                let score = best[start] + unknownScore
                if score > best[start + 1] { best[start + 1] = score; back[start + 1] = (start, unknownID) }
            }
        }
        var result: [Int32] = []
        var at = n
        while at > 0 {
            result.append(back[at].id)
            at = back[at].start
        }
        return result.reversed()
    }
}
