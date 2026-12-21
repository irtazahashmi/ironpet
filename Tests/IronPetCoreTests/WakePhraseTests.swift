import XCTest
@testable import IronPetCore

final class WakePhraseTests: XCTestCase {
    private func rest(_ heard: String, _ name: String = "Ghost") -> String? {
        WakePhrase.match(heard, petName: name)?.rest
    }

    func testThePhraseAloneMatchesWithNothingAfterIt() {
        XCTAssertEqual(rest("Hey Ghost"), "")
        XCTAssertEqual(rest("Hey, Ghost."), "")
        XCTAssertEqual(rest("hey ghost!"), "")
    }

    func testTheRestOfTheSentenceIsTheFirstTurn() {
        XCTAssertEqual(rest("Hey Ghost, what's on my calendar"), "what's on my calendar")
        XCTAssertEqual(rest("Hey Ghost. What's on my calendar?"), "What's on my calendar?")
        XCTAssertEqual(rest("Hey Ghost - check my mail"), "check my mail")
    }

    func testTheBareNameDoesNotWake() {
        XCTAssertNil(rest("Ghost"))
        XCTAssertNil(rest("Ghost, what's on my calendar"))
        XCTAssertNil(rest("I think the ghost is in the attic"))
    }

    func testThePhraseInTheMiddleOfASentenceDoesNotWake() {
        XCTAssertNil(rest("so I told him hey ghost is a nice name"))
        XCTAssertNil(rest("okay hey ghost"))
    }

    func testAnotherNameDoesNotWake() {
        XCTAssertNil(rest("Hey Casper"))
        XCTAssertNil(rest("Hey there"))
        XCTAssertNil(rest("Hey"))
        XCTAssertNil(rest(""))
    }

    func testAnyNameWorksAndFollowsARename() {
        XCTAssertEqual(rest("Hey Pixel, hi", "Pixel"), "hi")
        XCTAssertNil(rest("Hey Ghost", "Pixel"))
        XCTAssertEqual(rest("Hey Mister Bean, hello", "Mister Bean"), "hello")
        XCTAssertNil(rest("Hey Mister", "Mister Bean"))
        XCTAssertEqual(rest("Hey Zoë", "Zoe"), "")
        XCTAssertEqual(rest("Hey Zoe", "Zoë"), "")
    }

    func testAnEmptyNameNeverMatches() {
        XCTAssertNil(rest("Hey Ghost", ""))
        XCTAssertNil(rest("Hey there", "  "))
    }

    func testALongNameToleratesOneWrongLetterButAShortOneDoesNot() {
        XCTAssertEqual(rest("Hey Pixl", "Pixel"), "")
        XCTAssertNil(rest("Hey Pixxxl", "Pixel"))
        XCTAssertNil(rest("Hey Bob", "Bo"))
        XCTAssertNil(rest("Hey Cat", "Cap"))
    }

    func testHeyIsSpelledTheWayTheModelWritesIt() {
        XCTAssertEqual(rest("Hay Ghost"), "")
        XCTAssertEqual(rest("Hi Ghost"), "")
        XCTAssertNil(rest("Okay Ghost"))
    }

    func testBunnyIsHeardTheWayParakeetWritesIt() {
        XCTAssertEqual(rest("Hey Bonnie", "Bunny"), "")
        XCTAssertEqual(rest("hey, bunny", "Bunny"), "")
        XCTAssertEqual(rest("Hi bunny.", "Bunny"), "")
        XCTAssertEqual(rest("Hi Bunny what's the weather", "Bunny"), "what's the weather")
    }

    func testEveryGreetingMatchesInAnyCaseWithPunctuation() {
        for greeting in ["hey", "hay", "hi", "a", "ay", "heh", "HEY", "Hi", "A", "Heh"] {
            XCTAssertEqual(rest("\(greeting) Bunny", "Bunny"), "", greeting)
            XCTAssertEqual(rest("\(greeting), bunny!", "Bunny"), "", greeting)
            XCTAssertEqual(rest("...\(greeting)... Bunny.", "Bunny"), "", greeting)
        }
    }

