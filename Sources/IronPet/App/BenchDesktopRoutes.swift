import AppKit
import EventKit
import IronPetCore

/// The `/test/desktop/*` routes of the bench copy (part BC). They exist only with `--test-mode` and drive the desktop helper the way his
/// voice does: `hear` hands a finished sentence to the same path as the open microphone, `hear-wav` feeds a 16 kHz WAV through the live
/// speech path, `state` reports what the flame and the card show, `answer` answers an approval, `stop` stops the task, `permissions`
/// reports the grants, and `config` sets the per-test money limit and effort. None of them reads or returns the key.
@MainActor
struct BenchDesktopRoutes {
    var enabled: Bool
    var hear: (String) -> Void = { _ in }
    /// Feeds the samples at real time into the listener and returns when the last voiced sample is fed, in seconds since 1970.
    var hearSamples: ([Float]) -> Double = { _ in 0 }
    /// Posts one key combo through the HID tap as a person would press it. False for a combo it cannot press.
    var postKey: (String) -> Bool = { _ in false }
    /// Moves the pointer to a point in display coordinates through the HID tap, as a hand would. For the tooltip experiment (S716).
    var movePointer: (CGPoint) -> Bool = { _ in false }
    var state: () -> [String: Any] = { [:] }
    var answer: (Bool) -> Void = { _ in }
    var stop: () -> Void = {}
    /// Sets what the run needs per test: `taskLimitDollars`, `effort` and `effortMax`. Returns the values now in force.
    var configure: ([String: Any]) -> [String: Any] = { _ in [:] }
    var keyLoaded: () -> Bool = { false }
    /// The Helper log's newest rows as plain text fields, for the runner's checks. Holds no key.
    var log: () -> [[String: Any]] = { [] }
    /// Test 9 reads the Calendar event through EventKit in this app, which needs its own Calendar access, not Screen Recording.
    var calendarEvent: (String) -> [String: Any] = { BenchCalendar.event(titled: $0) }
    /// Calendar access for test 9: true asks macOS once (the prompt shows on the Mac, and only the user answers it), either way it returns the status.
    var calendarAccess: (Bool) -> String = { _ in "unknown" }
    /// Makes the "IronPet Bench" calendar and puts the event in it at 11:00 today, or moves it back there. Idempotent, so test 9 starts from the same state.
    var calendarSetup: (String) -> [String: Any] = { BenchCalendar.setUp(eventTitled: $0) }
    /// The cleaned Accessibility tree of an app's front window, as the helper reads it, for designing a guard from facts. Test mode only.
    var tree: (String) -> [String: Any] = { _ in ["ok": false, "error": "not wired"] }
    /// Test mode only: one desktop tool call run straight on the screen, with no model. It starts the call and answers at once; `actResult`
    /// holds the answer when it is done (the call needs the main thread, which is waiting on this route).
    var act: (String, [String: Any]) -> [String: Any] = { _, _ in ["ok": false, "error": "not wired"] }
    var actResult: () -> [String: Any] = { ["ok": false, "error": "not wired"] }
    var permissions: () -> [String: Any] = { BenchPermissions.current() }
    /// Starts the end pause measurement (`BenchEndPause`) and reads its progress. No model call, no cost.
    var endPause: ([String: Any]) -> [String: Any] = { _ in ["ok": false, "error": "not wired"] }
    var endPauseProgress: () -> [String: Any] = { ["ok": false, "error": "not wired"] }
    /// The on-device speech models voice needs. True starts the app's own download of the ones missing; either way it returns their states.
    var voiceModels: (Bool) -> [String: Any] = { _ in [:] }

    /// An automated run must not read or operate the real screen. The bench copy (test mode with a key file) must: the helper has to see
    /// and click the fixture, so it takes the live Accessibility, capture, opener and clipboard.
    static func usesIdleDesktop(testMode: Bool, benchKeyLoaded: Bool) -> Bool { testMode && !benchKeyLoaded }

