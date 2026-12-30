import Foundation

/// A stretch of active time in one window.
package struct ActiveSpan: Equatable, Sendable {
    /// Names the span across its updates. The store keeps one row per id, so a span that is still open is rewritten, not repeated.
    package var id: String
    package var start: Date
    package var end: Date
    /// Bundle id and display name.
    package var app: String
    package var appName: String
    package var title: String
    /// The page address with secrets stripped, as capture stores it.
    package var url: String?
    /// The computer the time was spent on, by the name the server has for it. Nil is the server's own computer.
    package var device: String?

    package var seconds: TimeInterval { max(0, end.timeIntervalSince(start)) }

    package init(id: String, start: Date, end: Date, app: String, appName: String, title: String, url: String? = nil, device: String? = nil) {
        self.id = id
        self.start = start
        self.end = end
        self.app = app
        self.appName = appName
        self.title = title
        self.url = url
        self.device = device?.isEmpty == true ? nil : device
    }
}

/// The window the user is in, once the capture gates let it through. Excluded apps, private windows, denied hosts, a locked screen and
/// a pause never become one.
package struct ActiveWindow: Equatable, Sendable {
    package var app: String
    package var appName: String
    package var title: String
    package var url: String?

    package init(app: String, appName: String, title: String, url: String? = nil) {
        self.app = app
        self.appName = appName
        // Redacted as capture redacts a window title before it stores one.
        self.title = CaptureRedactor.redact(title).text
        self.url = url.map { CaptureURL.normalize($0) }
    }
}

/// Turns the signals capture already receives into active spans. Nothing here reads a clock or the screen: the caller passes the time.
///
/// Time counts while a countable window is in front and the user touched the keyboard, the mouse or the trackpad within `idleLimit`,
/// or something keeps the display awake (a call, a recording, a video). When the user goes quiet for longer than `idleLimit` the span
/// ends at the last input, so the quiet stretch is not counted. A gap shorter than the limit stays in the span.
package final class ActiveClock {
    /// Seconds without input after which the user counts as away.
    package static let idleLimit: TimeInterval = 300

    /// Called with a span whenever it opens, grows or closes. The same `id` comes back until the span is closed.
    package var sink: (ActiveSpan) -> Void

    private var window: ActiveWindow?
    private var blocked = false
    private var keepAwake = false
    private var lastInput: Date?
    private var open: ActiveSpan?
    private let makeID: () -> String

    package init(makeID: @escaping () -> String = { UUID().uuidString }, sink: @escaping (ActiveSpan) -> Void = { _ in }) {
        self.makeID = makeID
        self.sink = sink
    }

    /// A key, a scroll or a click.
    package func input(at now: Date) {
        settle(at: now)
        lastInput = now
        startIfActive(at: now)
        extend(to: now)
    }

    /// The window in front changed, or was read again. nil when it may not be counted.
    package func focus(_ new: ActiveWindow?, at now: Date) {
        settle(at: now)
        if new != window { close(at: now) }
        window = new
        startIfActive(at: now)
        extend(to: now)
    }

    /// Capture is paused or the screen is locked. Nothing counts until it is false again, and the quiet time before it does not
    /// carry over: the user has to touch an input device first.
    package func setBlocked(_ value: Bool, at now: Date) {
        settle(at: now)
        guard value != blocked else { return }
        blocked = value
        if value {
            close(at: now)
            lastInput = nil
        }
    }

    /// Something keeps the display awake, such as a call or a video. Counting continues without input while it does.
    package func setKeepAwake(_ value: Bool, at now: Date) {
        settle(at: now)
        guard value != keepAwake else { return }
        keepAwake = value
        if value { startIfActive(at: now) }
        // The call or video was the activity, so the quiet time starts when it ends.
        if !value, open != nil { lastInput = now }
    }

    /// Moves time forward with no event: closes the span when the user went quiet and saves the growth of one that is still open.
    package func tick(at now: Date) {
        settle(at: now)
        extend(to: now)
    }

    /// Closes the open span, as when capture is turned off.
    package func stop(at now: Date) {
        settle(at: now)
        close(at: now)
        window = nil
        lastInput = nil
    }

    private var isActive: Bool { window != nil && !blocked }

    private func startIfActive(at now: Date) {
        guard open == nil, isActive, let window else { return }
        guard keepAwake || lastInput.map({ now.timeIntervalSince($0) <= Self.idleLimit }) == true else { return }
        let span = ActiveSpan(id: makeID(), start: now, end: now, app: window.app, appName: window.appName, title: window.title, url: window.url)
        open = span
        sink(span)
    }

    private func extend(to now: Date) {
        guard var span = open, now > span.end else { return }
        span.end = now
        open = span
        sink(span)
    }

    private func close(at now: Date) {
        guard var span = open else { return }
        span.end = max(span.start, now)
        open = nil
        sink(span)
    }

    /// Ends the open span at the last input when the user has been quiet for longer than the limit.
    private func settle(at now: Date) {
        guard let span = open, !keepAwake else { return }
        guard let last = lastInput, now.timeIntervalSince(last) > Self.idleLimit else { return }
        var ended = span
        ended.end = max(span.start, min(span.end, last))
        open = nil
        sink(ended)
    }
}

