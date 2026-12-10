import Foundation

/// Parses a reply that grows at its end. The text up to the last blank line outside a code block is finished: no later
/// text changes how it parses, so its blocks are kept and only the text after it is parsed again.
public final class ChatMarkdownStream {
    /// Counts up each time the finished part was dropped because the new text is not an extension of it. A view that
    /// caches what it built from the finished blocks drops that cache when this changes.
    public private(set) var generation = 0
    /// The characters handed to the parser so far, for tests that bound the cost of an update.
    public private(set) var parsedCharacters = 0

    private var finishedText = ""
    private var finishedBytes = 0
    private var finished: [ChatMarkdown.Block] = []

    public init() {}

    /// The blocks of `text`, split into the finished ones and the ones still growing. Joined, they equal
    /// `ChatMarkdown.parse(text)`.
    public func update(_ text: String) -> (finished: [ChatMarkdown.Block], tail: [ChatMarkdown.Block]) {
        let normalized = Self.containsCarriageReturn(text) ? text.replacingOccurrences(of: "\r\n", with: "\n") : text
        if finishedBytes > 0, !Self.hasPrefix(normalized, finishedText) {
            finishedText = ""
            finishedBytes = 0
            finished = []
            generation += 1
        }
        let start = normalized.utf8.index(normalized.utf8.startIndex, offsetBy: finishedBytes)
        let rest = String(normalized[start...])
        parsedCharacters += rest.utf8.count
        let parsed = ChatMarkdown.parseDetailed(rest)
        guard let last = parsed.boundaries.last else { return (finished, parsed.blocks) }
        finished += parsed.blocks[..<last.blockCount]
        finishedBytes += last.utf8End
        finishedText = String(normalized[..<normalized.utf8.index(start, offsetBy: last.utf8End)])
        return (finished, Array(parsed.blocks[last.blockCount...]))
    }

    /// Byte scans with `memchr` and `memcmp`, so the checks that run on the whole reply on every update stay cheap.
    private static func containsCarriageReturn(_ text: String) -> Bool {
        text.utf8.withContiguousStorageIfAvailable { buffer in
            guard let base = buffer.baseAddress else { return false }
            return memchr(base, 13, buffer.count) != nil
        } ?? text.utf8.contains(13)
    }

    private static func hasPrefix(_ text: String, _ prefix: String) -> Bool {
        let fast = text.utf8.withContiguousStorageIfAvailable { whole in
            prefix.utf8.withContiguousStorageIfAvailable { head in
                whole.count >= head.count && (head.count == 0 || memcmp(whole.baseAddress!, head.baseAddress!, head.count) == 0)
            }
        }
        return fast.flatMap { $0 } ?? text.utf8.starts(with: prefix.utf8)
    }
}
