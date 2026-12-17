import Foundation

/// The notes the user typed about a meeting: `notes.md` in the Mac's meeting folder and the phone's recording folder, and the `notes`
/// field of the `meeting` record. They sync like the title: any device may edit them and the later edit wins.
public enum MeetingNotes {
    public static let fileName = "notes.md"
    package static let field = "notes"

    /// The notes in `folder`, empty when it has none.
    public static func read(_ folder: URL) -> String {
        (try? String(contentsOf: folder.appendingPathComponent(fileName), encoding: .utf8)) ?? ""
    }

    /// Nil for missing or blank notes, which a summary is made without.
    public static func meaningful(_ text: String?) -> String? {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    /// Writes `text` when it differs from what is there. Cleared notes are an empty file and not a removed one, so the change log
    /// records that they were cleared. Returns false when nothing was written.
    @discardableResult
    public static func save(_ text: String, in folder: URL) throws -> Bool {
        let url = folder.appendingPathComponent(fileName)
        let old = try? String(contentsOf: url, encoding: .utf8)
        guard old != text, old != nil || !text.isEmpty else { return false }
        try text.write(to: url, atomically: true, encoding: .utf8)
        return true
    }
}