    func handle(method: String, path: String, body: [String: Any]) -> Data {
        guard enabled else { return Self.encode(["ok": false, "error": "the desktop test routes need --test-mode"]) }
        switch (method, path) {
        case ("POST", "/test/desktop/hear"):
            guard let text = body["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return Self.encode(["ok": false, "error": "text is required"])
            }
            hear(text)
            return Self.encode(["ok": true])
        case ("POST", "/test/desktop/hear-wav"):
            guard let file = body["path"] as? String, let data = FileManager.default.contents(atPath: file) else {
                return Self.encode(["ok": false, "error": "path is required and must be a readable WAV file"])
            }
            do {
                return Self.encode(["ok": true, "speechEndAt": hearSamples(try BenchWav.samples(data))])
            } catch BenchWav.Failure.format(let why) {
                return Self.encode(["ok": false, "error": "the WAV has the wrong format: \(why)"])
            } catch {
                return Self.encode(["ok": false, "error": "that file is not a WAV"])
            }
        case ("POST", "/test/desktop/key"):
            guard let combo = body["combo"] as? String, !combo.isEmpty else { return Self.encode(["ok": false, "error": "combo is required"]) }
            guard postKey(combo) else { return Self.encode(["ok": false, "error": "that key combo could not be pressed"]) }
            return Self.encode(["ok": true, "postedAt": Date().timeIntervalSince1970])
        case ("GET", "/test/desktop/calendar-access"), ("POST", "/test/desktop/calendar-access"):
            return Self.encode(["ok": true, "status": calendarAccess(method == "POST")])
        case ("POST", "/test/desktop/calendar-setup"):
            var result = calendarSetup("Bench Meeting")
            result["ok"] = result["ok"] ?? true
            return Self.encode(result)
        case ("POST", "/test/desktop/pointer"):
            guard let x = (body["x"] as? NSNumber)?.doubleValue, let y = (body["y"] as? NSNumber)?.doubleValue else {
                return Self.encode(["ok": false, "error": "x and y are required"])
            }
            guard movePointer(CGPoint(x: x, y: y)) else { return Self.encode(["ok": false, "error": "the pointer could not be moved"]) }
            return Self.encode(["ok": true, "movedAt": Date().timeIntervalSince1970])
        case ("GET", "/test/desktop/state"):
            var result = state()
            result["ok"] = true
            return Self.encode(result)
        case ("POST", "/test/desktop/act"):
            guard let tool = body["tool"] as? String, !tool.isEmpty else { return Self.encode(["ok": false, "error": "tool is required"]) }
            return Self.encode(act(tool, body["args"] as? [String: Any] ?? [:]))
        case ("GET", "/test/desktop/act-result"):
            return Self.encode(actResult())
        case ("POST", "/test/desktop/tree"):
            return Self.encode(tree(body["app"] as? String ?? "Calendar"))
        case ("GET", "/test/desktop/log"):
            return Self.encode(["ok": true, "rows": log()])
        case ("POST", "/test/desktop/answer"):
            answer(body["yes"] as? Bool ?? false)
            return Self.encode(["ok": true])
        case ("POST", "/test/desktop/stop"):
            stop()
            return Self.encode(["ok": true])
        case ("POST", "/test/desktop/config"):
            var result = configure(body)
            result["ok"] = true
            return Self.encode(result)
        case ("POST", "/test/desktop/calendar-event"):
            guard let title = body["title"] as? String, !title.isEmpty else { return Self.encode(["ok": false, "error": "title is required"]) }
            var result = calendarEvent(title)
            result["ok"] = true
            return Self.encode(result)
        case ("GET", "/test/desktop/voice-models"), ("POST", "/test/desktop/voice-models"):
            var result = voiceModels(method == "POST")
            result["ok"] = true
            return Self.encode(result)
        case ("POST", "/test/desktop/end-pause"):
            return Self.encode(endPause(body))
        case ("GET", "/test/desktop/end-pause"):
            return Self.encode(endPauseProgress())
        case ("GET", "/test/desktop/permissions"):
            var result = permissions()
            result["keyLoaded"] = keyLoaded()
            result["ok"] = true
            return Self.encode(result)
        default:
            return Self.encode(["ok": false, "error": "unknown desktop test endpoint \(method) \(path)"])
        }
    }

