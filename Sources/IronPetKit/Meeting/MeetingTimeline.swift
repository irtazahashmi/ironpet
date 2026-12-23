import Foundation

/// One entry of the recording bubble's timeline.
package enum MeetingTimelineEntry: Equatable {
    /// A speaker's consecutive lines, joined into one paragraph. `start` is in seconds from the start of the meeting.
    case turn(label: String, start: Int, text: String)
    /// A note the user typed. `start` is in seconds from the start of the meeting.
    case note(start: Int, text: String)

    package var start: Int {
        switch self {
        case .turn(_, let start, _), .note(let start, _): return start
        }
    }
}

/// Merges the transcript lines and the notes of a recording into one list in time order.
package enum MeetingTimeline {
    private static let day = 86_400

    /// - Parameters:
    ///   - lines: The transcript so far, in any order.
    ///   - notes: The text of `notes.md`.
    ///   - startOfDay: When the meeting started, in seconds since midnight, to turn a note's stamp into elapsed time.
    package static func entries(lines: [MeetingLine], notes: String, startOfDay: Int) -> [MeetingTimelineEntry] {
        let sortedLines = lines.enumerated().sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }.map(\.element)
        let sortedNotes = noteEntries(notes, startOfDay: startOfDay)

        var result: [MeetingTimelineEntry] = []
        var nextNote = 0
        var lastWasNote = false
        func add(note: (start: Int, text: String)) {
            result.append(.note(start: note.start, text: note.text))
            lastWasNote = true
        }
        for line in sortedLines {
            // A note at the same second as a line goes after it, so only strictly earlier notes come first.
            while nextNote < sortedNotes.count, Double(sortedNotes[nextNote].start) < line.start.rounded(.down) {
                add(note: sortedNotes[nextNote])
                nextNote += 1
            }
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if !lastWasNote, case .turn(let label, let start, let previous)? = result.last, label == line.label {
                result[result.count - 1] = .turn(label: label, start: start, text: previous + " " + text)
            } else {
                result.append(.turn(label: line.label, start: Int(max(0, line.start)), text: text))
            }
            lastWasNote = false
        }
        while nextNote < sortedNotes.count {
            add(note: sortedNotes[nextNote])
            nextNote += 1
        }
        return result
    }

    /// The notes with elapsed times, in time order. A line without a stamp takes the time of the line before it, or 0 when none is.
    package static func noteEntries(_ notes: String, startOfDay: Int) -> [(start: Int, text: String)] {
        var previous = 0
        var out: [(start: Int, text: String, index: Int)] = []
        for (index, entry) in MeetingNotes.entries(notes).enumerated() {
            if let wall = entry.wallClock {
                var elapsed = wall - startOfDay
                if elapsed < 0 { elapsed += day }
                previous = elapsed
            }
            out.append((previous, entry.text, index))
        }
        return out.sorted { ($0.start, $0.index) < ($1.start, $1.index) }.map { ($0.start, $0.text) }
    }

    /// The entry the compact bubble shows: the newest.
    package static func compact(_ entries: [MeetingTimelineEntry]) -> MeetingTimelineEntry? { entries.last }

    /// `12:34`, or `1:02:03` after an hour.
    package static func format(_ seconds: Int) -> String {
        let seconds = max(0, seconds)
        return seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, seconds % 3600 / 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    /// Seconds since midnight of `date` in `calendar`.
    package static func secondsOfDay(_ date: Date, calendar: Calendar = .current) -> Int {
        let parts = calendar.dateComponents([.hour, .minute, .second], from: date)
        return (parts.hour ?? 0) * 3600 + (parts.minute ?? 0) * 60 + (parts.second ?? 0)
    }
}
