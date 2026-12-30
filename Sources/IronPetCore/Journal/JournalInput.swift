import Foundation

/// A meeting that took place in the day.
package struct JournalMeeting: Equatable {
    package init(id: String, start: Date, title: String?, summary: String) {
        self.id = id
        self.start = start
        self.title = title
        self.summary = summary
    }

    package var id: String
    package var start: Date
    package var title: String?
    /// The summary's text, or the start of the transcript when there is no summary yet.
    package var summary: String
}

/// A task the user added or finished in the day.
package struct JournalTaskLine: Equatable {
    package init(title: String, at: Date, detail: String = "") {
        self.title = title
        self.at = at
        self.detail = detail
    }

    package var title: String
    package var at: Date
    package var detail: String
}

package struct JournalChatLine: Equatable {
    package init(at: Date, text: String) {
        self.at = at
        self.text = text
    }

    package var at: Date
    package var text: String
}

/// Where the journal reads from. Each closure returns what one day holds, so the job never touches a store and a test hands it
/// plain values. Every source is local.
package struct JournalSources {
    package init(captures: @escaping (DateInterval) -> [StoredCapture] = { _ in [] },
                 captureEnabled: @escaping () -> Bool = { false },
                 excludedApps: @escaping () -> [String] = { [] },
                 meetings: @escaping (DateInterval) -> [JournalMeeting] = { _ in [] },
                 events: @escaping (DateInterval) -> [ActivityEvent] = { _ in [] },
                 resolvedTasks: @escaping (DateInterval) -> [JournalTaskLine] = { _ in [] },
                 chat: @escaping (DateInterval) -> [JournalChatLine] = { _ in [] },
                 ledger: @escaping (DateInterval) -> [JournalTime] = { _ in [] }) {
        self.captures = captures
        self.captureEnabled = captureEnabled
        self.excludedApps = excludedApps
        self.meetings = meetings
        self.events = events
        self.resolvedTasks = resolvedTasks
        self.chat = chat
        self.ledger = ledger
    }

    /// The stored captures of the window, oldest first. They were screened when they were taken; the journal screens them again.
    package var captures: (DateInterval) -> [StoredCapture]
    /// Whether screen capture is on now. Off means the entry says that screen activity was not recorded.
    package var captureEnabled: () -> Bool
    /// `screenCapture.excludedApps`, which the journal applies to captures taken before the app was added to the list.
    package var excludedApps: () -> [String]
    package var meetings: (DateInterval) -> [JournalMeeting]
    /// Agent turns that finished, automation bubbles, tasks added and tasks done, from the activity log.
    package var events: (DateInterval) -> [ActivityEvent]
    /// Inbox items an agent or an automation resolved.
    package var resolvedTasks: (DateInterval) -> [JournalTaskLine]
    /// What the user said to IronPet.
    package var chat: (DateInterval) -> [JournalChatLine]
    /// The one place the time ledger plugs in. Time per project for the window, most time first. It returns nothing until #629's
    /// ledger exists; the prompt, the entry and the day view already carry whatever this returns.
    package var ledger: (DateInterval) -> [JournalTime]
}

/// One window the user had open during the day, with the new text its captures stored.
package struct JournalWindow: Equatable {
    package var app: String
    package var bundleId: String
    package var title: String
    package var url: String?
    package var first: Date
    package var last: Date
    package var captures: Int
    package var text: String
    /// The computer the window was on, when it is not the server's own. The prompt says "on <computer>" for it.
    package var device: String?
}

/// Everything one day's entry is written from, already screened.
package struct JournalInput: Equatable {
    package var day: String
    package var screenRecorded: Bool
    package var windows: [JournalWindow] = []
    package var meetings: [JournalMeeting] = []
    package var tasksAdded: [JournalTaskLine] = []
    package var tasksDone: [JournalTaskLine] = []
    package var agentRuns: [ActivityEvent] = []
    package var automations: [ActivityEvent] = []
    package var chat: [JournalChatLine] = []
    package var times: [JournalTime] = []
    package var topApps: [JournalApp] = []
    /// When the newest thing in the input happened. Nil for an empty day.
    package var lastActivity: Date?

    /// How many things happened. A day with none gets no entry.
    package var itemCount: Int {
        windows.reduce(0) { $0 + $1.captures } + meetings.count + tasksAdded.count + tasksDone.count + agentRuns.count + automations.count + chat.count
    }

    package var isEmpty: Bool { itemCount == 0 }
}

