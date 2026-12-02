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
}
