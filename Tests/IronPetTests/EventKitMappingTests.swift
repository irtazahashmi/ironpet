import EventKit
import IronPetCore
import XCTest
@testable import IronPet

/// The value mapping of the EventKit adapter. Nothing here creates an `EKEventStore`, so no test can ask macOS or read a calendar.
final class EventKitMappingTests: XCTestCase {
    func testOnlyFullAccessIsGrantedAndWriteOnlyIsNot() {
        XCTAssertEqual(EventKitMapping.status(.fullAccess), .granted)
        XCTAssertEqual(EventKitMapping.status(.writeOnly), .denied)
        XCTAssertEqual(EventKitMapping.status(.denied), .denied)
        XCTAssertEqual(EventKitMapping.status(.restricted), .restricted)
        XCTAssertEqual(EventKitMapping.status(.notDetermined), .notDetermined)
    }

    func testAnAllDayEventEndsOnASecondOfItsLastDay() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let draft = DeviceEventDraft(title: "Trip", start: start, end: start.addingTimeInterval(2 * 86400), isAllDay: true)
        XCTAssertEqual(EventKitMapping.eventDates(draft).end, start.addingTimeInterval(2 * 86400 - 1))
        let timed = DeviceEventDraft(title: "Call", start: start, end: start.addingTimeInterval(3600))
        XCTAssertEqual(EventKitMapping.eventDates(timed).end, start.addingTimeInterval(3600))
    }

    func testADueDateOnlyHasNoTimeAndATimedOneKeepsItsZone() {
        let dated = EventKitMapping.dueComponents(DeviceDue(year: 2026, month: 12, day: 28))
        XCTAssertEqual(dated.day, 28)
        XCTAssertNil(dated.hour)
        XCTAssertNil(dated.timeZone)
        let timed = EventKitMapping.dueComponents(DeviceDue(year: 2026, month: 12, day: 28, hour: 9, minute: 5, timeZone: "Europe/Berlin"))
        XCTAssertEqual(timed.hour, 9)
        XCTAssertEqual(timed.minute, 5)
        XCTAssertEqual(timed.timeZone?.identifier, "Europe/Berlin")
    }

    func testDueComponentsComeBackAsAValue() {
        XCTAssertNil(EventKitMapping.due(nil))
        XCTAssertNil(EventKitMapping.due(DateComponents(month: 1)), "no year and day")
        XCTAssertEqual(EventKitMapping.due(DateComponents(year: 2026, month: 12, day: 28)), DeviceDue(year: 2026, month: 12, day: 28))
        var timed = DateComponents(year: 2026, month: 12, day: 28, hour: 9)
        timed.timeZone = TimeZone(identifier: "Europe/Berlin")
        XCTAssertEqual(EventKitMapping.due(timed), DeviceDue(year: 2026, month: 12, day: 28, hour: 9, minute: 0, timeZone: "Europe/Berlin"))
    }

    func testOnlyATimedDueDateKeepsItsAlarm() {
        let moment = Date(timeIntervalSince1970: 1_800_000_000)
        let timed = DeviceReminderDraft(title: "a", due: DeviceDue(year: 2026, month: 12, day: 28, hour: 9, minute: 0), alarm: moment)
        XCTAssertEqual(EventKitMapping.alarmDate(timed), moment)
        let dated = DeviceReminderDraft(title: "a", due: DeviceDue(year: 2026, month: 12, day: 28), alarm: moment)
        XCTAssertNil(EventKitMapping.alarmDate(dated))
        XCTAssertNil(EventKitMapping.alarmDate(DeviceReminderDraft(title: "a")))
    }

    func testTheCalendarOrListIsTheNamedOneThenTheDefaultThenTheFirst() {
        let names = ["Home", "Work", "Errands"]
        XCTAssertEqual(EventKitMapping.choose(name: "work", among: names, defaultTitle: "Home"), 1)
        XCTAssertNil(EventKitMapping.choose(name: "Missing", among: names, defaultTitle: "Home"), "a name that does not exist is not replaced")
        XCTAssertEqual(EventKitMapping.choose(name: nil, among: names, defaultTitle: "Errands"), 2)
        XCTAssertEqual(EventKitMapping.choose(name: nil, among: names, defaultTitle: "Gone"), 0)
        XCTAssertNil(EventKitMapping.choose(name: nil, among: [], defaultTitle: nil))
    }

    func testMissingTextBecomesEmptyAndBlankNotesAreDropped() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let event = EventKitMapping.event(identifier: "1", title: nil, start: start, end: nil, isAllDay: false, location: "", notes: "", calendar: nil)
        XCTAssertEqual(event.title, "")
        XCTAssertEqual(event.end, start)
        XCTAssertNil(event.location)
        XCTAssertNil(event.notes)
        let reminder = EventKitMapping.reminder(identifier: "r", title: "Milk", due: nil, isCompleted: true, list: "Errands", notes: nil)
        XCTAssertEqual(reminder, DeviceReminder(id: "r", title: "Milk", isCompleted: true, list: "Errands"))
    }
}
