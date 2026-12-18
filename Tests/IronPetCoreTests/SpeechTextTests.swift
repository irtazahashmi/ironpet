import XCTest
@testable import IronPetCore
import IronPetKit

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
        XCTAssertEqual(spoken, ["Fixed it.", "The build was failing because of.", "Run the tests again."])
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

    // MARK: Paths, links and code are not read

    func testAPathInBackticksIsLeftOutWithNoSpaceBeforeTheFullStop() {
        let reply = "The error comes from `~/Projects/x/Foo.swift:85`."
        XCTAssertEqual(SpeechText.chunks(of: reply), ["The error comes from."])
        XCTAssertEqual(stream([reply]), ["The error comes from."])
        XCTAssertEqual(stream(reply.map(String.init)), ["The error comes from."])
    }

    func testBareLinksAndPathsAreLeftOutButSlashedWordsStay() {
        let removed = [
            "PR 6184 is at github.ol.example.net/org/repo/pull/6184.": "PR 6184 is at.",
            "See www.example.com/x.": "See.",
            "Run /usr/local/bin.": "Run.",
            "Run ./scripts/install.sh now.": "Run now.",
            "Open Sources/IronPet/Voice/SpeechPlayer.swift now.": "Open now.",
            "It fails at Foo.swift:85:3.": "It fails at.",
            "It fails (Foo.swift:85).": "It fails.",
        ]
        for (reply, expected) in removed {
            XCTAssertEqual(SpeechText.chunks(of: reply), [expected], reply)
            XCTAssertEqual(stream(reply.map(String.init)), [expected], reply)
        }
        for reply in ["Use and/or here.", "It speaks TCP/IP today.", "Open 24/7 daily."] {
            XCTAssertEqual(SpeechText.chunks(of: reply), [reply])
        }
    }

    func testCodeInBackticksIsReadOnlyWhenItIsShortProse() {
        XCTAssertEqual(SpeechText.chunks(of: "Turn on `Desktop control` in Settings."), ["Turn on Desktop control in Settings."])
        for code in ["Package.swift", "snake_case_name", "git push --force", "a1b2c3d", "https://x.y/z", "", "one two three four five"] {
            XCTAssertEqual(SpeechText.chunks(of: "Look at `\(code)` now."), ["Look at now."], code)
        }
    }

    func testMarkdownLinksKeepOnlyTheirText() {
        XCTAssertEqual(SpeechText.chunks(of: "Read [the PR](github.com/a/b/pull/1) now."), ["Read the PR now."])
        XCTAssertEqual(SpeechText.chunks(of: "Read [docs](https://x.y/z) now."), ["Read docs now."])
    }

    func testNothingWithoutALetterOrDigitIsSpoken() {
        let reply = "See:\n\n- `~/a/b.swift`\n- Done"
        XCTAssertEqual(SpeechText.spokenBlocks(of: reply), ["See:", "Done."])
        XCTAssertEqual(SpeechText.chunks(of: reply), ["See:", "Done."])
        XCTAssertEqual(stream([reply]), ["See:", "Done."])
        XCTAssertEqual(SpeechText.completeSentences("`~/a/b.swift`.\n", final: true).sentences, [])
        XCTAssertEqual(SpeechText.chunks(of: "`~/a/b.swift`"), [])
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

    // MARK: Markdown never reaches the speaker

    func testBoldClosedInTheNextSentenceHasNoAsterisks() {
        XCTAssertEqual(stream(["This is **very important.** Next sentence."]), ["This is very important.", "Next sentence."])
        XCTAssertEqual(SpeechText.chunks(of: "This is **very important.** Next sentence."), ["This is very important.", "Next sentence."])
    }

    func testMarkersSplitAcrossChunksHaveNoAsterisks() {
        let text = "This is **very important.** Next sentence."
        for cut in 1..<text.count {
            let index = text.index(text.startIndex, offsetBy: cut)
            let spoken = stream([String(text[..<index]), String(text[index...])])
            XCTAssertEqual(spoken, ["This is very important.", "Next sentence."], "cut at \(cut)")
        }
        XCTAssertEqual(stream(text.map(String.init)), ["This is very important.", "Next sentence."])
    }

    func testCodeAndLinksAreSpokenAsPlainTextOnBothPaths() {
        let text = "Use `fabrik ls` and see [the docs](https://x.y)"
        XCTAssertEqual(stream([text]), ["Use fabrik ls and see the docs"])
        XCTAssertEqual(stream(text.map(String.init)), ["Use fabrik ls and see the docs"])
        XCTAssertEqual(SpeechText.chunks(of: text), ["Use fabrik ls and see the docs"])
    }

    func testOtherInlineMarkupIsRemoved() {
        let text = "__Bold__ and *italic* and _italic_ and ~~gone~~ and ![logo](a.png) <b>tag</b>."
        XCTAssertEqual(SpeechText.chunks(of: text), ["Bold and italic and italic and gone and tag."])
        XCTAssertEqual(SpeechText.spokenBlocks(of: "## Title\n\n> quoted *text*\n\n* one\n1. two"), ["Title.", "quoted text", "one.", "two."])
    }

    func testPlainCharactersThatAreNotMarkupStay() {
        let plain = ["5 * 3 = 15", "C#", "Rename snake_case_names", "A lone * in prose", "Both 3*4*5 and a_b_c", "Is a < b > c?", "If a<b and c>d then stop"]
        for text in plain {
            XCTAssertEqual(stream([text]), [text], "streamed")
            XCTAssertEqual(SpeechText.chunks(of: text), [text], "whole")
        }
    }

    func testAnUnclosedMarkerIsDroppedWhenTheReplyEnds() {
        XCTAssertEqual(stream(["This is **never closed"]), ["This is never closed"])
        XCTAssertEqual(stream(["Also *this and `that"]), ["Also this and that"])
        XCTAssertEqual(SpeechText.chunks(of: "This is **never closed."), ["This is never closed."])
    }
}