    static func encode(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
    }
}

/// The grants the bench app holds, read from inside the app so nothing asks: none of these calls shows a dialog. Calendar is listed
/// because test 9 reads its event through EventKit, which has its own Calendar access that Screen Recording and Accessibility do not cover.
@MainActor
enum BenchPermissions {
    static func current() -> [String: Any] {
        [
            "ax": AXIsProcessTrusted(),
            "screen": CGPreflightScreenCaptureAccess(),
            "postEvent": CGPreflightPostEventAccess(),
            "calendar": calendar(EKEventStore.authorizationStatus(for: .event)),
            "screenLocked": WakeWordController.screenLocked(),
            // The helper's money limit applies only to a model with a saved price. "" when there is none yet: the app fetches the list once a day.
            "priceDate": DesktopUsageReporter.live?.savedPriceDate(provider: "anthropic", model: AnthropicDesktopProvider.defaultModel) ?? "",
            "pricedModel": AnthropicDesktopProvider.defaultModel,
        ]
    }

    static func calendar(_ status: EKAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "notDetermined"
        case .restricted: return "restricted"
        case .denied: return "denied"
        case .fullAccess: return "fullAccess"
        case .writeOnly: return "writeOnly"
        @unknown default: return "unknown"
        }
    }
}

/// The one Calendar read of the benchmark: the start time of an event by its title, in the local "IronPet Bench" calendar.
@MainActor
/// An Accessibility node as plain JSON: role, subrole, title, description, value, page id, focus and actions, then its children.
enum BenchTreeDump {
    nonisolated static func dump(_ node: AXNode) -> [String: Any] {
        var out: [String: Any] = ["role": node.role]
        if let value = node.subrole { out["subrole"] = value }
        if let value = node.title, !value.isEmpty { out["title"] = value }
        if let value = node.description, !value.isEmpty { out["description"] = value }
        if let value = node.value, !value.isEmpty { out["value"] = value }
        if let value = node.domId { out["domId"] = value }
        if node.focused { out["focused"] = true }
        if node.hidden { out["hidden"] = true }
        if !node.actions.isEmpty { out["actions"] = node.actions }
        if !node.children.isEmpty { out["children"] = node.children.map(dump) }
        return out
    }
}

enum BenchCalendar {
    static let calendarName = "IronPet Bench"

