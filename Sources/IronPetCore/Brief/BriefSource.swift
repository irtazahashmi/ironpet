import Foundation

/// Gathers a brief's input from the app's stores and `~/.ironpet/meetings`, and builds it.
@MainActor
package final class BriefSource {
    private let sessions: SessionStore
    private let signals: SignalStore
    private let meetingsRoot: URL
    /// What happened today: the activity log. Without it (no database yet, previews) the recap's agent turns come from the
    /// sessions still in the store.
    package var activity: BriefActivitySource?
    package var now: () -> Date = Date.init
    package var calendar: Calendar = .autoupdatingCurrent
    /// Each summary's open action items, keyed by folder, kept until the file changes.
    private var summaries: [String: (modified: Date, items: [String])] = [:]

    package init(sessions: SessionStore, signals: SignalStore, meetingsRoot: URL = Paths.meetings,
         activity: BriefActivitySource? = nil) {
        self.sessions = sessions
        self.signals = signals
        self.meetingsRoot = meetingsRoot
        self.activity = activity
        forwarding = [
            sessions.changes.observe { [weak self] in self?.changes.send() },
            signals.changes.observe { [weak self] in self?.changes.send() },
        ]
    }

    /// Fires when anything the brief reads may have changed, before it changes.
    package let changes = ChangeSignal()
    private var forwarding: [ChangeToken] = []

    /// `weekdays` are the brief trigger's, so Monday's brief reaches back to Friday's meetings. `day` is the recap's day,
    /// today when nil.
    package func build(_ kind: Brief.Kind, weekdays: [String]? = nil, day: Date? = nil) -> Brief {
        let now = now()
        let since = BriefBuilder.meetingsSince(weekdays: weekdays, now: now, calendar: calendar)
        let today = DateInterval(start: min(calendar.startOfDay(for: day ?? now), now), end: now)
        let live = Array(sessions.sessions.values)
        let input = BriefInput(now: now, calendar: calendar, day: day, sessions: live, alerts: signals.signals,
                               meetings: meetings(since: min(since, today.start), until: now),
                               activity: activity?.briefActivity(in: today) ?? Self.finishedSessions(live, in: today))
        return BriefBuilder.build(kind, input, meetingsSince: since)
    }

    /// The done and failed sessions the store still holds, as recap activity. Turns that ended earlier and were dismissed
    /// are missing; the activity log keeps those.
    package nonisolated static func finishedSessions(_ sessions: [AgentSession], in window: DateInterval) -> [BriefActivity] {
        sessions.filter { ($0.status == .done || $0.status == .failed) && window.contains($0.updatedAt) }.map { s in
            BriefActivity(kind: s.status == .failed ? .sessionFailed : .sessionDone, at: s.updatedAt, ref: s.id,
                          title: s.workspaceName, detail: s.summary, agent: s.source.displayName,
                          workspace: s.origin.workspace, bundleID: s.origin.ownerBundleID)
        }
    }

    private func meetings(since: Date, until: Date) -> [BriefMeeting] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: meetingsRoot, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { folder -> BriefMeeting? in
            guard let date = MeetingLibrary.date(folderName: folder.lastPathComponent), date >= since, date <= until,
                  let record = MeetingLibrary.record(folder) else { return nil }
            return BriefMeeting(id: record.id, date: date, preview: record.preview,
                                openItems: record.hasSummary ? openItems(record) : [])
        }
    }

    private func openItems(_ record: MeetingRecord) -> [String] {
        let modified = (try? record.summaryURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        if let cached = summaries[record.id], cached.modified == modified { return cached.items }
        let text = (try? String(contentsOf: record.summaryURL, encoding: .utf8)) ?? ""
        let items = ActionItems.openItems(text).map(\.title)
        summaries[record.id] = (modified, items)
        return items
    }
}

/// The recap's turns and resolved alerts, from the shared activity log, which outlives the sessions in memory and a restart.
extension ActivityLog: BriefActivitySource {
    package func briefActivity(in window: DateInterval) -> [BriefActivity] {
        events(in: window, kinds: [.sessionDone, .sessionFailed, .alertResolved]).compactMap(BriefActivity.init)
    }
}

extension BriefActivity {
    package init?(_ event: ActivityEvent) {
        typealias Session = ActivityEvent.SessionKey
        switch event.kind {
        case .sessionDone, .sessionFailed:
            let agent = event.extra[Session.agent]
            self.init(kind: event.kind == .sessionFailed ? .sessionFailed : .sessionDone, at: event.at, ref: event.ref,
                      title: event.title, detail: event.detail.isEmpty ? nil : event.detail,
                      agent: agent.map { AgentSource(rawValue: $0)?.displayName ?? $0 },
                      workspace: event.extra[Session.workspace], bundleID: event.extra[Session.app], iterm: event.extra[Session.iterm])
        case .alertResolved:
            self.init(kind: .alertResolved, at: event.at, ref: event.ref, title: event.title,
                      detail: event.extra[ActivityEvent.AlertKey.label], agent: nil, workspace: nil, bundleID: nil)
        default:
            return nil
        }
    }
}
