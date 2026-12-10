import IronPetKit
import XCTest

/// The rows of the chat background picker in Settings, which the UI test used to read off the screen.
final class BackgroundPickerTests: XCTestCase {
    func testThePickerListsDefaultAndEveryBuiltInInOrder() {
        let rows = ChatBackgrounds.pickerChoices(current: "default")
        XCTAssertEqual(rows.map(\.id), ["default", "dusk", "paws", "ghosts", "chatter", "leaves"])
        XCTAssertEqual(rows.map(\.name), ["Default", "Dusk", "Paws", "Ghosts", "Chatter", "Leaves"])
    }

    func testTheMacsChoiceIsTheOnlyRowMarkedSelected() {
        let rows = ChatBackgrounds.pickerChoices(current: "chatter")
        XCTAssertEqual(rows.filter(\.isSelected).map(\.id), ["chatter"])
        XCTAssertEqual(ChatBackgrounds.pickerChoices(current: "default").filter(\.isSelected).map(\.id), ["default"])
    }

    func testACustomImageRowShowsOnlyOnceTheMacHasOne() {
        XCTAssertFalse(ChatBackgrounds.pickerChoices(current: "paws").contains { $0.id == "custom" })
        let rows = ChatBackgrounds.pickerChoices(current: "custom")
        XCTAssertEqual(rows.last?.id, "custom")
        XCTAssertEqual(rows.last?.name, "Custom image")
        XCTAssertEqual(rows.filter(\.isSelected).map(\.id), ["custom"])
    }
}
