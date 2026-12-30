import Foundation

/// A draft the reply hotkey wrote into a field, as the controller hands it to capture.
package struct WrittenReplyDraft: Equatable, Sendable {
    package init(app: CaptureApp, title: String?, url: String?, text: String, device: String? = nil) {
        self.device = device
        self.app = app
        self.title = title
        self.url = url
        self.text = text
    }

    package var app: CaptureApp
    package var title: String?
    package var url: String?
    package var text: String
    /// The computer the draft was written on, by the name capture stores for it. Nil for the computer the store is on.
    package var device: String?
}

/// A draft IronPet wrote and the different text the user sent from the same window. Both texts are redacted as capture stores them.
package struct ReplyDraftEdit: Equatable, Sendable {
    package init(scope: WritingRuleScope, app: CaptureApp, title: String, url: String?, draft: String, sent: String, at: Date) {
        self.scope = scope
        self.app = app
        self.title = title
        self.url = url
        self.draft = draft
        self.sent = sent
        self.at = at
    }

    package var scope: WritingRuleScope
    package var app: CaptureApp
    package var title: String
    package var url: String?
    package var draft: String
    package var sent: String
    /// When capture saw the message sent.
    package var at: Date

    /// The pair as a sent message, for `ReplyVoice.isAllowed`.
    package var asSent: SentMessage { SentMessage(text: sent, app: app, title: title, url: url, windowId: 0, at: at) }
}

/// The drafts the reply hotkey wrote, kept in the capture database so that capture can pair each one with the message the user sent.
/// A row waits until capture marks a message in the same window sent. When the sent text differs from the draft the row keeps it,
/// otherwise the row goes. Retention and "Delete all" cover these rows as they cover the rest of capture.
extension CaptureStore {
    /// A message sent more than this long after the draft was written is not the same draft any more.
    package static let replyDraftPairWindow: TimeInterval = 30 * 60

    /// Records a draft the reply hotkey wrote. The text, title and address are redacted and filtered as capture does on write. An
    /// older draft in the same window that is still waiting is dropped: the user asked again, and the newest draft is the one in the field.
    package func recordReplyDraft(_ draft: WrittenReplyDraft, now: Date = Date()) {
        let text = filter.filterOnWrite(CaptureRedactor.redact(draft.text).text, app: draft.app.bundleId)
        guard !CaptureBlocks.normalize(text).isEmpty else { return }
        let title = CaptureRedactor.redact(draft.title ?? "").text
        let url = draft.url.map(CaptureURL.redact)
        let app = CaptureFloor.canonicalAppID(draft.app.bundleId)
        let device = draft.device?.isEmpty == false ? draft.device : nil
        let key = Self.windowKey(app: app, title: title, url: url, device: device)
        let scope = WritingRuleScope.resolve(bundleId: draft.app.bundleId, url: draft.url)
        let at = now.timeIntervalSince1970
        try? database.write { db in
            try db.execute("DELETE FROM capture_reply_draft WHERE sent IS NULL AND (window_key = ? OR written < ?)", [key, at - Self.replyDraftPairWindow])
            try db.execute("""
                INSERT INTO capture_reply_draft(app, app_name, title, url, window_key, scope, text, written, device) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [app, draft.app.name, title, url, key, scope.description, text, at, device])
        }
    }

    /// Called in the write that marks a draft of window `windowId` sent: pairs the newest waiting reply draft of that window, written
    /// in the last `replyDraftPairWindow`, with `sent`. The pair stays only when capture saw the field change after the draft was written
    /// (`fieldSeen`), the texts share a word, and they differ. Any send in the window ends the wait, so a draft that was sent before
    /// capture saw it, or never sent, cannot pair with a later message.
    func pairReplyDraft(_ db: Database.Connection, windowId: Int64, sent: String, fieldSeen: Double, at: Double) throws {
        guard let window = try db.rows("SELECT key, app, title, url, device FROM capture_window WHERE id = ?", [windowId]).first else { return }
        // A Windows window is stored under its file name (with `.exe`), a draft under its process name, and a draft only pairs with a
        // message sent on the computer it was written on.
        let app = CaptureFloor.canonicalAppID(window[1] as? String ?? "")
        let device = (window[4] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let ownKey = Self.windowKey(app: app, title: window[2] as? String ?? "", url: window[3] as? String, device: device)
        // A window without an address is keyed by its title, and capture may have kept an older key when the title changed, so the
        // current title matches too.
        let waiting = try db.rows("""
            SELECT id, text, written FROM capture_reply_draft
            WHERE sent IS NULL AND app = ? AND COALESCE(device, '') = ? AND (window_key = ? OR window_key = ? OR (url IS NULL AND title = ?))
              AND written <= ? AND written >= ?
            ORDER BY written DESC LIMIT 1
            """, [app, device ?? "", window[0], ownKey, window[2], at, at - Self.replyDraftPairWindow])
        guard let row = waiting.first, let id = row[0] as? Int64 else { return }
        let draft = row[1] as? String ?? "", written = row[2] as? Double ?? at
        // Only whitespace is ignored: a change of case says something about the user's style.
        func words(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        if fieldSeen < written || !Self.shareAWord(draft, sent) || words(draft) == words(sent) {
            try db.execute("DELETE FROM capture_reply_draft WHERE id = ?", [id])
        } else {
            try db.execute("UPDATE capture_reply_draft SET sent_text = ?, sent = ? WHERE id = ?", [sent, at, id])
        }
    }

    /// Whether two texts have a word of 3 or more letters in common, case ignored. A sent message with none is a different message.
    static func shareAWord(_ a: String, _ b: String) -> Bool {
        func words(_ text: String) -> Set<String> {
            Set(text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).filter { $0.count >= 3 }.map(String.init))
        }
        return !words(a).isDisjoint(with: words(b))
    }

    /// Drafts the user changed before sending, newest first.
    package func replyDraftEdits(limit: Int = 500) -> [ReplyDraftEdit] {
        let rows = (try? database.read { db in
            try db.rows("""
                SELECT scope, app, app_name, title, url, text, sent_text, sent FROM capture_reply_draft
                WHERE sent IS NOT NULL ORDER BY sent DESC LIMIT ?
                """, [Int64(limit)])
        }) ?? []
        return rows.compactMap { row in
            guard let scope = WritingRuleScope(stored: row[0] as? String ?? "") else { return nil }
            let bundle = row[1] as? String ?? ""
            return ReplyDraftEdit(scope: scope, app: CaptureApp(bundleId: bundle, name: row[2] as? String ?? bundle), title: row[3] as? String ?? "",
                                  url: row[4] as? String, draft: filter.filterOnRead(row[5] as? String ?? "", app: bundle),
                                  sent: filter.filterOnRead(row[6] as? String ?? "", app: bundle),
                                  at: Date(timeIntervalSince1970: row[7] as? Double ?? 0))
        }
    }
}
