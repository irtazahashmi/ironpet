import Foundation

/// The kind of text a reply is for. ironpet decides it from the app, the window title, the page address and the text the user has
/// selected. Each kind has its own tone prompt in Settings → Prompts.
package enum ReplyKind: String, CaseIterable, Equatable, Sendable {
    case other
    case chat
    case email
    case document

    /// The prompt in Settings → Prompts that holds this kind's tone. The ids of the first three predate detection and stay, so a tone
    /// the user edited keeps applying.
    package var promptId: String {
        switch self {
        case .other: return "reply-tone-standard"
        case .chat: return "reply-tone-slack"
        case .email: return "reply-tone-email"
        case .document: return "reply-tone-document"
        }
    }

    package var label: String {
        switch self {
        case .other: return "Other"
        case .chat: return "Chat"
        case .email: return "Email"
        case .document: return "Document"
        }
    }

    /// A selection at least this long, in an app that is not named in `ReplyKindMap`, reads as a document being edited.
    package static let documentSelectionLength = 200

    /// The kind of text on screen. The order is: the app, then the page address, then the window title (for a web app in a browser), then
    /// the selection. A kind named by the app or address wins over the selection, because a long selected message in Slack is still chat.
    package static func detect(bundleId: String, title: String?, url: String?, selection: String? = nil) -> ReplyKind {
        let id = bundleId.lowercased()
        if let kind = ReplyKindMap.apps[id] { return kind }
        if let host = host(of: url) {
            for (suffix, kind) in ReplyKindMap.hosts where host == suffix || host.hasSuffix("." + suffix) { return kind }
        }
        if CaptureFloor.isBrowser(bundleId), let title = title?.lowercased() {
            for (word, kind) in ReplyKindMap.titleWords where title.contains(word) { return kind }
        }
        if let selection, selection.trimmingCharacters(in: .whitespacesAndNewlines).count >= documentSelectionLength { return .document }
        return .other
    }

    private static func host(of url: String?) -> String? {
        guard let url, let host = URLComponents(string: url)?.host, !host.isEmpty else { return nil }
        return host.lowercased()
    }
}

/// The one place that names apps and sites for `ReplyKind.detect`. Add an app or a site here and nowhere else.
enum ReplyKindMap {
    /// Bundle ids, lowercased.
    static let apps: [String: ReplyKind] = [
        "com.apple.mail": .email,
        "com.microsoft.outlook": .email,
        "com.readdle.smartemail-mac": .email,
        "com.google.chrome.app.gmail": .email,
        "com.tinyspeck.slackmacgap": .chat,
        "com.microsoft.teams": .chat,
        "com.microsoft.teams2": .chat,
        "ru.keepcoder.telegram": .chat,
        "org.telegram.desktop": .chat,
        "net.whatsapp.whatsapp": .chat,
        "com.apple.mobilesms": .chat,
        "com.hnc.discord": .chat,
        "org.whispersystems.signal-desktop": .chat,
        "com.facebook.archon": .chat,
        "com.apple.pages": .document,
        "com.microsoft.word": .document,
        "notion.id": .document,
        "com.apple.textedit": .document,
        "md.obsidian": .document,
        "com.apple.notes": .document,
        // Windows: the process name without `.exe`, lowercased (`app_name` in the desktop app's Windows screen source).
        "slack": .chat,
        "ms-teams": .chat,
        "teams": .chat,
        "outlook": .email,
        "olk": .email,
        "thunderbird": .email,
        "telegram": .chat,
        "whatsapp": .chat,
        "discord": .chat,
        "signal": .chat,
        "winword": .document,
        "notion": .document,
        "obsidian": .document,
        "notepad": .document,
    ]

    /// Host names. A host matches itself and its subdomains.
    static let hosts: [(String, ReplyKind)] = [
        ("mail.google.com", .email),
        ("outlook.live.com", .email),
        ("outlook.office.com", .email),
        ("outlook.office365.com", .email),
        ("mail.yahoo.com", .email),
        ("app.slack.com", .chat),
        ("slack.com", .chat),
        ("teams.microsoft.com", .chat),
        ("teams.live.com", .chat),
        ("web.telegram.org", .chat),
        ("web.whatsapp.com", .chat),
        ("discord.com", .chat),
        ("messages.google.com", .chat),
        ("docs.google.com", .document),
        ("notion.so", .document),
        ("notion.site", .document),
        ("word.office.com", .document),
        ("coda.io", .document),
    ]

    /// Words in a browser window title, for a web app whose address is not in `hosts`.
    static let titleWords: [(String, ReplyKind)] = [
        ("- gmail", .email),
        ("| slack", .chat),
        ("- google docs", .document),
    ]
}
