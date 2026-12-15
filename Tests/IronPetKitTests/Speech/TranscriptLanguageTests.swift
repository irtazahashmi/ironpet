import XCTest
@testable import IronPetKit

final class TranscriptLanguageTests: XCTestCase {
    private func segment(_ text: String, _ language: DictationLanguage? = nil) -> TimedSegment {
        TimedSegment(start: 0, end: 1, text: text, reportedLanguage: language)
    }

    private func texts(_ segments: [TimedSegment]) -> [String] { segments.map(\.text) }

    func testCodesAndNamesMapToLanguages() {
        XCTAssertEqual(DictationLanguage(code: "de"), .german)
        XCTAssertEqual(DictationLanguage(code: "German"), .german)
        XCTAssertEqual(DictationLanguage(code: "en-US"), .english)
        XCTAssertEqual(DictationLanguage(code: "nb"), .norwegian)
        XCTAssertNil(DictationLanguage(code: "ja"))
        XCTAssertNil(DictationLanguage(code: ""))
    }

    func testShortTextIsAutomatic() {
        XCTAssertEqual(TranscriptLanguage.detect("um ok"), .automatic)
        XCTAssertEqual(TranscriptCleanup.cleanAutomatically("um ok", enabled: true), "um ok")
        XCTAssertEqual(TranscriptCleanup.cleanAutomatically("hmm ok", enabled: true), "ok")
    }

    func testReportedLanguageBeatsTheText() {
        // The text reads as English, but the engine said German, so "um" stays.
        XCTAssertEqual(TranscriptCleanup.cleanAutomatically("um we meet at ten", reported: .german, enabled: true), "um we meet at ten")
        XCTAssertEqual(TranscriptCleanup.cleanAutomatically("um we meet at ten", reported: .english, enabled: true), "we meet at ten")
    }

    func testSegmentsUseTheirReportedLanguage() {
        let cleaned = TranscriptCleanup.cleanAutomatically([segment("um ok", .english), segment("um ok", .german)], enabled: true)
        XCTAssertEqual(texts(cleaned), ["ok", "um ok"])
    }

    func testToggleOffRemovesNothing() {
        let input = [segment("um uh er hmm", .english)]
        XCTAssertEqual(TranscriptCleanup.cleanAutomatically(input, enabled: false), input)
        XCTAssertEqual(TranscriptCleanup.cleanAutomatically("um uh", reported: .english, enabled: false), "um uh")
    }

#if canImport(NaturalLanguage)
    func testEnglishChunkLosesUmErAndUh() {
        let text = "So um I think we should er ship it on Friday and uh tell the team"
        XCTAssertEqual(TranscriptLanguage.detect(text), .english)
        XCTAssertEqual(TranscriptCleanup.cleanAutomatically(text, enabled: true), "So I think we should ship it on Friday and tell the team")
    }

    func testGermanChunkKeepsUm() {
        let text = "Wir treffen uns, äh, um zehn Uhr, ähm, im Büro"
        XCTAssertEqual(TranscriptLanguage.detect(text), .german)
        XCTAssertEqual(TranscriptCleanup.cleanAutomatically(text, enabled: true), "Wir treffen uns, um zehn Uhr, im Büro")
    }

    func testShortRealSentencesAreDetected() {
        let english = ["Um, we ship on Friday.", "Er, can you hear me?", "Um, I think we should go."]
        let expectedEnglish = ["we ship on Friday.", "can you hear me?", "I think we should go."]
        for (text, expected) in zip(english, expectedEnglish) {
            XCTAssertEqual(TranscriptLanguage.detect(text), .english, text)
            XCTAssertEqual(TranscriptCleanup.cleanAutomatically(text, enabled: true).lowercased(), expected.lowercased(), text)
        }
        for text in ["Äh, wir treffen uns um zehn.", "Ich glaube, äh, das passt.", "Hmm, das ist gut."] {
            XCTAssertEqual(TranscriptLanguage.detect(text), .german, text)
        }
        XCTAssertEqual(TranscriptCleanup.cleanAutomatically("Äh, wir treffen uns um zehn.", enabled: true), "Wir treffen uns um zehn.")
    }

    func testUpToThreeWordsAndFillerOnlyTextStayAutomatic() {
        for text in ["um ok", "uh um ok", "Yes, um, please", "um", "Okay um", "Hmm, das"] {
            XCTAssertEqual(TranscriptLanguage.detect(text), .automatic, text)
        }
    }

    func testSerbianCyrillicBecomesLatinWithoutAnySetting() {
        let text = "Добар дан, ђак је дошао."
        XCTAssertEqual(TranscriptCleanup.cleanAutomatically(text, enabled: true), "Dobar dan, đak je došao.")
        XCTAssertEqual(TranscriptCleanup.cleanAutomatically(text, enabled: false), "Dobar dan, đak je došao.", "the script does not depend on the filler switch")
        let segments = TranscriptCleanup.cleanAutomatically([segment("Добар дан"), segment("ђак је дошао")], enabled: true)
        XCTAssertEqual(texts(segments), ["Dobar dan", "đak je došao"], "a chunk with a Serbian letter converts every segment")
        XCTAssertEqual(TranscriptCleanup.cleanAutomatically("Привет, как дела у тебя сегодня", enabled: true), "Привет, как дела у тебя сегодня", "Russian stays")
        XCTAssertEqual(TranscriptCleanup.cleanAutomatically("Ѓак ќе дојде, љубов", enabled: true), "Ѓак ќе дојде, љубов", "Macedonian stays")
    }

    func testEachChunkOfAMixedMeetingUsesItsOwnLanguage() {
        let english = TranscriptCleanup.cleanAutomatically(
            [segment("So um I think we should er ship it on Friday and uh tell the team")], enabled: true)
        let german = TranscriptCleanup.cleanAutomatically([segment("Wir treffen uns, äh, um zehn Uhr, ähm, im Büro")], enabled: true)
        XCTAssertEqual(texts(english), ["So I think we should ship it on Friday and tell the team"])
        XCTAssertEqual(texts(german), ["Wir treffen uns, um zehn Uhr, im Büro"])
    }
#endif
}
