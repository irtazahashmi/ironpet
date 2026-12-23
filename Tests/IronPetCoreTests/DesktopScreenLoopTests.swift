import XCTest
@testable import IronPetCore

/// The loop, the tools and the setting of the current screen (S148 to S150).
@MainActor
final class DesktopScreenLoopTests: XCTestCase {
    private func tool(_ name: String) -> DesktopToolDef { DesktopAgentTools.all.first { $0.name == name }! }

    // MARK: S148

    func testThePromptHasTheScreenParagraphAndLosesTheScreenshotLines() async {
        let prompt = DesktopAgentPrompt.system
        XCTAssertTrue(prompt.contains("- Every message ends with the current screen: a picture of the display the front window is on, taken once the screen settled after your last actions, with the mouse pointer, and a list of the front window's elements (id, role, label, centre in picture pixels). It is always the newest state; earlier screens are not kept, so do not look for them. Act through ids with press, set_value, focus and key. When what you need is not in the list, find it in the picture and use click_at with its pixels, or element_at to see what is there. read_window gives the whole window, menu_bar the menu bar. Use screenshot only for another display or window, or a closer look at part of the screen."))
        XCTAssertFalse(prompt.contains("Use screenshot only when the tree cannot tell you what you need"))
        XCTAssertFalse(prompt.contains("A new screenshot follows"))
        XCTAssertFalse(prompt.contains("at most 3 drag/click_at per screenshot"))
        for def in DesktopAgentTools.all {
            XCTAssertFalse(def.description.contains("A new screenshot follows"), def.name)
            XCTAssertFalse(def.description.contains("at most 3 drag/click_at per screenshot"), def.name)
        }
    }

    func testTheToolTextsAreTheOnesOfTheBrief() async {
        XCTAssertEqual(tool("click_at").description, "Real mouse click at pixel x,y of the current screen picture (the picture at the end of the last message). count 2 is a double click. It moves the real pointer, clicks, and puts the pointer back.")
        XCTAssertEqual(tool("drag").description, "Real mouse drag. Start at element from_id or at pixel from_x,from_y of the current screen picture; end at to_id or at to_x,to_y. path is a list of [x, y] points in picture pixels for a freehand line; the pointer goes through every point in order.")
        XCTAssertTrue(tool("hover").description.contains("pixel x,y of the current screen picture"))
        XCTAssertFalse(tool("hover").description.contains("latest screenshot"))
        XCTAssertEqual(tool("screenshot").description, "An extra picture: display (a number) or window (from list_windows) for another view, or region {x, y, width, height} in pixels of the current screen picture for a closer look. With keep true, the region becomes the working region: from then on every screen carries its picture at full resolution after the main picture, until you send region null or the window moves. The current screen already ends every message, so never call this to check your work. Its pixels are for looking only.")
        XCTAssertEqual(tool("element_at").description, "What is at pixel x,y of the current screen picture: its role, label, id and frame. Use it when the picture shows something the element list does not name.")
        XCTAssertNotNil(tool("screenshot").properties["region"])
    }

    func testTheSystemTextAndTheToolListDoNotDependOnTheElementList() async {
        // Both are constants: they hold nothing of the setting, so the cached prefix is the same with the list on and off.
        XCTAssertEqual(DesktopAgentPrompt.system, DesktopAgentPrompt.system)
        XCTAssertEqual(DesktopAgentTools.all.map(\.name), DesktopAgentTools.all.map(\.name))
        XCTAssertFalse(DesktopAgentPrompt.system.contains("Element list off"))
    }

    // MARK: S149

    private func state(app: String = "Safari", window: String = "YouTube", focused: String = "", lines: [String] = ["a", "b"],
                       print: DesktopPixelPrint? = nil) -> DesktopStepChange.State {
        DesktopStepChange.State(app: app, window: window, focused: focused, lines: lines, print: print)
    }

    func testANewFrontAppOrWindowIsNamed() async {
        XCTAssertEqual(DesktopStepChange.line(before: state(app: "Finder", window: "Desktop"), after: state()), "Now in front: Safari, window \"YouTube\".")
        XCTAssertEqual(DesktopStepChange.line(before: state(window: "Home"), after: state()), "Now in front: Safari, window \"YouTube\".")
        XCTAssertEqual(DesktopStepChange.line(before: state(), after: state(window: "")), "Now in front: Safari.")
    }

    func testATreeChangeOnlySaysTheWindowChanged() async {
        XCTAssertEqual(DesktopStepChange.line(before: state(lines: ["a"]), after: state(lines: ["a", "b"])), "The window changed.")
        XCTAssertEqual(DesktopStepChange.line(before: state(focused: "x"), after: state(focused: "y")), "The window changed.")
    }

    func testAPictureChangeAloneAndNothingAtAll() async {
        let one = DesktopPixelPrint(width: 1, height: 1, cells: [1]), two = DesktopPixelPrint(width: 1, height: 1, cells: [2])
        XCTAssertEqual(DesktopStepChange.line(before: state(print: one), after: state(print: two)), "The picture changed; the elements did not.")
        XCTAssertEqual(DesktopStepChange.line(before: state(print: one), after: state(print: one)), "Nothing on the screen changed.")
        XCTAssertEqual(DesktopStepChange.line(before: state(), after: state()), "Nothing on the screen changed.")
    }

    func testTheLineHoldsNoTreeTextOrLabels() async {
        let line = DesktopStepChange.line(before: state(lines: ["[1] button \"Secret label\""]), after: state(lines: ["[2] button \"Other label\""]))
        XCTAssertFalse(line.contains("label"), line)
        XCTAssertFalse(line.contains("button"), line)
    }

    // MARK: S150

    func testTheElementListIsOnByDefaultAndForAnOldConfig() async throws {
        XCTAssertTrue(Config.DesktopControl().elementList)
        let old = try JSONDecoder().decode(Config.DesktopControl.self, from: Data(#"{"enabled":true}"#.utf8))
        XCTAssertTrue(old.elementList)
        let off = try JSONDecoder().decode(Config.DesktopControl.self, from: Data(#"{"elementList":false}"#.utf8))
        XCTAssertFalse(off.elementList)
        let round = try JSONDecoder().decode(Config.DesktopControl.self, from: JSONEncoder().encode(off))
        XCTAssertFalse(round.elementList)
    }

    func testTheBlockWithTheListOffHasTheOffLineAndNoElementLines() async {
        let map = DesktopPictureMap(display: DesktopRect(x: 0, y: 0, width: 1440, height: 900), width: 1280, height: 800)
        let text = DesktopScreenBlock.text(map: map, front: (app: "Safari", window: "YouTube"), pointer: .unknown, settle: .first,
                                           elements: ["[1] button \"Search\" 10,10"], failure: nil, listOn: false, pictureMissing: false)
        XCTAssertTrue(text.contains("Element list off."), text)
        XCTAssertFalse(text.contains("[1] button"), text)
    }
}