    func testTheNameMustOpenTheUtterance() {
        XCTAssertNil(rest("I saw a bunny today", "Bunny"))
        XCTAssertNil(rest("so hey bunny", "Bunny"))
        XCTAssertNil(rest("Bunny", "Bunny"))
    }

    /// "A bunny ran past" matches because "a" is a greeting. The issue accepts that, so there is no extra rule for it.
    func testTheGreetingAAcceptsABunnyRanPast() {
        XCTAssertEqual(rest("A bunny ran past", "Bunny"), "ran past")
    }

    /// Parakeet sometimes writes "Hey Bunny" as "Hey buddy" (edit distance 2, same first sound), so it must wake.
    func testBuddyIsHowParakeetSometimesWritesBunny() {
        XCTAssertEqual(rest("Hey buddy", "Bunny"), "")
        XCTAssertEqual(rest("Hey, Buddy. what's up", "Bunny"), "what's up")
    }

    /// Words that share a first letter with "Bunny" but end differently or have another number of syllables must not wake.
    func testWordsThatDoNotSoundLikeTheNameDoNotWake() {
        XCTAssertNil(rest("a bonus", "Bunny"))
        XCTAssertNil(rest("Hey bin", "Bunny"))
        XCTAssertNil(rest("Hey bunch", "Bunny"))
        XCTAssertNil(rest("Hey banana", "Bunny"))
        XCTAssertNil(rest("Hey Bonnie", "Ghost"))
    }

    func testSoundMatchNeedsAtLeastFourLetters() {
        XCTAssertNil(rest("Hey Zoey", "Zoe"))
        XCTAssertNil(rest("Hey Bob", "Bo"))
        XCTAssertEqual(rest("Hey Bonny", "Bunny"), "")
    }

    // MARK: Desktop phrase

    private func hit(_ heard: String, pet: String? = "Bunny", desktop: String? = "Flame") -> WakePhrase.Hit? {
        WakePhrase.detect(heard, petName: pet, desktopName: desktop)
    }

    func testTheCompanionPhraseStartsDesktopModeWithTheRestAsTheFirstRequest() {
        XCTAssertEqual(hit("Hey Flame"), WakePhrase.Hit(target: .desktop, rest: ""))
        XCTAssertEqual(hit("Hey Flame, open my calendar"), WakePhrase.Hit(target: .desktop, rest: "open my calendar"))
        XCTAssertEqual(hit("Hey, Flame. Open my calendar?"), WakePhrase.Hit(target: .desktop, rest: "Open my calendar?"))
    }

    func testThePetPhraseStillStartsVoiceMode() {
        XCTAssertEqual(hit("Hey Bunny")?.target, .voice)
        XCTAssertEqual(hit("Hey Bonnie, hello"), WakePhrase.Hit(target: .voice, rest: "hello"))
        XCTAssertEqual(hit("Hey Flame")?.target, .desktop)
    }

    func testARoomWithoutThePhraseDoesNothing() {
        for text in ["what's the weather like in the office", "flame", "the flame is nice", "hey, what's up", "Flame, open my calendar"] {
            XCTAssertNil(hit(text), text)
        }
    }

    func testAPhraseThatIsOffDoesNotMatch() {
        XCTAssertNil(hit("Hey Flame", desktop: nil))
        XCTAssertNil(hit("Hey Bunny", pet: nil))
        XCTAssertEqual(hit("Hey Flame", pet: nil)?.target, .desktop)
        XCTAssertNil(hit("Hey Flame", pet: nil, desktop: nil))
    }

    func testTheCompanionFollowsTheNameItIsGiven() {
        XCTAssertEqual(hit("Hey Star", desktop: "Star")?.target, .desktop)
        XCTAssertNil(hit("Hey Flame", desktop: "Star"))
    }

