import Foundation

/// The words that interrupt the helper while a task runs: a stop list and a wait list. They are a user setting
/// (`desktopControl.stopWords` and `desktopControl.waitWords`), and every interrupt decision reads `current`, because every one of
/// them goes through `DesktopInterrupt.classify`. The defaults are the words the helper always had.
package enum DesktopInterruptWords {
    /// Entries are normalised with `DesktopFastPath.normalize`, so a list is a list of normalised words and phrases.
    package struct Lists: Equatable, Sendable {
        package var stop: [String]
        package var wait: [String]

        package init(stop: [String], wait: [String]) {
            self.stop = stop
            self.wait = wait
            stopSet = Set(stop)
            waitSet = Set(wait)
        }

        package private(set) var stopSet: Set<String>
        package private(set) var waitSet: Set<String>

        package var isEmpty: Bool { stop.isEmpty && wait.isEmpty }
        package func contains(_ phrase: String) -> Bool { stopSet.contains(phrase) || waitSet.contains(phrase) }
    }

    package static let defaults = Lists(
        stop: ["stop", "cancel", "abort", "halt", "nevermind", "never mind", "forget it"],
        wait: ["wait", "pause", "hold on", "hang on", "hold up", "one second", "one sec"])

    /// Longest phrase an entry may be, in words, and in characters. At most this many entries a list keeps.
    package static let maxWords = 4
    package static let maxCharacters = 30
    package static let maxEntries = 20

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var lists = DesktopInterruptWords.defaults
        var value: Lists {
            get { lock.lock(); defer { lock.unlock() }; return lists }
            set { lock.lock(); defer { lock.unlock() }; lists = newValue }
        }
    }

    private static let box = Box()

    /// The lists in use. The app sets them at launch and on every config change; tests set them directly and restore the defaults.
    package static var current: Lists {
        get { box.value }
        set { box.value = newValue }
    }

    /// One field's text model: entries split on commas and new lines, normalised, deduplicated (the first stays), and checked.
    package struct Parsed: Equatable {
        package var words: [String]
        package var notes: [String]
    }

    package static func parse(_ text: String) -> Parsed {
        parse(entries: text.split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == "\r" }).map(String.init))
    }

    package static func parse(entries raw: [String]) -> Parsed {
        var words: [String] = []
        var notes: [String] = []
        var dropped = 0
        for entry in raw {
            let shown = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !shown.isEmpty else { continue }
            let word = DesktopFastPath.normalize(shown)
            let count = word.split(separator: " ").count
            if word.isEmpty || isPointerOnly(word) {
                notes.append("\u{2018}\(shown)\u{2019} only points at something, so it is left out.")
            } else if word.count > maxCharacters || shown.count > maxCharacters * 2 {
                notes.append("\u{2018}\(String(shown.prefix(12)))\u{2026}\u{2019} is longer than \(maxCharacters) characters, so it is left out.")
            } else if count > maxWords {
                notes.append("\u{2018}\(shown)\u{2019} is longer than \(maxWords) words, so it is left out.")
            } else if !words.contains(word) {
                if words.count < maxEntries { words.append(word) } else { dropped += 1 }
            }
        }
        if dropped > 0 { notes.append("A list keeps \(maxEntries) entries; \(dropped) \(dropped == 1 ? "was" : "were") left out.") }
        return Parsed(words: words, notes: notes)
    }

    /// Both fields at once. A word that is in both lists counts as a stop word, and the note says so.
    package static func resolve(stopText: String, waitText: String) -> (lists: Lists, notes: [String]) {
        resolve(stop: parse(stopText), wait: parse(waitText))
    }

    package static func resolve(stopEntries: [String], waitEntries: [String]) -> (lists: Lists, notes: [String]) {
        resolve(stop: parse(entries: stopEntries), wait: parse(entries: waitEntries))
    }

    private static func resolve(stop: Parsed, wait: Parsed) -> (lists: Lists, notes: [String]) {
        var notes = stop.notes + wait.notes
        var waits: [String] = []
        for word in wait.words {
            if stop.words.contains(word) { notes.append("\u{2018}\(word)\u{2019} is in both lists; it counts as a stop word.") } else { waits.append(word) }
        }
        return (Lists(stop: stop.words, wait: waits), notes)
    }

    /// An entry made only of pointer words and connectors ("it", "please", "and") would match half of what he says.
    private static func isPointerOnly(_ word: String) -> Bool {
        word.split(separator: " ").allSatisfy { DesktopInterrupt.pointers.contains(String($0)) || DesktopInterrupt.connectors.contains(String($0)) }
    }

    /// The Helper log line for a change of either list, or nil when nothing changed. Counts only: the words are in the config.
    package static func changeLine(from old: Lists, to new: Lists) -> String? {
        guard old != new else { return nil }
        return "Interrupt words changed: stop words \(new.stop.count), wait words \(new.wait.count)."
    }
}
