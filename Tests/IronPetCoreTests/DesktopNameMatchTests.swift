import XCTest
@testable import IronPetCore

final class DesktopNameMatchTests: XCTestCase {
    private func resolve(_ query: String, _ names: [String]) -> DesktopNameMatch.Resolution {
        DesktopNameMatch.resolve(query, candidates: names.map { [$0] })
    }

    func testCaseSpacesAndPunctuationDoNotMatter() {
        XCTAssertEqual(resolve("walking mate", ["Safari", "WalkingMate"]), .match(1))
        XCTAssertEqual(resolve("WALKING-MATE", ["WalkingMate"]), .match(0))
        XCTAssertEqual(resolve("i term", ["iTerm2", "Safari"]), .match(0), "a name inside another name is a good match")
    }

    func testASmallSpeechErrorStillMatches() {
        XCTAssertEqual(resolve("walkin mate", ["WalkingMate", "Notes"]), .match(0))
        XCTAssertEqual(resolve("spotifi", ["Spotify", "Notes"]), .match(0))
    }

    func testSeveralGoodMatchesLeadToAQuestion() {
        XCTAssertEqual(resolve("walking", ["WalkingMate", "WalkingPad Pro", "Notes"]), .ambiguous([0, 1]))
        XCTAssertEqual(resolve("walkingmate", ["WalkingMate", "WalkingMate Helper"]), .match(0), "one exact name wins")
    }

    func testNoMatchGivesTheClosestNames() {
        guard case .none(let closest) = resolve("walkmatt", ["Notes", "WalkingMate", "Safari"]) else { return XCTFail("should not match") }
        XCTAssertEqual(closest.first, 1)
        XCTAssertEqual(resolve("xyz", ["Notes"]), .none(closest: []))
    }

    func testOnlyAnExactNameCountsWhileTheUserStillSpeaks() {
        XCTAssertNil(DesktopNameMatch.exact("iterm", among: ["iTerm2"]), "a partial name does not open an app")
        XCTAssertNil(DesktopNameMatch.exact("i", among: ["iTerm2", "iPhone Mirroring"]))
        XCTAssertEqual(DesktopNameMatch.exact("i term 2", among: ["iTerm2"]), "iTerm2")
        XCTAssertEqual(DesktopNameMatch.exact("walking mate", among: ["WalkingMate"]), "WalkingMate")
        let fast = DesktopFastPath(appExists: { DesktopNameMatch.exact($0, among: ["iTerm2", "Safari"]) != nil })
        XCTAssertNil(fast.parse("open iterm"), "an unfinished name goes to the model, which does not open it either")
        XCTAssertEqual(fast.parse("open safari")?.first?.name, "open_app")
    }

    func testRunningAppsMayBeRegularOrAccessoryButNeverTheLoginWindow() {
        XCTAssertTrue(DesktopAppFilter.accepts(bundleId: "com.example.notes", policy: .regular))
        XCTAssertTrue(DesktopAppFilter.accepts(bundleId: "fi.zendit.WalkingPad", policy: .accessory))
        XCTAssertFalse(DesktopAppFilter.accepts(bundleId: "com.example.helper", policy: .prohibited))
        XCTAssertFalse(DesktopAppFilter.accepts(bundleId: CaptureFloor.loginWindow, policy: .accessory))
        XCTAssertFalse(DesktopAppFilter.accepts(bundleId: "", policy: .regular))
    }
}
