import Foundation

/// Who a call app showed as speaking, second by second, in seconds from the start of the meeting.
/// It keeps names and times only.
package struct SpeakerTimeline: Equatable {
    package init() {}

    /// A sample says who was shown at its time, until the next sample or this long, whichever comes first.
    /// A gap longer than that is time the window could not be read.
    package static let sampleLife: TimeInterval = 2

    package private(set) var samples: [(time: TimeInterval, name: String?)] = []

    package static func == (a: SpeakerTimeline, b: SpeakerTimeline) -> Bool {
        a.samples.count == b.samples.count && zip(a.samples, b.samples).allSatisfy { $0.time == $1.time && $0.name == $1.name }
    }

    /// Adds a sample. `name` is nil when no one clearly speaks or the window could not be read.
    package mutating func record(at time: TimeInterval, speaker name: String?) {
        guard samples.last.map({ time > $0.time }) ?? true else { return }
        samples.append((time, name))
    }

    /// The timeline a desktop app sent: `[{"t": seconds, "name": "..."}]`. A name is one line of at most 80 characters, the entries are
    /// sorted by time, and at most `maxEntries` are read.
    package static let maxEntries = 100_000

    package init(wire entries: [[String: Any]]) {
        let parsed: [(TimeInterval, String)] = entries.prefix(Self.maxEntries).compactMap { entry in
            guard let time = (entry["t"] as? NSNumber)?.doubleValue, time.isFinite, time >= 0,
                  let raw = entry["name"] as? String else { return nil }
            let name = String(String.UnicodeScalarView(raw.unicodeScalars.filter { !CharacterSet.newlines.contains($0) })).trimmingCharacters(in: .whitespaces)
            return name.isEmpty ? nil : (time, String(name.prefix(80)))
        }
        for (time, name) in parsed.sorted(by: { $0.0 < $1.0 }) { record(at: time, speaker: name) }
    }

    /// The file in a meeting folder that keeps a timeline a desktop app sent. It holds names and times only.
    package static let fileName = "call-timeline.json"

    /// The timeline kept in `folder`, or nil when it has none.
    package static func read(in folder: URL) -> SpeakerTimeline? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(fileName)),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        let timeline = SpeakerTimeline(wire: entries)
        return timeline.samples.isEmpty ? nil : timeline
    }

    /// Writes the timeline into `folder`. Call it off the main thread.
    package func write(in folder: URL) {
        try? JSONSerialization.data(withJSONObject: wire).write(to: folder.appendingPathComponent(Self.fileName), options: .atomic)
    }

    /// The timeline as the file in a meeting folder keeps it.
    package var wire: [[String: Any]] { samples.compactMap { sample in sample.name.map { ["t": sample.time, "name": $0] } } }

    /// Seconds each name was shown during `range`.
    package func seconds(in range: ClosedRange<TimeInterval>) -> [String: TimeInterval] {
        var result: [String: TimeInterval] = [:]
        for (index, sample) in samples.enumerated() {
            guard let name = sample.name else { continue }
            let next = index + 1 < samples.count ? samples[index + 1].time : .infinity
            let end = min(next, sample.time + Self.sampleLife)
            let overlap = min(end, range.upperBound) - max(sample.time, range.lowerBound)
            if overlap > 0 { result[name, default: 0] += overlap }
        }
        return result
    }
}

/// Picks the call participant a voice belongs to, from when the voice spoke and who the call app showed at those times.
package enum CallVoiceNaming {
    /// A name needs at least this many seconds of evidence.
    package static let minimumSeconds: TimeInterval = 2

    /// The name shown for more than half of the voice's speaking time, or nil. Time with no clear speaker counts against every name,
    /// so a voice that Zoom did not clearly attribute stays unnamed.
    package static func name(forTurns turns: [ClosedRange<TimeInterval>], in timeline: SpeakerTimeline) -> String? {
        let total = turns.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
        guard total > 0 else { return nil }
        var shown: [String: TimeInterval] = [:]
        for turn in turns {
            for (name, seconds) in timeline.seconds(in: turn) { shown[name, default: 0] += seconds }
        }
        guard let best = shown.max(by: { $0.value < $1.value }), best.value >= minimumSeconds, best.value > total / 2 else { return nil }
        return best.key
    }
}
