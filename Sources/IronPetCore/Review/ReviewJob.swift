import Foundation

/// What to do with a scheduled run before an agent starts.
package enum AutomationRunGate: Equatable {
    case run
    /// Skip the run. `reason` goes in the automation's history. `note`, when there is one, is posted to the chat as a line that does not
    /// start a turn.
    case skip(reason: String, note: String?)
}

/// The weekly review: the built-in automation, the gate that stops it from running on empty data, and what happens to the agent's
/// answer. The agent only reads. ironpet files its suggestions in the inbox itself, from the routines block at the end of the answer.
@MainActor
package final class ReviewJob {
    package static let name = "Weekly review"
    package static let promptID = "time-review"
    static let captureNoteFlag = "capture-note"
    /// What Settings and the one-time chat note say when capture is off.
    package static let needsCapture = "The weekly review needs screen capture. Turn it on in Settings to count where your time goes."

    private let store: ReviewStore
    private let tasks: TaskStore?
    private let ledger: () -> TimeLedger?
    private let captureEnabled: () -> Bool
    private let now: () -> Date
    private let calendar: () -> Calendar

    package init(store: ReviewStore, tasks: TaskStore?, ledger: @escaping () -> TimeLedger?, captureEnabled: @escaping () -> Bool,
                 now: @escaping () -> Date = Date.init, calendar: @escaping () -> Calendar = { Calendar.current }) {
        self.store = store
        self.tasks = tasks
        self.ledger = ledger
        self.captureEnabled = captureEnabled
        self.now = now
        self.calendar = calendar
    }

    // MARK: The automation

    /// Read-only tools by name. Nothing here changes a file, a task, an automation, an agent or a chat, and nothing sends.
    package static let readOnlyTools: [String] = [
        "time_report", "screen_window", "screen_search", "memory_search", "memory_get", "inbox_list", "inbox_get",
        "automations_list", "automations_get", "automations_history", "status_overview", "status_sessions", "status_alerts",
    ]

    /// The built-in tools that write, run commands, reach the network or start another agent.
    package static let blockedBuiltIns = ["Bash", "Edit", "Write", "MultiEdit", "NotebookEdit", "WebFetch", "WebSearch", "Task", "Agent"]

    /// Agents name an MCP tool `mcp__ironpet__<tool>` or send the bare name. Both forms are listed.
    package static func forms(_ tool: String) -> [String] { [tool, "mcp__ironpet__" + tool] }

    package static var allowedTools: [String] { readOnlyTools.flatMap(forms) }

    /// Every ironpet MCP tool outside the read-only list, computed from the endpoint so a tool added later is denied until someone
    /// lists it, and the built-in writers.
    package static var disallowedTools: [String] {
        let all = MCPEndpoint.tools.compactMap { $0["name"] as? String }
        return blockedBuiltIns + all.filter { !readOnlyTools.contains($0) }.flatMap(forms)
    }

    /// True for the run that must never ask the user for a permission: an unlisted request is refused.
    package nonisolated static func refusesUnlisted(_ automation: Automation) -> Bool { automation.id == ReviewAPI.automationID }

    package static let weekdayNames = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]

    package static func automation(_ config: Config.Review, captureOn: Bool) -> Automation {
        let time = String(format: "%02d:%02d", config.hour, config.minute)
        return Automation(id: ReviewAPI.automationID, name: name, enabled: config.enabled && captureOn,
                          trigger: .init(type: "daily", times: [time], weekdays: [weekdayNames[min(7, max(1, config.weekday)) - 1]], catchUpMinutes: 360),
                          action: .init(type: "prompt", prompt: "Now: {{now}}\n\n{{prompt.\(promptID)}}", session: "own", report: "chat",
                                        allowedTools: allowedTools, disallowedTools: disallowedTools),
                          presentation: .init(symbol: "chart.bar.xaxis"), createdBy: "user",
                          note: "Once a week: where your active time went and which routines cost the most. Reads the time ledger and screen captures, changes nothing. Its prompt is in Settings → Prompts.")
    }

    /// Adds the review to the automations or brings it in line with Settings: the day and time, and on only while the review is on and
    /// screen capture is. The prompt, agent and model stay as the user left them.
    @discardableResult
    package static func sync(_ store: AutomationStore, config: Config.Review, captureOn: Bool) -> Bool {
        let wanted = automation(config, captureOn: captureOn)
        var list = store.automations
        if let index = list.firstIndex(where: { $0.id == wanted.id }) {
            var current = list[index]
            current.enabled = wanted.enabled
            current.trigger = wanted.trigger
            current.action.allowedTools = wanted.action.allowedTools
            current.action.disallowedTools = wanted.action.disallowedTools
            current.action.session = wanted.action.session
            current.action.report = wanted.action.report
            guard current != list[index] else { return false }
            list[index] = current
        } else {
            list.append(wanted)
        }
        guard AutomationValidator.validate(list).isEmpty else { return false }
        // Settings decide the change, so it is the user's.
        return (try? store.replace(list, agent: nil)) != nil
    }

    // MARK: Gate

    /// Why the review cannot run now, for Settings, or nil.
    package var unavailableReason: String? {
        if !captureEnabled() { return Self.needsCapture }
        guard let ledger = ledger() else { return Self.needsCapture }
        let end = now()
        if ledger.report(since: end.addingTimeInterval(-7 * 86_400), until: end, groupBy: .app).totalSeconds < 60 {
            return "No active time has been counted in the last 7 days yet."
        }
        return nil
    }

    /// Runs the review only on data. Capture off posts one note to the chat, once, and an empty ledger posts nothing.
    package func gate() -> AutomationRunGate {
        guard let reason = unavailableReason else {
            store.clearFlag(Self.captureNoteFlag)
            return .run
        }
        guard reason == Self.needsCapture else { return .skip(reason: reason, note: nil) }
        let first = !store.flag(Self.captureNoteFlag)
        store.setFlag(Self.captureNoteFlag, at: now())
        return .skip(reason: "skipped: screen capture is off", note: first ? Self.needsCapture : nil)
    }

    // MARK: Answer

    /// The Monday that starts the week of `date`, and its id.
    package func week(of date: Date) -> (start: Date, id: String) {
        var calendar = calendar()
        calendar.firstWeekday = 2
        let start = calendar.dateInterval(of: .weekOfYear, for: date)?.start ?? calendar.startOfDay(for: date)
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return (start, formatter.string(from: start))
    }

    /// Keeps the report, files one inbox item per routine that has not been dismissed, and returns the text for the chat: the report
    /// without its routines block.
    package func process(_ answer: String) -> String {
        let report = ReviewReport.parse(answer)
        let at = now()
        let (start, id) = week(of: at)
        var measured: (this: Int, last: Int)?
        if let ledger = ledger() {
            let this = ledger.report(since: start, until: at, groupBy: .app).totalSeconds
            let last = ledger.report(since: start.addingTimeInterval(-7 * 86_400), until: start, groupBy: .app).totalSeconds
            measured = (Int((this / 60).rounded()), Int((last / 60).rounded()))
        }
        var routines = report.routines
        var filed = 0
        for index in routines.indices {
            let routine = routines[index]
            guard let item = file(routine, week: id) else { continue }
            routines[index].suggestionID = item
            filed += 1
        }
        let previous = measured.map { $0.last > 0 ? $0.last : nil } ?? report.previousMinutes
        store.save(WeeklyReviewRecord(id: id, weekStart: start, postedAt: at, activeMinutes: measured?.this ?? report.activeMinutes ?? 0,
                                      previousMinutes: previous ?? report.previousMinutes, report: report.message, routines: routines))
        let tail = filed > 0 ? "\n\n\(filed == 1 ? "One suggestion is" : "\(filed) suggestions are") in your inbox with \"Automate this\"." : ""
        return report.message + tail
    }

    /// Files a routine in the inbox. Returns the item id, or nil when it was left out because the user dismissed it and the time on it
    /// has not grown, or the inbox refused it.
    private func file(_ routine: ReviewRoutine, week: String) -> String? {
        guard let tasks else { return nil }
        var key = routine.key
        if let earlier = store.filed(routine.key) {
            let open = earlier.item.map { id in tasks.suggestions.contains { $0.id == id } } ?? false
            if !open {
                store.markDismissed(routine.key)
                // Dismissed or done. It comes back only when more time went into it than when the user last saw it.
                guard routine.minutes > earlier.minutes else { return nil }
                key = routine.key + "@" + week
            }
        }
        let notes = ["Measured: \(Self.duration(routine.minutes)) this week.", "Seen:\n" + routine.evidence.map { "- " + $0 }.joined(separator: "\n"),
                     routine.why.isEmpty ? nil : "Why it is slow: " + routine.why, routine.improvement.isEmpty ? nil : "Try: " + routine.improvement]
            .compactMap { $0 }.joined(separator: "\n\n")
        let draft = TaskSuggestion.Draft(key: key, title: routine.title, notes: String(notes.prefix(2_000)))
        let filing = tasks.file([draft], automation: ReviewAPI.automationID, name: Self.name).first
        guard let item = filing?.item, filing?.change.keepsItem == true else { return nil }
        store.markFiled(key: routine.key, title: routine.title, minutes: routine.minutes, item: item.id, week: week)
        return item.id
    }

    package static func duration(_ minutes: Int) -> String {
        minutes >= 60 ? "\(minutes / 60) h \(minutes % 60) m" : "\(minutes) m"
    }
}