/// Screens what the capture store holds with the same rules capture used when it took it (`CapturePrivacy`, `CaptureFloor`), so an
/// app added to the exclude list later also leaves the days before.
package struct JournalPrivacy {
    package init(excludedApps: [String]) {
        privacy = CapturePrivacy()
        privacy.setExcluded(excludedApps)
    }

    private let privacy: CapturePrivacy

    package func allows(_ capture: StoredCapture) -> Bool {
        let app = CaptureApp(bundleId: capture.app, name: capture.appName)
        if privacy.checkApp(app) != nil || privacy.isPrivateWindow(app: app, title: capture.window) { return false }
        if let url = capture.url, !url.isEmpty, CaptureFloor.checkURL(bundleId: capture.app, raw: url) != nil { return false }
        return true
    }
}

package enum JournalBuilder {
    /// The longest text of one window, and of the whole day, that the prompt carries.
    package static let windowTextLimit = 1_200
    package static let totalTextLimit = 24_000
    package static let maxWindows = 60
    package static let chatLineLimit = 300
    package static let maxTopApps = 5

    package static func input(day: String, sources: JournalSources, calendar: Calendar = .current) -> JournalInput? {
        guard let interval = JournalDay.interval(day, calendar: calendar) else { return nil }
        let recorded = sources.captureEnabled()
        var input = JournalInput(day: day, screenRecorded: recorded)
        var last: Date?
        func seen(_ date: Date) { if last.map({ date > $0 }) ?? true { last = date } }

        if recorded {
            let privacy = JournalPrivacy(excludedApps: sources.excludedApps())
            let allowed = sources.captures(interval).filter(privacy.allows)
            input.windows = windows(from: allowed)
            input.topApps = topApps(allowed)
            allowed.forEach { seen($0.at) }
        }
        input.meetings = sources.meetings(interval).sorted { $0.start < $1.start }
        input.meetings.forEach { seen($0.start) }
        for event in sources.events(interval) {
            switch event.kind {
            case .sessionDone, .sessionFailed: input.agentRuns.append(event)
            case .automationBubble: input.automations.append(event)
            case .taskSuggested: input.tasksAdded.append(JournalTaskLine(title: event.title, at: event.at, detail: event.detail))
            case .taskDone: input.tasksDone.append(JournalTaskLine(title: event.title, at: event.at, detail: event.detail))
            default: continue
            }
            seen(event.at)
        }
        let resolved = sources.resolvedTasks(interval)
        resolved.forEach { seen($0.at) }
        input.tasksDone += resolved
        input.chat = sources.chat(interval).sorted { $0.at < $1.at }
        input.chat.forEach { seen($0.at) }
        input.times = sources.ledger(interval)
        input.lastActivity = last
        return input
    }

    /// One row per window, in the order the day first opened them, with the text of its captures trimmed to fit.
    static func windows(from captures: [StoredCapture]) -> [JournalWindow] {
        var order: [String] = [], byKey: [String: JournalWindow] = [:]
        for capture in captures {
            let key = CaptureStore.windowKey(app: capture.app, title: capture.window, url: capture.url, device: capture.device)
            if var window = byKey[key] {
                window.last = capture.at
                window.captures += 1
                if window.text.count < windowTextLimit { window.text += "\n" + capture.text }
                byKey[key] = window
            } else {
                order.append(key)
                byKey[key] = JournalWindow(app: capture.appName, bundleId: capture.app, title: capture.window, url: capture.url,
                                           first: capture.at, last: capture.at, captures: 1, text: capture.text,
                                           device: capture.device.flatMap { $0.isEmpty ? nil : $0 })
            }
        }
        var budget = totalTextLimit
        return order.prefix(maxWindows).compactMap { key in
            guard var window = byKey[key] else { return nil }
            let text = String(window.text.prefix(min(windowTextLimit, max(0, budget))))
            budget -= text.count
            window.text = text
            return window
        }
    }

    static func topApps(_ captures: [StoredCapture]) -> [JournalApp] {
        var counts: [String: (name: String, count: Int)] = [:]
        for capture in captures { counts[capture.app, default: (capture.appName, 0)].count += 1 }
        return counts.sorted { ($0.value.count, $1.key) > ($1.value.count, $0.key) }
            .prefix(maxTopApps).map { JournalApp(bundleId: $0.key, name: $0.value.name) }
    }
}
