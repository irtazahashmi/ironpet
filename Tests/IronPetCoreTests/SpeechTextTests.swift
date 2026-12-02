import XCTest
@testable import IronPetCore

final class SpeechTextTests: XCTestCase {
    func testReadsProseAndSkipsCodeAndTables() {
        let reply = """
        # Fixed it

        The **build** was failing because of `Package.swift`.

        ```swift
        let x = 1
        ```

        | File | Change |
        | --- | --- |
        | a.swift | edited |

        ---

        > Run the tests again.
        """
        let spoken = SpeechText.spokenBlocks(of: reply)
        XCTAssertEqual(spoken, ["Fixed it.", "The build was failing because of Package.swift.", "Run the tests again."])
    }

    func testListItemsGetAPause() {
        let spoken = SpeechText.spokenBlocks(of: "- add the test\n- run it!\n1. [x] done")
        XCTAssertEqual(spoken, ["add the test.", "run it!", "done."])
    }

    func testBareURLsAreDroppedButLinkTextIsKept() {
        let spoken = SpeechText.spokenBlocks(of: "See [the PR](https://github.com/a/b/pull/1) or https://example.com/x now.")
        XCTAssertEqual(spoken, ["See the PR or now."])
    }

    func testEmojiAreSkippedButNumbersAndSymbolsStay() {
        let spoken = SpeechText.spokenBlocks(of: "Hey! I'm great 👻 and ready ❤️ for #2 at 3*4.\n\n- Shipped it 🎉\n\n👍🏽")
        XCTAssertEqual(spoken, ["Hey! I'm great and ready for #2 at 3*4.", "Shipped it."])
    }

    func testFirstChunkIsOneSentence() {
        let chunks = SpeechText.chunks(of: "First one. Second one. Third one.")
        XCTAssertEqual(chunks, ["First one.", "Second one. Third one."])
    }

    func testLaterChunksAreGroupedUpToTheChunkLength() {
        let sentence = "Then" + String(repeating: " word", count: 29) + "."
        let chunks = SpeechText.chunks(of: Array(repeating: sentence, count: 4).joined(separator: " "), limit: 10_000)
        XCTAssertEqual(chunks.count, 4)
        XCTAssertTrue(chunks.dropFirst().allSatisfy { $0.count <= SpeechText.chunkCharacters })
    }

    func testStopsAtTheSentenceThatReachesTheLimit() {
        let reply = (1...50).map { "This is sentence number \($0)." }.joined(separator: " ")
        let spoken = SpeechText.chunks(of: reply, limit: 100).joined(separator: " ")
        XCTAssertTrue(spoken.hasSuffix("sentence number 4."), spoken)
        XCTAssertFalse(spoken.contains("number 5."))
    }

    func testARunOnSentenceIsCutAtAWord() {
        let reply = String(repeating: "longword ", count: 200)
        let chunks = SpeechText.chunks(of: reply, limit: 50)
        XCTAssertEqual(chunks.count, 1)
        XCTAssertLessThanOrEqual(chunks[0].count, 51)
        XCTAssertTrue(chunks[0].hasSuffix("longword…"))
    }

    func testCodeOnlyReplyHasNothingToSay() {
        XCTAssertEqual(SpeechText.chunks(of: "```\nls -la\n```"), [])
        XCTAssertEqual(SpeechText.chunks(of: "   "), [])
    }

    // MARK: The reply as it streams in

    private func stream(_ parts: [String]) -> [String] {
        var stream = ReplySpeech.Stream()
        var out: [String] = []
        for part in parts { out += stream.add(part) }
        return out + stream.finish()
    }

    func testAStreamedReplyIsReturnedOneSentenceAtATimeWithNoSymbols() {
        let spokenSentences = stream(["See [the docs](https://example.com/docs) for **details**.\n", "\n- first `item`\n", "- second item\n"])
        XCTAssertEqual(spokenSentences, ["See the docs for details.", "first item.", "second item."])
        for sentence in spokenSentences {
            for symbol in ["*", "[", "]", "(", ")", "`", "http"] { XCTAssertFalse(sentence.contains(symbol), "\(sentence) holds \(symbol)") }
        }
    }

    func testASentenceIsReturnedWhenItsPunctuationArrivesAndOnlyOnce() {
        var stream = ReplySpeech.Stream()
        XCTAssertEqual(stream.add("The first sen"), [])
        XCTAssertEqual(stream.add("tence. The second"), ["The first sentence."])
        XCTAssertEqual(stream.add(" one. Third"), ["The second one."])
        XCTAssertEqual(stream.finish(), ["Third"], "the last sentence needs no punctuation once the message is closed")
        XCTAssertEqual(stream.finish(), [])
    }

    func testTheSameTextGivesTheSameSentencesWhateverTheChunking() {
        let text = "One thing happened. Then **another** did.\n\nA [link](https://x.y/z) here.\n- item a\n- item b"
        let whole = stream([text])
        let bytes = stream(text.map(String.init))
        XCTAssertEqual(bytes, whole)
        XCTAssertEqual(whole.count, 5)
    }

    func testFencedCodeInAStreamIsSkipped() {
        XCTAssertEqual(stream(["Run it.\n``", "`sh\nls -la\n```\nDone."]), ["Run it.", "Done."])
    }
}

