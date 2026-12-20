import XCTest
@testable import IronPetCore

/// CHANGE59 (S761): the app notes come from one section of the ironpet-desktop skill, keyed by bundle id.
final class DesktopAppNotesTests: XCTestCase {
    func testTheBundledSkillHoldsTheCalendarNoteAndNothingElseAboutCalendarInThePrompt() {
        XCTAssertEqual(DesktopAppNotes.note(for: "com.apple.iCal"),
                       "In an event's popover, press Return twice: that closes it and saves the change. After Escape the change was not saved, and Return once only ends the field you were in. Then read the event back in the calendar view.")
        XCTAssertNil(DesktopAppNotes.note(for: "com.apple.Safari"))
        for effort in [false, true] { XCTAssertFalse(DesktopAgentPrompt.system(effort: effort).contains("Return twice"), "the system prompt is unchanged") }
    }

    func testOnlyTheAppNotesSectionIsRead() {
        let skill = "## Other\n- com.x.a: not a note\n\n## App notes\n\nSome intro.\n- com.x.b: Press Escape.\n- two words: skipped\n- com.x.c:\n\n## After\n- com.x.d: no\n"
        XCTAssertEqual(DesktopAppNotes.notes(in: skill), ["com.x.b": "Press Escape."])
        XCTAssertEqual(DesktopAppNotes.note(for: "COM.X.B", in: DesktopAppNotes.notes(in: skill)), "Press Escape.")
    }
}
