import XCTest
@testable import IronPetCore

final class DesktopMicStartTests: XCTestCase {
    func testThePillSaysStartingUntilTheFirstAudioBufferThenListening() {
        var start = DesktopMicStart()
        let timing = DesktopTiming()
        XCTAssertEqual(start.title, "Starting the microphone…")
        start.micStarted(timing: timing, began: Date())
        XCTAssertEqual(start.title, "Starting the microphone…", "an engine that started is not yet sound")
        XCTAssertTrue(start.audio(timing: timing, since: Date().addingTimeInterval(-0.4)))
        XCTAssertEqual(start.title, "Listening…")
        XCTAssertFalse(start.audio(timing: timing, since: Date()), "only the first buffer counts")
    }

    func testTheMicStartIsItsOwnLogStepWithItsTime() {
        var start = DesktopMicStart()
        let timing = DesktopTiming()
        start.permissionChecked(timing: timing, since: Date().addingTimeInterval(-0.05))
        start.micStarted(timing: timing, began: Date().addingTimeInterval(-5.2))
        _ = start.audio(timing: timing, since: Date().addingTimeInterval(-5.5))
        let rows = timing.rows
        XCTAssertEqual(rows.map(\.step), ["microphone permission", "microphone start", "first audio"])
        XCTAssertEqual(rows[1].ms, 5_200, accuracy: 150, "the start alone took about 5.2 s")
        XCTAssertEqual(rows[2].ms, 5_500, accuracy: 150)
    }
}
