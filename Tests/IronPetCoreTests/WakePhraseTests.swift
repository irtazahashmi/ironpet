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
        XCTAssertNil(rest("Hi Ghost"))
        XCTAssertNil(rest("Okay Ghost"))
    }
}
