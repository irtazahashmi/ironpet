import Foundation

/// The notes the user typed about a meeting: `notes.md` in the Mac's meeting folder and the phone's recording folder, and the `notes`
/// field of the `meeting` record. They sync like the title: any device may edit them and the later edit wins.
public enum MeetingNotes {
    public static let fileName = "notes.md"
    package static let field = "notes"

    /// The notes in `folder`, empty when it has none.
    public static func read(_ folder: URL) -> String {
        if MeetingStore.database != nil {
            return MeetingStore.readNotes(folder) ?? ""
        }
        return (try? String(contentsOf: folder.appendingPathComponent(fileName), encoding: .utf8)) ?? ""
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
        if MeetingStore.database != nil {
            return try MeetingStore.saveNotes(text, in: folder)
        }
        let url = folder.appendingPathComponent(fileName)
        let old = try? String(contentsOf: url, encoding: .utf8)
        guard old != text, old != nil || !text.isEmpty else { return false }
        try text.write(to: url, atomically: true, encoding: .utf8)
        return true
    }
}

/// One line of a meeting's notes. `wallClock` is the stamp's time of day in seconds since midnight, nil when the line has none.
package struct MeetingNoteEntry: Equatable {
    package init(wallClock: Int?, text: String) {
        self.wallClock = wallClock
        self.text = text
    }

    package var wallClock: Int?
    package var text: String
}

extension MeetingNotes {
    /// Whether the note field's send button is on: the text has something besides whitespace.
    package static func canSend(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// `[HH:mm:ss] text`, with the time of day of `date` in `calendar`.
    package static func stampedLine(_ text: String, at date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.hour, .minute, .second], from: date)
        return String(format: "[%02d:%02d:%02d] %@", parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0,
                      text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// `notes` with a stamped line added at the end, on its own line and with no blank line before it. Blank text adds nothing.
    package static func appending(_ text: String, at date: Date, to notes: String, calendar: Calendar = .current) -> String {
        guard canSend(text) else { return notes }
        let line = stampedLine(text, at: date, calendar: calendar)
        if notes.isEmpty { return line }
        return notes.hasSuffix("\n") ? notes + line : notes + "\n" + line
    }

    /// The non-blank lines of `notes`. A line that starts with `[HH:mm:ss] ` has that time of day.
    package static func entries(_ notes: String) -> [MeetingNoteEntry] {
        notes.split(whereSeparator: \.isNewline).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { return nil }
            let chars = Array(line)
            if chars.count >= 10, chars[0] == "[", chars[9] == "]", chars[3] == ":", chars[6] == ":",
               let h = Int(String(chars[1...2])), let m = Int(String(chars[4...5])), let s = Int(String(chars[7...8])),
               h < 24, m < 60, s < 60 {
                let text = String(chars[10...]).trimmingCharacters(in: .whitespaces)
                return MeetingNoteEntry(wallClock: h * 3600 + m * 60 + s, text: text)
            }
            return MeetingNoteEntry(wallClock: nil, text: line)
        }
    }
}
