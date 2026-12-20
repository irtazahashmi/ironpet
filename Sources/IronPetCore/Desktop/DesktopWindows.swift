import Foundation

/// How an app counts for the desktop tools. A regular app has a Dock icon, an accessory app (a menu bar app such as a walking tracker)
/// has none but can still be in front, and a prohibited one is a background helper.
package enum DesktopAppPolicy: Equatable {
    case regular, accessory, prohibited
}

package enum DesktopAppFilter {
    /// Whether a running app may be matched by name: regular and accessory apps, not helpers and not the login window. Excluded apps
    /// and password managers are refused later, by the privacy rules, so they never get as far as a read.
    package static func accepts(bundleId: String, policy: DesktopAppPolicy) -> Bool {
        policy != .prohibited && bundleId != CaptureFloor.loginWindow && !bundleId.isEmpty
    }
}

/// Tolerant matching of what the user said to an app or menu bar item name: case, spaces, punctuation and small speech errors do not
/// matter, but several equally good matches are reported so the agent asks which one.
package enum DesktopNameMatch {
    package enum Resolution: Equatable {
        case match(Int)
        /// Several names match about equally well. The indexes are in the order of the candidates.
        case ambiguous([Int])
        /// Nothing matches well. The indexes are the closest ones, best first.
        case none(closest: [Int])
    }

    /// Lowercase letters and digits only.
    package static func normalize(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    /// 1 for the same name, 0.9 when one contains the other (at least 3 letters), otherwise how close the spelling is.
    package static func score(_ query: String, _ name: String) -> Double {
        let q = normalize(query), n = normalize(name)
        guard !q.isEmpty, !n.isEmpty else { return 0 }
        if q == n { return 1 }
        if q.count >= 3, n.contains(q) || (n.count >= 3 && q.contains(n)) { return 0.9 }
        return max(0, 1 - Double(distance(Array(q), Array(n))) / Double(max(q.count, n.count)))
    }

    /// The name among `names` that is the same as `query` apart from case, spaces and punctuation. Nothing looser: this is what
    /// decides whether an app may be opened while the user is still speaking.
    package static func exact(_ query: String, among names: [String]) -> String? {
        let q = normalize(query)
        guard !q.isEmpty else { return nil }
        return names.first { normalize($0) == q }
    }

    /// `candidates[i]` holds every name of candidate i (its title and its bundle id, say). The best score of a candidate counts.
    package static func resolve(_ query: String, candidates: [[String]], good: Double = 0.8) -> Resolution {
        let scores = candidates.map { names in names.map { score(query, $0) }.max() ?? 0 }
        let order = scores.indices.sorted { scores[$0] > scores[$1] }
        guard let top = order.first, scores[top] >= good else {
            return .none(closest: order.filter { scores[$0] >= 0.4 }.prefix(3).map { $0 })
        }
        let exactOnes = order.filter { scores[$0] == 1 }
        if exactOnes.count == 1 { return .match(exactOnes[0]) }
        // Several names are exactly the query: only those compete. A partial match does not join them.
        if exactOnes.count > 1 { return .ambiguous(exactOnes) }
        let near = order.filter { scores[$0] >= good && scores[top] - scores[$0] < 0.1 }
        return near.count > 1 ? .ambiguous(near) : .match(top)
    }

    private static func distance(_ a: [Character], _ b: [Character]) -> Int {
        var previous = Array(0...b.count)
        for (i, x) in a.enumerated() {
            var row = [i + 1]
            for (j, y) in b.enumerated() { row.append(min(previous[j + 1] + 1, row[j] + 1, previous[j] + (x == y ? 0 : 1))) }
            previous = row
        }
        return previous[b.count]
    }
}

/// A window the adapter found on screen, with where it is.
package struct DesktopWindowRef {
    package var app: CaptureApp
    package var title: String
    package var windowID: UInt32
    package var frame: DesktopRect
    package var displayID: UInt32
    package var isFront: Bool
    /// The window layer (0 is a normal window), when the list knows it. Only the saved frames' blanks use it.
    package var layer: Int?

    package init(app: CaptureApp, title: String, windowID: UInt32, frame: DesktopRect, displayID: UInt32, isFront: Bool, layer: Int? = nil) {
        self.layer = layer
        self.app = app
        self.title = title
        self.windowID = windowID
        self.frame = frame
        self.displayID = displayID
        self.isFront = isFront
    }
}

/// One line of the window list the model gets.
package struct DesktopWindowListing: Equatable {
    /// The number the model uses for this window in this request.
    package var handle: Int
    package var app: String
    package var bundleId: String
    package var title: String
    /// 1 for the first display.
    package var display: Int
    package var front: Bool
    package var windowID: UInt32
    package var pid: pid_t

    package var line: String {
        "[w\(handle)] \(app)" + (title.isEmpty ? "" : " - \"\(title)\"") + " (display \(display)\(front ? ", front" : ""))"
    }
}

/// A menu bar item: a status item of a menu bar app or the system, or a menu of the front app (File, Edit and so on).
package struct DesktopMenuBarItem {
    package enum Kind: String { case status, appMenu }

    package var app: CaptureApp
    package var title: String
    package var kind: Kind
    package var element: DesktopElement

    package init(app: CaptureApp, title: String, kind: Kind, element: DesktopElement) {
        self.app = app
        self.title = title
        self.kind = kind
        self.element = element
    }
}

package enum DesktopWindowList {
    /// The listing of the windows `allowed` accepts, front window first within its display, displays in the order of `displays`.
    package static func build(_ refs: [DesktopWindowRef], displays: [DesktopDisplay], allowed: (DesktopWindowRef) -> Bool) -> [DesktopWindowListing] {
        let order = displays.map(\.id)
        let kept = refs.filter(allowed).sorted {
            let a = order.firstIndex(of: $0.displayID) ?? order.count, b = order.firstIndex(of: $1.displayID) ?? order.count
            if a != b { return a < b }
            if $0.isFront != $1.isFront { return $0.isFront }
            return false
        }
        return kept.enumerated().map { index, ref in
            DesktopWindowListing(handle: index + 1, app: ref.app.name, bundleId: ref.app.bundleId, title: ref.title,
                                 display: (order.firstIndex(of: ref.displayID) ?? 0) + 1, front: ref.isFront, windowID: ref.windowID, pid: ref.app.pid)
        }
    }
}

/// "My other window" of an app: which listed window that means.
package enum DesktopOtherWindow: Equatable {
    case window(DesktopWindowListing)
    /// The reason it is not clear, with the windows, for the model to ask the user.
    case ask(String)
}

extension DesktopWindowList {
    /// With exactly two windows of one process, "the other window" is the one not in front, and nothing is asked. `app` is a name or
    /// bundle id; without it the app of the front window counts. Several processes of one app (a second browser an automation tool
    /// started) are told apart by the one that has the front window.
    package static func other(of app: String?, in listing: [DesktopWindowListing]) -> DesktopOtherWindow {
        let wanted = app?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let pool: [DesktopWindowListing]
        if wanted.isEmpty {
            guard let front = listing.first(where: \.front) else { return .ask("no window is in front, so there is no other one. Say which window you mean.") }
            pool = listing.filter { $0.pid == front.pid }
        } else {
            pool = listing.filter { $0.bundleId.lowercased() == wanted.lowercased() || DesktopNameMatch.score(wanted, $0.app) >= 0.9 }
        }
        guard !pool.isEmpty else { return .ask("no window of \"\(wanted)\" is open.") }
        var pids: [Int32] = []
        for window in pool where !pids.contains(window.pid) { pids.append(window.pid) }
        var chosen = pool
        if pids.count > 1 {
            guard let front = pool.first(where: \.front) else {
                return .ask("\(pool[0].app) runs as several processes and none has the front window. Say which window you mean.\n" + lines(pool))
            }
            chosen = pool.filter { $0.pid == front.pid }
        }
        let name = chosen[0].app
        if chosen.count == 1 { return .ask("\(name) has only one window.") }
        if chosen.count > 2 { return .ask("\(name) has \(chosen.count) windows, so \"the other one\" is not clear. Ask the user which one.\n" + lines(chosen)) }
        guard let other = chosen.first(where: { !$0.front }), chosen.contains(where: \.front) else {
            return .ask("neither window of \(name) is in front. Ask the user which one.\n" + lines(chosen))
        }
        return .window(other)
    }

    private static func lines(_ windows: [DesktopWindowListing]) -> String { windows.map(\.line).joined(separator: "\n") }
}
