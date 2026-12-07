import Foundation

/// How a reply hotkey run ended.
package enum ReplyRunOutcome: String, Codable, Sendable {
    /// A draft was put in the field, or copied when the field would not take it.
    case written
    /// The agent answered `NO_REPLY`.
    case noReply = "no_reply"
    /// The agent failed, returned nothing usable, or the field changed before the draft could land.
    case error
}

/// One reply hotkey run, as the controller hands it to capture: what was sent to the agent and what came back.
package struct ReplyRun: Equatable, Sendable {
    package init(app: CaptureApp, title: String?, url: String? = nil, prompt: String, answer: String?, draft: String? = nil,
                 outcome: ReplyRunOutcome, detail: String? = nil) {
        self.app = app
        self.title = title
        self.url = url
        self.prompt = prompt
        self.answer = answer
        self.draft = draft
        self.outcome = outcome
        self.detail = detail
    }

    package var app: CaptureApp
    package var title: String?
    package var url: String?
    /// The full prompt the agent got.
    package var prompt: String
    /// The agent's raw answer. Nil when the agent failed.
    package var answer: String?
    /// The text that went into the field, after cleaning. Nil unless the outcome is `written`.
    package var draft: String?
    package var outcome: ReplyRunOutcome
    /// Why the run ended in `error`.
    package var detail: String?
}

/// A kept run, redacted as capture stores it.
package struct StoredReplyRun: Equatable, Identifiable, Sendable {
    package init(id: Int64, app: String, appName: String, title: String, at: Date, prompt: String, answer: String?, draft: String?,
                 outcome: ReplyRunOutcome, detail: String?) {
        self.id = id
        self.app = app
        self.appName = appName
        self.title = title
        self.at = at
        self.prompt = prompt
        self.answer = answer
        self.draft = draft
        self.outcome = outcome
        self.detail = detail
    }

    package var id: Int64
    package var app: String
    package var appName: String
    package var title: String
    package var at: Date
    package var prompt: String
    package var answer: String?
    package var draft: String?
    package var outcome: ReplyRunOutcome
    package var detail: String?
}

/// The latest reply hotkey runs, kept in the capture database so a wrong draft can be checked. They follow capture's privacy rules:
/// kept only with screen capture on, redacted as capture redacts, and deleted by retention and "Delete all".
extension CaptureStore {
    /// How many runs are kept. A newer run pushes the oldest out.
    package static let maxReplyRuns = 50

    /// Keeps `run` when screen capture is on and the app and window pass capture's privacy checks. Returns whether it was kept.
    @discardableResult
    package func keepReplyRun(_ run: ReplyRun, captureEnabled: Bool, privacy: CapturePrivacy, now: Date = Date()) -> Bool {
        guard captureEnabled, privacy.checkApp(run.app, now: now) == nil, !privacy.isPrivateWindow(app: run.app, title: run.title) else { return false }
        // The address check capture applies to a read: a denied host or an unsafe address is skipped, and so is a browser run with no address.
        if let url = run.url {
            guard CaptureFloor.checkURL(bundleId: run.app.bundleId, raw: url) == nil else { return false }
        } else if CaptureFloor.isBrowser(run.app.bundleId) {
            return false
        }
        recordReplyRun(run, now: now)
        return true
    }

    /// Stores a run with every text redacted and filtered as capture does on write, then drops all but the latest `maxReplyRuns`.
    package func recordReplyRun(_ run: ReplyRun, now: Date = Date()) {
        let app = run.app.bundleId
        func clean(_ text: String) -> String { filter.filterOnWrite(CaptureRedactor.redact(text).text, app: app) }
        try? database.write { db in
            try db.execute("""
                INSERT INTO capture_reply_run(app, app_name, title, at, prompt, answer, draft, outcome, detail) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [app, run.app.name, CaptureRedactor.redact(run.title ?? "").text, now.timeIntervalSince1970, clean(run.prompt),
                      run.answer.map(clean), run.draft.map(clean), run.outcome.rawValue, run.detail.map { CaptureRedactor.redact($0).text }])
            try db.execute("""
                DELETE FROM capture_reply_run WHERE id NOT IN (SELECT id FROM capture_reply_run ORDER BY id DESC LIMIT ?)
                """, [Int64(Self.maxReplyRuns)])
        }
    }

    /// The kept runs, newest first.
    package func replyRuns(limit: Int = maxReplyRuns) -> [StoredReplyRun] {
        let rows = (try? database.read { db in
            try db.rows("""
                SELECT id, app, app_name, title, at, prompt, answer, draft, outcome, detail FROM capture_reply_run ORDER BY id DESC LIMIT ?
                """, [Int64(limit)])
        }) ?? []
        return rows.compactMap { row in
            guard let id = row[0] as? Int64, let outcome = ReplyRunOutcome(rawValue: row[8] as? String ?? "") else { return nil }
            let app = row[1] as? String ?? ""
            func text(_ value: Database.Value) -> String? { (value as? String).map { filter.filterOnRead($0, app: app) } }
            return StoredReplyRun(id: id, app: app, appName: row[2] as? String ?? app, title: row[3] as? String ?? "",
                                  at: Date(timeIntervalSince1970: row[4] as? Double ?? 0), prompt: text(row[5]) ?? "", answer: text(row[6]),
                                  draft: text(row[7]), outcome: outcome, detail: row[9] as? String)
        }
    }
}