    static func accessStatus() -> String {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .notDetermined: return "notDetermined"
        case .restricted: return "restricted"
        case .denied: return "denied"
        case .fullAccess: return "fullAccess"
        case .writeOnly: return "writeOnly"
        @unknown default: return "unknown"
        }
    }

    /// The "IronPet Bench" calendar (local) with the event at 11:00 today. Needs full Calendar access, which only the user grants.
    static func setUp(eventTitled title: String, now: Date = Date()) -> [String: Any] {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return ["ok": false, "error": "Calendar access is not granted"] }
        let store = EKEventStore()
        var calendar = store.calendars(for: .event).first { $0.title == calendarName }
        if calendar == nil {
            guard let source = store.sources.first(where: { $0.sourceType == .local }) ?? store.defaultCalendarForNewEvents?.source else {
                return ["ok": false, "error": "no calendar source can hold a new calendar"]
            }
            let made = EKCalendar(for: .event, eventStore: store)
            made.title = calendarName
            made.source = source
            do { try store.saveCalendar(made, commit: true) } catch { return ["ok": false, "error": "the calendar could not be saved: \(error.localizedDescription)"] }
            calendar = made
        }
        guard let calendar else { return ["ok": false, "error": "no calendar"] }
        let start = Calendar.current.date(bySettingHour: 11, minute: 0, second: 0, of: now) ?? now
        // Every calendar with this name counts: Calendar shows them all, and a second one kept an event at 15:00 after the first was reset.
        let named = store.calendars(for: .event).filter { $0.title == calendarName }
        let predicate = store.predicateForEvents(withStart: now.addingTimeInterval(-7 * 86_400), end: now.addingTimeInterval(30 * 86_400), calendars: named)
        let existing = store.events(matching: predicate).filter { $0.title == title }
        // A fresh event every time: Calendar kept showing the 15:00 an earlier helper run had set on the old one while EventKit read 11:00.
        for old in existing { try? store.remove(old, span: .futureEvents, commit: true) }
        let event = EKEvent(eventStore: store)
        event.title = title
        event.calendar = calendar
        event.startDate = start
        event.endDate = start.addingTimeInterval(3_600)
        event.notes = nil
        event.location = nil
        event.isAllDay = false
        for alarm in event.alarms ?? [] { event.removeAlarm(alarm) }
        do { try store.save(event, span: .thisEvent, commit: true) } catch { return ["ok": false, "error": "the event could not be saved: \(error.localizedDescription)"] }
        return ["ok": true, "start": clock(start), "calendars": named.count, "events": existing.count]
    }

    /// Asks macOS for full Calendar access. The system prompt shows on the Mac; nobody clicks it from here.
    static func requestAccess() {
        EKEventStore().requestFullAccessToEvents { _, _ in }
    }

    static func event(titled title: String, now: Date = Date()) -> [String: Any] {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return ["found": false, "error": "Calendar access is not granted"] }
        let store = EKEventStore()
        // Another process (Calendar) wrote the edit: ask the store to read it again before the events are listed.
        store.reset()
        store.refreshSourcesIfNecessary()
        let named = store.calendars(for: .event).filter { $0.title == calendarName }
        guard !named.isEmpty else { return ["found": false, "error": "the \(calendarName) calendar does not exist"] }
        let predicate = store.predicateForEvents(withStart: now.addingTimeInterval(-7 * 86_400), end: now.addingTimeInterval(30 * 86_400), calendars: named)
        let matching = store.events(matching: predicate).filter { $0.title == title }
        guard let event = matching.first else { return ["found": false, "error": "no such event", "calendars": named.count] }
        var calendarDay = Calendar.current
        calendarDay.timeZone = .current
        return ["found": true, "calendars": named.count, "events": matching.count, "starts": matching.map { clock($0.startDate) },
                "start": clock(event.startDate), "end": clock(event.endDate), "title": event.title ?? "",
                "calendar": event.calendar?.title ?? "", "notes": event.notes ?? "", "alarms": event.alarms?.count ?? 0,
                "location": event.location ?? "", "allDay": event.isAllDay,
                "startsToday": calendarDay.isDate(event.startDate, inSameDayAs: now),
                "endsSameDay": calendarDay.isDate(event.startDate, inSameDayAs: event.endDate)]
    }

    /// "15:00": the hour and minute in the local time zone.
    static func clock(_ date: Date, in zone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }
}

/// The pointer moved the way a hand moves it, through the HID tap. Test mode only.
enum BenchPointerMove {
    /// Two small moves that end on the point, so the app under it gets a mouse-moved event, not a jump.
    static func move(to point: CGPoint) -> Bool {
        let source = CGEventSource(stateID: .hidSystemState)
        for step in [CGPoint(x: point.x - 6, y: point.y - 6), point] {
            guard let event = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: step, mouseButton: .left) else { return false }
            event.post(tap: .cghidEventTap)
            Thread.sleep(forTimeInterval: 0.05)
        }
        return true
    }
}

/// A key pressed the way a person presses it: a down and an up event at the HID tap, with no own-input mark. The helper's Esc handler
/// skips keys that `DesktopOwnInput` or the own-event marker claim, so a bench Esc must carry neither. Test mode only.
enum BenchKeyPress {
    static func post(_ combo: String) -> Bool {
        guard case .success(let stroke) = DesktopKeys.parse(combo) else { return false }
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(stroke.keyCode), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(stroke.keyCode), keyDown: false) else { return false }
        for event in [down, up] {
            event.flags = CGEventFlags(rawValue: UInt64(stroke.flags.rawValue))
            event.post(tap: .cghidEventTap)
        }
        return true
    }
}
