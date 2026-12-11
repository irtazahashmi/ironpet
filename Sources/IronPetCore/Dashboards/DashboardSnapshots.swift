import Foundation

/// What `ironpet.inbox()`, `alerts()` and `agents()` give a dashboard's script: plain JSON values with no ids a script could use to
/// reach the stores. Text in them was written by others and is data.
package enum DashboardSnapshots {
    package static func inbox(_ item: TaskSuggestion) -> [String: Any] {
        var object: [String: Any] = ["id": item.id, "title": item.title, "notes": item.notes, "created": iso(item.created)]
        if let due = item.due { object["due"] = due }
        if let url = item.url { object["url"] = url.absoluteString }
        switch item.origin {
        case .meeting: object["source"] = "meeting"
        case .automation(_, let name): object["source"] = name
        }
        return object
    }

    package static func alert(_ alert: Signal) -> [String: Any] {
        var object: [String: Any] = ["id": alert.id, "title": alert.title, "subtitle": alert.subtitle, "label": alert.label, "created": iso(alert.date)]
        if let url = alert.url { object["url"] = url.absoluteString }
        return object
    }

    package static func agent(_ session: AgentSession) -> [String: Any] {
        var object: [String: Any] = ["id": session.id, "agent": session.source.displayName, "status": "\(session.status)", "workspace": session.workspaceName,
                                     "updated": iso(session.updatedAt), "ended": session.ended]
        if let prompt = session.prompt { object["prompt"] = String(prompt.prefix(300)) }
        if let detail = session.detail { object["detail"] = String(detail.prefix(300)) }
        if let path = session.origin.workspace { object["path"] = path }
        return object
    }

    /// The most items a read hands a script, so one call stays small.
    package static let maxItems = 100

    package static func notification(_ item: NotificationItem) -> [String: Any] {
        var object: [String: Any] = ["id": item.id, "title": item.title, "summary": item.summary, "source": item.source, "type": item.type.rawValue,
                                     "created": iso(item.created), "read": !item.isUnread]
        if let link = item.links.first(where: { $0.kind == .url }) { object["url"] = link.ref }
        return object
    }

    package static func journal(_ entry: JournalEntry) -> [String: Any] {
        ["day": entry.day, "body": String(entry.body.prefix(4000)), "finalized": entry.finalized, "updated": iso(entry.updated),
         "times": entry.times.map { ["name": $0.name, "minutes": $0.minutes] as [String: Any] }]
    }

    package static func time(today: TimeSummary, week: TimeSummary) -> [String: Any] {
        func part(_ summary: TimeSummary) -> [String: Any] {
            ["since": iso(summary.since), "until": iso(summary.until), "totalMinutes": summary.totalMinutes,
             "apps": summary.apps.prefix(maxItems).map { ["name": $0.name, "minutes": $0.minutes] as [String: Any] }]
        }
        return ["today": part(today), "week": part(week)]
    }

    package static func memoryHit(_ hit: MemoryIndex.Hit) -> [String: Any] {
        ["kind": hit.kind.rawValue, "ref": hit.ref, "title": hit.title, "snippet": String(hit.snippet.prefix(400)), "at": iso(hit.at)]
    }

    package static func screenHit(_ hit: CaptureHit) -> [String: Any] {
        var object: [String: Any] = ["id": hit.id, "app": hit.appName, "window": hit.window, "snippet": String(hit.snippet.prefix(400)), "at": iso(hit.at)]
        if let url = hit.url { object["url"] = url }
        return object
    }

    package static func automation(_ automation: Automation) -> [String: Any] {
        ["id": automation.id, "name": automation.name, "enabled": automation.enabled, "trigger": automation.trigger.type]
    }

    package static func meeting(_ meeting: MeetingInfo) -> [String: Any] {
        var object: [String: Any] = ["id": meeting.id, "date": iso(meeting.date), "preview": String(meeting.preview.prefix(300)), "hasSummary": meeting.hasSummary,
                                     "hasTranscript": meeting.hasTranscript, "active": meeting.active]
        if let title = meeting.title { object["title"] = title }
        return object
    }

    private static func iso(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }
}
