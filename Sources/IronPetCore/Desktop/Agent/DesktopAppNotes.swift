import Foundation

/// What the helper should know about one app while that app is in front, read from the "App notes" section of the ironpet-desktop skill:
/// one line per app, `- <bundle id>: <note>`. The skill is the only place the notes live (CHANGE59).
package enum DesktopAppNotes {
    package static func notes(in skill: String) -> [String: String] {
        var found: [String: String] = [:]
        var inSection = false
        for raw in skill.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if line.hasPrefix("## ") { inSection = line.lowercased() == "## app notes"; continue }
            guard inSection, line.hasPrefix("- ") else { continue }
            let body = line.dropFirst(2)
            guard let colon = body.firstIndex(of: ":") else { continue }
            let id = body[..<colon].trimmingCharacters(in: .whitespaces)
            let text = body[body.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !id.isEmpty, !id.contains(" "), !text.isEmpty else { continue }
            found[id.lowercased()] = text
        }
        return found
    }

    package static var bundled: [String: String] {
        notes(in: BundledSkills.named("ironpet-desktop")?.content ?? "")
    }

    /// The note for the app in front, or nil.
    package static func note(for bundleId: String, in table: [String: String] = bundled) -> String? { table[bundleId.lowercased()] }
}
