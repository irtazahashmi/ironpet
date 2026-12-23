import XCTest
@testable import IronPetKit

final class TranscriptCleanupTests: XCTestCase {
    private func clean(_ text: String, _ language: DictationLanguage = .automatic) -> String {
        TranscriptCleanup.clean(text, language: language, enabled: true)
    }

    // MARK: Scenarios from the issue

    func testEnglishFillersGoAndTheCapitalMovesOn() {
        XCTAssertEqual(clean("Um, so I think uh we should go", .english), "So I think we should go")
    }

    func testGermanUmStaysBecauseItMeansAt() {
        XCTAssertEqual(clean("Wir treffen uns um acht", .german), "Wir treffen uns um acht")
    }

    func testAutomaticRemovesOnlyUniversalTokens() {
        XCTAssertEqual(clean("hmm okay"), "okay")
        XCTAssertEqual(clean("Hmm, okay"), "Okay")
        for kept in ["um okay", "eh okay", "e okay", "er okay", "ah okay", "euh okay"] {
            XCTAssertEqual(clean(kept), kept)
        }
    }

    func testStuttersCollapseFromThreeRepeats() {
        XCTAssertEqual(clean("I I I I want", .english), "I want")
        XCTAssertEqual(clean("I I I I want", .german), "I want")
        XCTAssertEqual(clean("no no", .english), "no no")
        XCTAssertEqual(clean("The the the cat", .english), "The cat")
        XCTAssertEqual(clean("we we we, go", .english), "we, go")
        XCTAssertEqual(clean("He said \"I I I want\"", .english), "He said \"I want\"")
    }

    func testSettingOffLeavesTheTextAlone() {
        XCTAssertEqual(TranscriptCleanup.clean("Um, I I I want hmm", language: .english, enabled: false), "Um, I I I want hmm")
    }

    func testSegmentsAreCleanedAndEmptyOnesDropped() {
        let segments = [TimedSegment(start: 0, end: 1, text: "Hmm."), TimedSegment(start: 1, end: 2, text: "Um, hello", noSpeechProb: 0.1)]
        let cleaned = TranscriptCleanup.clean(segments, language: .english, enabled: true)
        XCTAssertEqual(cleaned, [TimedSegment(start: 1, end: 2, text: "Hello", noSpeechProb: 0.1)])
        XCTAssertEqual(TranscriptCleanup.clean(segments, language: .english, enabled: false), segments)
    }

    // MARK: Universal pattern

    func testUniversalTokensGoInEveryLanguage() {
        let fillers = ["uh", "uhm", "umm", "uhh", "uhhh", "ehh", "ehm", "ahm", "hmm", "hm", "mmm", "хм", "ммм", "aaa", "eeee", "yyy",
                       "ööö", "öö", "ăăă", "îîî", "mmmm", "mm", "hmmm", "эээ", "ээ", "мммм", "εεε", "μμμμ", "EEE", "Ööö", "ЭЭЭ"]
        for language in DictationLanguage.allCases {
            for filler in fillers {
                XCTAssertEqual(clean("we \(filler) go", language), "we go", "\(filler) in \(language)")
            }
        }
    }

    func testTwoLetterHesitationsOutsideThePatternStay() {
        XCTAssertEqual(clean("aa ee yy"), "aa ee yy")
    }

    func testPunctuationAndSentenceEnds() {
        XCTAssertEqual(clean("so, um, we go", .english), "so, we go")
        XCTAssertEqual(clean("we go um.", .english), "we go.")
        XCTAssertEqual(clean("It ended. Um. Then we left", .english), "It ended. Then we left")
        XCTAssertEqual(clean("we should, um", .english), "we should")
        XCTAssertEqual(clean("Hmm.", .english), "")
    }

    func testWordsWithHyphensAndApostrophesStay() {
        XCTAssertEqual(clean("uh-huh, right", .english), "uh-huh, right")
        XCTAssertEqual(clean("umbrella and number and human", .english), "umbrella and number and human")
    }

    func testNonAsciiWordsKeepTheirBoundaries() {
        XCTAssertEqual(clean("öhm schön", .german), "schön")
        XCTAssertEqual(clean("ähm, äh Ärger", .german), "Ärger")
        XCTAssertEqual(clean("хм привет мир", .russian), "привет мир")
        XCTAssertEqual(clean("εε καλημέρα", .greek), "καλημέρα")
    }

    // MARK: Serbian and Polish

    func testSerbianAndPolishExamples() {
        XCTAssertEqual(clean("E, to je to", .serbian), "E, to je to")
        XCTAssertEqual(clean("Eee, to je to", .serbian), "To je to")
        XCTAssertEqual(clean("No to idziemy", .polish), "No to idziemy")
        XCTAssertEqual(clean("Yyy, idziemy", .polish), "Idziemy")
    }

    // MARK: One remove test and one keep test per language

