import Foundation

/// An app whose audio can be recorded as the "Them" track.
package struct AudioApp: Equatable, Identifiable, Hashable {
    package init(bundleID: String, name: String) {
        self.bundleID = bundleID
        self.name = name
    }

    package var bundleID: String
    package var name: String
    package var id: String { bundleID }
}

package enum AudioChoice: Equatable, Hashable {
    case app(AudioApp)
    case allSystemAudio
    /// The microphone alone, like a voice recorder. Nothing is captured from the Mac.
    case room

    /// What `Config.Meetings.lastApp` stores.
    package var key: String {
        switch self {
        case .app(let app): return app.bundleID
        case .allSystemAudio: return AudioApps.allKey
        case .room: return AudioApps.roomKey
        }
    }

    package var name: String {
        switch self {
        case .app(let app): return app.name
        case .allSystemAudio: return "All system audio"
        case .room: return "Room (microphone only)"
        }
    }
}

/// Which apps the source picker lists and which one it starts on.
package enum AudioApps {
    package static let allKey = "all"
    package static let roomKey = "room"
    /// The name a room meeting carries in `transcript.md`, where a call has the app's name.
    package static let roomMeetingName = "Room"

    /// Meeting apps first, then browsers, each in the order they are preselected.
    package static let meetingApps = [
        "us.zoom.xos", "com.microsoft.teams2", "com.microsoft.teams", "com.cisco.webexmeetingsapp",
        "Cisco-Systems.Spark", "com.webex.meetingmanager", "com.tinyspeck.slackmacgap", "com.apple.FaceTime",
        "net.whatsapp.WhatsApp", "desktop.WhatsApp",
    ]
    package static let browsers = [
        "com.google.Chrome", "com.apple.Safari", "company.thebrowser.Browser", "org.mozilla.firefox",
        "com.microsoft.edgemac",
    ]

    /// Names of apps that hold the microphone, by bundle id, for messages. An id that is not listed names itself.
    package static let displayNames: [String: String] = [
        "us.zoom.xos": "Zoom", "com.microsoft.teams2": "Microsoft Teams", "com.microsoft.teams": "Microsoft Teams",
        "com.cisco.webexmeetingsapp": "Webex", "Cisco-Systems.Spark": "Webex", "com.webex.meetingmanager": "Webex",
        "com.tinyspeck.slackmacgap": "Slack", "com.apple.FaceTime": "FaceTime", "net.whatsapp.WhatsApp": "WhatsApp",
        "desktop.WhatsApp": "WhatsApp", "com.google.Chrome": "Google Chrome", "com.apple.Safari": "Safari",
        "company.thebrowser.Browser": "Arc", "org.mozilla.firefox": "Firefox", "com.microsoft.edgemac": "Microsoft Edge",
    ]

    package static func displayName(forBundleID id: String) -> String { displayNames[id] ?? id }

    /// Drops ironpet and duplicates, and orders meeting apps, then browsers, then the rest by name.
    package static func candidates(from apps: [AudioApp], ownBundleID: String?) -> [AudioApp] {
        var seen = Set<String>()
        let unique = apps.filter { $0.bundleID != ownBundleID && seen.insert($0.bundleID).inserted }
        let order = meetingApps + browsers
        return unique.sorted { a, b in
            let (ia, ib) = (order.firstIndex(of: a.bundleID) ?? order.count, order.firstIndex(of: b.bundleID) ?? order.count)
            if ia != ib { return ia < ib }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    /// Room last time wins, so a user who records in a room stays on it. Otherwise a running meeting app wins, then
    /// the choice from last time if it is still available, then a running browser, then all system audio.
    package static func preselect(from apps: [AudioApp], remembered: String) -> AudioChoice {
        if remembered == roomKey { return .room }
        if let app = meetingApps.lazy.compactMap({ id in apps.first { $0.bundleID == id } }).first { return .app(app) }
        if remembered == allKey { return .allSystemAudio }
        if let app = apps.first(where: { $0.bundleID == remembered }) { return .app(app) }
        if let app = browsers.lazy.compactMap({ id in apps.first { $0.bundleID == id } }).first { return .app(app) }
        return .allSystemAudio
    }
}
