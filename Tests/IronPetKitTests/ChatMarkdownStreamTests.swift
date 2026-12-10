import XCTest
@testable import IronPetKit

final class ChatMarkdownStreamTests: XCTestCase {
    private let sample = """
    # Title

    A paragraph
    over two lines.

    ```swift
    let a = 1

    let b = 2
    ```

    - one
      still one
    - two

    | a | b |
    |---|---|
    | 1 | 2 |

    > quoted
    > more

    ---

    1. first
    2. second
    """

    /// Every prefix of the text, fed in growing steps, gives the blocks `parse` gives for it.
    func testSplitBlocksEqualTheWholeParseAtEveryLength() {
        let stream = ChatMarkdownStream()
        for end in sample.indices {
            let text = String(sample[...end])
            let result = stream.update(text)
            XCTAssertEqual(result.finished + result.tail, ChatMarkdown.parse(text), "prefix of \(text.count) characters")
        }
    }

    func testBlankLineInsideAnOpenFenceDoesNotEndTheFinishedPart() {
        let stream = ChatMarkdownStream()
        let result = stream.update("Intro\n\n```\ncode\n\nmore code")
        XCTAssertEqual(result.finished, [.paragraph("Intro")])
        XCTAssertEqual(result.tail, [.code(language: nil, text: "code\n\nmore code", closed: false)])
    }

    func testTextThatIsNotAnExtensionStartsOver() {
        let stream = ChatMarkdownStream()
        _ = stream.update("One\n\nTwo")
        let before = stream.generation
        let result = stream.update("Other\n\nText")
        XCTAssertEqual(result.finished + result.tail, ChatMarkdown.parse("Other\n\nText"))
        XCTAssertEqual(stream.generation, before + 1)
    }

    func testWindowsLineEndingsParseLikeUnixOnes() {
        let stream = ChatMarkdownStream()
        let result = stream.update("One\r\n\r\nTwo")
        XCTAssertEqual(result.finished + result.tail, ChatMarkdown.parse("One\r\n\r\nTwo"))
    }

    /// One more update parses the text after the last blank line, not the reply: the characters parsed per update stay
    /// flat as a 6,000 word reply grows. Whole-text parsing would parse about 200,000 characters on the last update.
    func testCharactersParsedPerUpdateDoNotGrowWithTheReply() {
        let stream = ChatMarkdownStream()
        var text = ""
        var perUpdate: [Int] = []
        for i in 0..<6000 {
            text += "word\(i) "
            if i % 40 == 39 { text += "\n\n" }
            let before = stream.parsedCharacters
            _ = stream.update(text)
            perUpdate.append(stream.parsedCharacters - before)
        }
        // A paragraph holds 40 words of at most 10 characters, plus the blank line.
        XCTAssertLessThan(perUpdate.max() ?? 0, 500)
        XCTAssertLessThan(stream.parsedCharacters, 6000 * 500)
    }

    /// Constructs that sit next to blank lines (lists, fences, tables, quotes, whitespace-only lines, CRLF) split like the
    /// whole parse at every prefix.
    func testRandomMarkdownSplitsLikeTheWholeParse() {
        let lines = ["", "   ", "text", "# head", "- item", "  more", "1. one", "> quote", "```", "```swift", "| a | b |", "|---|---|",
                     "| 1 | 2 |", "---", "\u{e9}\u{301} x", "\t- tab"]
        var seed: UInt64 = 42
        func next(_ n: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(n))
        }
        for _ in 0..<150 {
            let text = (0..<(5 + next(20))).map { _ in lines[next(lines.count)] }.joined(separator: next(4) == 0 ? "\r\n" : "\n")
            let stream = ChatMarkdownStream()
            var end = text.startIndex
            while end < text.endIndex {
                end = text.index(after: end)
                let prefix = String(text[..<end])
                let result = stream.update(prefix)
                XCTAssertEqual(result.finished + result.tail, ChatMarkdown.parse(prefix), "prefix \(prefix.debugDescription)")
            }
        }
    }
}
