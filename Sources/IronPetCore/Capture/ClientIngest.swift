import Foundation

/// A stretch of active time a desktop app measured on its own computer. `id` is the app's own id for the stretch. The server stores it
/// under the paired device's id in front, so two computers cannot overwrite each other's spans.
package struct ClientSpan: Equatable, Sendable {
    package init(id: String, start: Date, end: Date, app: String, appName: String, title: String = "", url: String? = nil) {
        self.id = id
        self.start = start
        self.end = end
        self.app = app
        self.appName = appName
        self.title = title
        self.url = url
    }

    package var id: String
    package var start: Date
    package var end: Date
    package var app: String
    package var appName: String
    package var title: String
    package var url: String?
}

/// What a server does with captures and spans another computer sent. The Mac adapter and `ClientCaptureService` both call it, so a
/// Mac server and a Windows or Linux server apply the same rules.
package enum ClientIngest {
    /// The most characters of a span's title, address and ids the ledger keeps.
    package static let maxTitle = 300
    package static let maxID = 200
    /// A span ends no later than this far past the server's clock, and starts no earlier than this long before it, as for a capture time.
    package static let clockSkew: TimeInterval = 60
    package static let maxAge: TimeInterval = 86_400

    /// Stores captures. Each passes the same privacy gate as a capture taken here, then the store, which redacts again and keeps the tree
    /// and what is new.
    package static func captures(_ captures: [ClientCapture], device: String?, store: CaptureStore, privacy: CapturePrivacy) throws -> ScreenIngestResult {
        var result = ScreenIngestResult(stored: 0, unchanged: 0, skipped: 0)
        for capture in captures {
            let app = CaptureApp(bundleId: capture.app, name: capture.appName)
            let at = capture.at ?? Date()
            guard privacy.checkClient(capture, now: at) == nil, let trigger = CaptureTrigger(rawValue: capture.trigger) else { result.skipped += 1; continue }
            switch try store.ingest(app: app, title: capture.title, url: capture.url, trigger: trigger, lines: capture.lines,
                                    inputLines: capture.inputLines ?? [], device: device, typedLinesAreFields: true, now: at) {
            case .stored: result.stored += 1
            case .unchanged: result.unchanged += 1
            case .empty: result.skipped += 1
            }
        }
        return result
    }

    /// The span with its times cut to what the server's clock allows, or nil when nothing is left: it ends before it starts, starts in
    /// the future, or ended more than a day ago.
    package static func clamped(_ span: ClientSpan, now: Date) -> ClientSpan? {
        var span = span
        guard span.end >= span.start, span.start <= now.addingTimeInterval(clockSkew) else { return nil }
        span.end = min(span.end, now)
        span.start = max(span.start, now.addingTimeInterval(-maxAge))
        guard span.end >= span.start else { return nil }
        return span
    }

    /// Records spans in the ledger under `device`. A span passes the same pause, deny lists, private window and address checks as a
    /// capture, and its title is redacted and its address stripped as for a window taken here. A span whose id is already there is
    /// rewritten, so the app can send the same one again with a later end.
    package static func spans(_ spans: [ClientSpan], device: String?, privacy: CapturePrivacy, ledger: TimeLedger, now: Date = Date()) -> (stored: Int, skipped: Int) {
        var stored = 0, skipped = 0
        for original in spans {
            guard !original.id.isEmpty, original.id.count <= maxID, !original.app.isEmpty, let span = clamped(original, now: now) else { skipped += 1; continue }
            let probe = ClientCapture(app: span.app, appName: span.appName, title: span.title, url: span.url, trigger: CaptureTrigger.idle.rawValue, lines: [],
                                      at: now, redacted: true)
            guard privacy.checkClient(probe, now: now) == nil else { skipped += 1; continue }
            let title = String(CaptureRedactor.redact(span.title).text.prefix(maxTitle))
            let url = span.url.flatMap { $0.isEmpty ? nil : String(CaptureURL.normalize($0).prefix(maxTitle)) }
            ledger.record(ActiveSpan(id: span.id, start: span.start, end: span.end, app: span.app, appName: span.appName.isEmpty ? span.app : span.appName,
                                     title: title, url: url, device: device))
            stored += 1
        }
        return (stored, skipped)
    }
}