    func testEveryLanguageRemovesItsFillerAndKeepsItsRealWords() {
        let cases: [(DictationLanguage, remove: String, expected: String, keep: String)] = [
            (.english, "Um, I think er we go", "I think we go", "Well, I like it"),
            (.german, "Äh, wir treffen uns ähm um acht", "Wir treffen uns um acht", "Also, na gut, um acht"),
            (.french, "Euh, on y va hein", "On y va", "Bah, ben quoi"),
            (.spanish, "Eh, este es el plan", "Este es el plan", "Pues este bueno"),
            (.italian, "Ehm, cioè andiamo", "Cioè andiamo", "Mah, allora cioè andiamo"),
            (.portuguese, "Hã, é um bom plano", "É um bom plano", "É um tipo bom"),
            (.dutch, "Eh, dus we gaan uhm nou", "Dus we gaan nou", "Dus nou gaan we"),
            (.polish, "Yyy, no to idziemy eem", "No to idziemy", "No to idziemy"),
            (.czech, "Ehm, no tak jdeme", "No tak jdeme", "No tak jdeme"),
            (.slovak, "Eee, no tak ideme", "No tak ideme", "No tak ideme"),
            (.slovenian, "Eee, pa gremo", "Pa gremo", "Pa ovaj ono gremo"),
            (.croatian, "Mmm, pa idemo", "Pa idemo", "E, pa ovaj ono idemo"),
            (.serbian, "Eee, pa idemo", "Pa idemo", "E, pa ovaj ono idemo"),
            (.bosnian, "Eee, pa idemo", "Pa idemo", "E, pa ovaj ono idemo"),
            (.russian, "Э, ну вот это да", "Ну вот это да", "Ну вот это да"),
            (.ukrainian, "Гм, ну вот це так", "Ну вот це так", "Ну вот це так"),
            (.bulgarian, "Ммм, ну вот това е", "Ну вот това е", "Ну вот това е"),
            (.swedish, "Äh, ja nå okej", "Ja nå okej", "Ja nå okej"),
            (.norwegian, "Øhm, ja nå okei", "Ja nå okei", "Ja nå okei"),
            (.danish, "Øh, ja nå okay", "Ja nå okay", "Ja nå okay"),
            (.finnish, "Ööh, tota niinku mennään", "Tota niinku mennään", "Tota niinku mennään"),
            (.hungarian, "Ööö, hát izé megyünk", "Hát izé megyünk", "Hát izé megyünk"),
            (.romanian, "Ăă, deci păi mergem", "Deci păi mergem", "Deci păi mergem"),
            (.greek, "Εμ, δηλαδή πάμε", "Δηλαδή πάμε", "Δηλαδή πάμε"),
        ]
        XCTAssertEqual(Set(cases.map(\.0)).count, 24, "every language of the issue's table")
        for (language, remove, expected, keep) in cases {
            XCTAssertEqual(clean(remove, language), expected, "removes in \(language)")
            XCTAssertEqual(clean(keep, language), keep, "keeps in \(language)")
        }
    }

    func testGatedTokensStayInOtherLanguages() {
        XCTAssertEqual(clean("um acht", .german), "um acht")
        XCTAssertEqual(clean("um bom", .portuguese), "um bom")
        XCTAssertEqual(clean("er ist da", .german), "er ist da")
        XCTAssertEqual(clean("e uno", .italian), "e uno")
        XCTAssertEqual(clean("eh bien", .french), "eh bien")
    }

    // MARK: DictationLanguage

    func testDictationLanguageKeepsItsOldValuesAndHints() throws {
        for old in ["automatic", "english", "serbian", "croatian"] {
            XCTAssertEqual(try JSONDecoder().decode(DictationLanguage.self, from: Data("\"\(old)\"".utf8)).rawValue, old)
        }
        XCTAssertEqual(DictationLanguage.serbian.title, "Serbian (Latin script)")
        XCTAssertEqual(DictationLanguage.allCases.count, 25)
    }

    func testVoiceSettingsDefaultAndRoundTripTheFillerSetting() throws {
        XCTAssertTrue(PhoneVoiceSettings().removeFillerWords)
        var settings = PhoneVoiceSettings()
        settings.removeFillerWords = false
        let decoded = try JSONDecoder().decode(PhoneVoiceSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertFalse(decoded.removeFillerWords)
        let old = try JSONDecoder().decode(PhoneVoiceSettings.self, from: Data(#"{"spokenReplies":false}"#.utf8))
        XCTAssertTrue(old.removeFillerWords, "a stored value from before the setting keeps the default")
        XCTAssertFalse(old.spokenReplies)
    }

    func testHasWordsIsFalseForSoundsOnly() {
        for text in ["", " ", ".", "um", "Um.", "uh, um", "ähm", "euh", "eee", "hmm"] {
            XCTAssertFalse(TranscriptCleanup.hasWords(text), "\"\(text)\" has no real word")
        }
    }

    func testHasWordsIsTrueForRealWords() {
        for text in ["stop", "the the", "um the", "uh-huh", "Okay", "Ähm, warte", "7"] {
            XCTAssertTrue(TranscriptCleanup.hasWords(text), "\"\(text)\" has a real word")
        }
    }
}
