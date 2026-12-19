import XCTest
@testable import IronPetCore

/// S97 and S98: "command tab" and the ways a transcript mishears it run the app switcher with no model.
final class DesktopAppSwitcherTests: XCTestCase {
    private func parse(_ text: String) -> [DesktopToolCall]? {
        DesktopFastPath(appExists: { $0.lowercased() == "safari" }).parse(text)
    }

    func testCommandTabAndItsMisheardFormsGiveTheAppSwitcher() async {
        for phrase in [
            "command tab", "cmd tab", "comment tab", "comment app", "command app", "command tap", "switch apps", "switch windows",
            "switch the windows", "app switcher", "Command Tab.", "press command tab", "switch the windows like with command tab",
        ] {
            let calls = parse(phrase)
            XCTAssertEqual(calls?.count, 1, phrase)
            XCTAssertEqual(calls?.first?.name, "system_key", phrase)
            XCTAssertEqual(calls?.first?.args["name"] as? String, "app_switcher", phrase)
        }
    }

    func testSwitchToAnAppStillOpensIt() async {
        XCTAssertEqual(parse("switch to Safari")?.first?.name, "open_app")
    }

    func testOtherPhrasesWithTheWordsGiveNothing() async {
        XCTAssertNil(parse("open the comment app"))
        XCTAssertNil(parse("comment on this"))
    }

    func testThePromptTellsTheModelThatKeyNamesAreMisheard() async {
        XCTAssertTrue(DesktopAgentPrompt.system.contains("Transcripts mishear key names"))
    }
}
