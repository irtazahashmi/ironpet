import XCTest
@testable import IronPet
@testable import IronPetCore

/// S3: reminders stay silent outside the work hours the About you step sets, and start counting again when they begin.
final class NudgeQuietHoursTests: AutomationTestCase {
    func testRemindersHoldBackWhileQuietAndRestartTheirClockAfterwards() {
        let rig = makeRig([bubble("stretch", minutes: 60)])
        var fired = 0
        rig.engine.onFire = { _ in fired += 1 }
        run(rig, minutes: 50)
        clock.quiet = true
        run(rig, minutes: 120)
        XCTAssertEqual(fired, 0, "nothing goes out outside the hours, however long it waits")
        clock.quiet = false
        run(rig, minutes: 30)
        XCTAssertEqual(fired, 0, "the hours' start does not release a backlog; the clock starts over")
        run(rig, minutes: 31)
        XCTAssertEqual(fired, 1)
    }
}
