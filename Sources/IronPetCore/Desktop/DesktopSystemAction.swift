import Foundation

/// Keys and Apple-menu items that lock the Mac, put it to sleep, restart it, shut it down or log the user out. They always ask, with a
/// plain question, and are never refused outright: the user may want exactly that (CHANGE56).
package enum DesktopSystemAction {
    package enum Kind: String {
        case lock, sleep, restart, shutDown, logOut

        var effect: String {
            switch self {
            case .lock: return "locks the Mac"
            case .sleep: return "puts the Mac to sleep"
            case .restart: return "restarts the Mac"
            case .shutDown: return "shuts the Mac down"
            case .logOut: return "logs you out"
            }
        }
    }

    package static func question(_ kind: Kind) -> String { "This \(kind.effect) and ends what the helper is doing. Go ahead?" }
    /// For an item at the end of the Apple menu whose kind is not known.
    package static let generalQuestion = "This locks, restarts or shuts down the Mac, or logs you out, and ends what the helper is doing. Go ahead?"

    private static let qCode: UInt16 = 12

    /// The question for a key chord that locks the Mac or logs out: Ctrl+Cmd+Q, Shift+Cmd+Q, Opt+Shift+Cmd+Q. Nil for any other key.
    package static func chordQuestion(_ stroke: DesktopKeyStroke) -> String? {
        guard stroke.keyCode == qCode, stroke.hasCommand else { return nil }
        let flags = stroke.flags
        if flags.contains(.maskControl) { return question(.lock) }
        if flags.contains(.maskShift) { return question(.logOut) }
        return nil
    }

    /// The questions for the items of an Apple menu, by item title. `titles` are the menu's items in order, a separator an empty title.
    /// The items after the last two separators are the power items. With exactly five (Sleep, Restart, Shut Down, Lock Screen, Log Out)
    /// each asks its own question, in that order; with another number each asks the general one. Found by position, not by name, so a
    /// menu in another language works.
    package static func menuQuestions(titles: [String]) -> [String: String] {
        var groups: [[String]] = [[]]
        for title in titles {
            if title.trimmingCharacters(in: .whitespaces).isEmpty { groups.append([]) } else { groups[groups.count - 1].append(title) }
        }
        groups = groups.filter { !$0.isEmpty }
        guard groups.count >= 3 else { return [:] }
        let power = Array(groups.suffix(2).joined())
        let kinds: [Kind] = [.sleep, .restart, .shutDown, .lock, .logOut]
        var result: [String: String] = [:]
        for (index, title) in power.enumerated() { result[title] = power.count == kinds.count ? question(kinds[index]) : generalQuestion }
        return result
    }
}