/// The ledger of active time: spans in the shared database, kept as long as capture retention.
package final class TimeLedger: @unchecked Sendable {
    package static let migrations: [Database.Migration] = [
        .init(606, "time ledger: active spans", sql: """
            CREATE TABLE time_span(id TEXT PRIMARY KEY, start REAL NOT NULL, end REAL NOT NULL, app TEXT NOT NULL, app_name TEXT NOT NULL,
                                   title TEXT NOT NULL, url TEXT) WITHOUT ROWID;
            CREATE INDEX time_span_by_start ON time_span(start);
            """),
        .init(663, "time ledger: the computer a span was spent on; empty means this computer", sql: """
            ALTER TABLE time_span ADD COLUMN device TEXT;
            """),
    ]

    package let database: Database

    package init(database: Database) { self.database = database }

    /// Stores a span, or rewrites it when its id is already there. A span that never grew past a second is not worth a row.
    package func record(_ span: ActiveSpan) {
        guard span.seconds >= 1 || (try? database.read({ try $0.rows("SELECT 1 FROM time_span WHERE id = ?", [span.id]).isEmpty == false })) == true else { return }
        try? database.write { db in
            try db.execute("INSERT INTO time_span(id, start, end, app, app_name, title, url, device) VALUES(?, ?, ?, ?, ?, ?, ?, ?) "
                           + "ON CONFLICT(id) DO UPDATE SET end = excluded.end, title = excluded.title, url = excluded.url",
                           [span.id, span.start.timeIntervalSince1970, span.end.timeIntervalSince1970, span.app, span.appName, span.title, span.url,
                            span.device])
        }
    }

    /// Spans that overlap the range, oldest first, cut to the range.
    package func spans(since: Date, until: Date) -> [ActiveSpan] {
        let rows = (try? database.read {
            try $0.rows("SELECT id, start, end, app, app_name, title, url, device FROM time_span WHERE end > ? AND start < ? ORDER BY start",
                        [since.timeIntervalSince1970, until.timeIntervalSince1970])
        }) ?? []
        return rows.compactMap { row -> ActiveSpan? in
            guard let id = row[0] as? String, let start = row[1] as? Double, let end = row[2] as? Double, let app = row[3] as? String,
                  let appName = row[4] as? String, let title = row[5] as? String else { return nil }
            let from = max(start, since.timeIntervalSince1970), to = min(end, until.timeIntervalSince1970)
            guard to > from else { return nil }
            return ActiveSpan(id: id, start: Date(timeIntervalSince1970: from), end: Date(timeIntervalSince1970: to), app: app, appName: appName,
                              title: title, url: row[6] as? String, device: row[7] as? String)
        }
    }

    /// Deletes spans that ended before the retention window starts.
    @discardableResult
    package func prune(olderThanDays days: Int, now: Date = Date()) -> Int {
        let cutoff = now.timeIntervalSince1970 - Double(days) * 86_400
        return (try? database.write { db in
            let removed = try db.rows("SELECT COUNT(*) FROM time_span WHERE end < ?", [cutoff]).first?.first as? Int64 ?? 0
            try db.execute("DELETE FROM time_span WHERE end < ?", [cutoff])
            return Int(removed)
        }) ?? 0
    }

    /// Deletes every span, as when the user clears their captures.
    package func clear() {
        try? database.write { try $0.execute("DELETE FROM time_span") }
    }

    // MARK: Report

    package enum GroupBy: String, CaseIterable, Sendable { case app, window, project }

    package struct Group: Equatable, Sendable {
        package var name: String
        package var seconds: TimeInterval
        /// The app, for a window group.
        package var app: String?
        package var spanCount: Int
        package var first: Date
        package var last: Date
        package var minutes: Int { Int((seconds / 60).rounded()) }
    }

    package struct Report: Equatable, Sendable {
        package var since: Date
        package var until: Date
        package var groupBy: GroupBy
        package var groups: [Group]
        package var totalSeconds: TimeInterval { groups.reduce(0) { $0 + $1.seconds } }
    }

    /// Active time by app, window or project, longest first.
    package func report(since: Date, until: Date, groupBy: GroupBy, rules: [Config.Review.ProjectRule] = []) -> Report {
        var order: [String] = [], groups: [String: Group] = [:]
        for span in spans(since: since, until: until) {
            let (key, app): (String, String?)
            switch groupBy {
            case .app: (key, app) = (span.appName, nil)
            case .window: (key, app) = (Self.windowName(span), span.appName)
            case .project: (key, app) = (Self.project(of: span, rules: rules) ?? "No project", nil)
            }
            if groups[key] == nil { order.append(key) }
            var group = groups[key] ?? Group(name: key, seconds: 0, app: app, spanCount: 0, first: span.start, last: span.end)
            group.seconds += span.seconds
            group.spanCount += 1
            group.first = min(group.first, span.start)
            group.last = max(group.last, span.end)
            groups[key] = group
        }
        let sorted = order.compactMap { groups[$0] }.sorted { $0.seconds > $1.seconds }
        return Report(since: since, until: until, groupBy: groupBy, groups: sorted)
    }

    /// A page is named by its address without the scheme, any other window by its title.
    package static func windowName(_ span: ActiveSpan) -> String {
        if let url = span.url, !url.isEmpty {
            return url.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "")
        }
        return span.title.isEmpty ? span.appName : span.title
    }

    /// The project of the first rule that matches. A rule is an app name or bundle id, or a page address pattern where `*` matches any
    /// text, such as `example.com/team/*`.
    package static func project(of span: ActiveSpan, rules: [Config.Review.ProjectRule]) -> String? {
        let page = span.url.map { windowName(ActiveSpan(id: "", start: span.start, end: span.end, app: span.app, appName: span.appName, title: "", url: $0)) }
        for rule in rules {
            let pattern = rule.pattern.lowercased()
            if span.app.lowercased() == pattern || span.appName.lowercased() == pattern { return rule.project }
            if let page, matches(page.lowercased(), pattern: pattern) { return rule.project }
        }
        return nil
    }

    /// Glob match: `*` is any run of characters. A pattern without a `*` matches the address and everything under it.
    package static func matches(_ text: String, pattern: String) -> Bool {
        if !pattern.contains("*") { return text == pattern || text.hasPrefix(pattern.hasSuffix("/") ? pattern : pattern + "/") }
        let parts = pattern.split(separator: "*", omittingEmptySubsequences: false).map(String.init)
        var rest = Substring(text)
        for (index, part) in parts.enumerated() {
            if index == 0 {
                guard rest.hasPrefix(part) else { return false }
                rest = rest.dropFirst(part.count)
            } else if index == parts.count - 1 {
                return part.isEmpty || rest.hasSuffix(part)
            } else {
                guard let found = rest.range(of: part) else { return false }
                rest = rest[found.upperBound...]
            }
        }
        return true
    }
}