    func testAPetNamedLikeTheCompanionWinsAndTheCollisionIsReported() {
        XCTAssertTrue(WakePhrase.collides(petName: "Flame", desktopName: "Flame"))
        XCTAssertEqual(hit("Hey Flame", pet: "Flame")?.target, .voice)
        // Near spellings count in either direction.
        XCTAssertTrue(WakePhrase.collides(petName: "Blame", desktopName: "Flame"))
        XCTAssertTrue(WakePhrase.collides(petName: "Flame", desktopName: "Blame"))
        XCTAssertFalse(WakePhrase.collides(petName: "Bunny", desktopName: "Flame"))
        XCTAssertFalse(WakePhrase.collides(petName: "", desktopName: "Flame"))
        XCTAssertFalse(WakePhrase.collides(petName: nil, desktopName: "Flame"))
    }

    func testThePhraseWithMoreWordsIsCheckedFirst() {
        XCTAssertEqual(hit("Hey Flame Thrower", pet: "Flame Thrower", desktop: "Heart")?.target, .voice)
        XCTAssertEqual(hit("Hey Mister Bean", pet: "Mister Bean", desktop: "Star")?.rest, "")
    }

    // The tolerance rules make short words match near spellings. These are written down, not fixed.
    func testNearMissesOfTheCompanionNames() {
        XCTAssertEqual(hit("Hey blame")?.target, .desktop)
        XCTAssertEqual(hit("Hey frame")?.target, .desktop)
        XCTAssertEqual(hit("Hey heard", desktop: "Heart")?.target, .desktop)
        XCTAssertEqual(hit("Hey stir", desktop: "Star")?.target, .desktop, "same consonants and one vowel group")
        XCTAssertNil(hit("Hey store", desktop: "Star"))
        XCTAssertNil(hit("Hey there", desktop: "Heart"))
        XCTAssertNil(hit("I said hey flame"), "the greeting must open the utterance")
    }

    func testTheConfigNamesThePhrasesThatAreOn() {
        var config = Config()
        XCTAssertNil(config.voiceWakeName)
        XCTAssertNil(config.desktopWakeName)
        config.pet.name = "Bunny"
        config.voiceMode.wakeWord = true
        config.desktopControl.wakeWord = true
        XCTAssertNil(config.voiceWakeName, "voice notes are off")
        XCTAssertNil(config.desktopWakeName)
        config.voice.enabled = true
        XCTAssertEqual(config.voiceWakeName, "Bunny")
        XCTAssertNil(config.desktopWakeName, "desktop control is off")
        config.desktopControl.enabled = true
        XCTAssertEqual(config.desktopWakeName, "Flame")
        config.desktopControl.companion = .star
        XCTAssertEqual(config.desktopWakeName, "Star")
        config.desktopControl.wakeWord = false
        XCTAssertNil(config.desktopWakeName)
    }

    func testTheDesktopPhraseIsOffByDefaultAndAnOldFileLoadsWithoutIt() throws {
        XCTAssertFalse(Config().desktopControl.wakeWord)
        let old = try JSONDecoder().decode(Config.DesktopControl.self, from: Data(#"{"enabled":true,"companion":"star"}"#.utf8))
        XCTAssertFalse(old.wakeWord)
        XCTAssertTrue(old.enabled)
        let on = try JSONDecoder().decode(Config.DesktopControl.self, from: Data(#"{"wakeWord":true}"#.utf8))
        XCTAssertTrue(on.wakeWord)
    }

    func testTheDesktopWakeHandsTheRestToTheAgentOnlyWhenTheModeTurnsOn() {
        var on = false
        var started: [String] = []
        func run(_ text: String, accepts: Bool = true, alreadyOn: Bool = false) -> Bool {
            on = alreadyOn
            started = []
            return DesktopWake.handle(firstRequest: text, isOn: { on }, turnOn: { on = accepts }, start: { started.append($0) })
        }
        XCTAssertTrue(run("open my calendar"))
        XCTAssertEqual(started, ["open my calendar"])
        XCTAssertTrue(run(""))
        XCTAssertEqual(started, [])
        XCTAssertTrue(run("  "))
        XCTAssertEqual(started, [])
        XCTAssertFalse(run("open my calendar", accepts: false), "a refusal reports false")
        XCTAssertEqual(started, [])
        XCTAssertTrue(run("open my calendar", alreadyOn: true))
        XCTAssertEqual(started, [], "a mode that is on already starts nothing")
    }
}
