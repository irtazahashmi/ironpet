import Foundation

/// The small card next to the avatar. It shows a question the helper asks, or why a request failed. Built from the agent's state, so the
/// view only draws it.
package struct DesktopCard: Equatable {
    package enum Kind: Equatable { case approval, question, failure, notice, task }

    package struct Button: Equatable {
        package enum Role: String, Equatable { case yes, no, settings }
        package var title: String
        package var role: Role
        package init(_ title: String, _ role: Role) {
            self.title = title
            self.role = role
        }
    }

    package var kind: Kind
    package var text: String
    package var buttons: [Button]
    /// A line under the buttons.
    package var hint: String?

    /// Seconds the card takes to fade out once it is answered or dismissed.
    package static let fadeSeconds = 0.2
    /// Seconds a failure card stays unless it is clicked.
    package static let failureSeconds = 6.0
    package static let width = 330.0
    package static let questionFontSize = 16.0
    package static let hintText = "Or say yes or no."

    /// An approval. A step that sends says "Yes, send".
    package static func approval(_ question: String) -> DesktopCard {
        let yes = question.lowercased().hasPrefix("send") ? "Yes, send" : "Yes"
        return DesktopCard(kind: .approval, text: question, buttons: [Button(yes, .yes), Button("No", .no)], hint: hintText)
    }

    /// A question the user answers by voice: no buttons.
    package static func question(_ text: String) -> DesktopCard {
        DesktopCard(kind: .question, text: text, buttons: [], hint: nil)
    }

    /// A failure. Open Settings shows when the API key or a permission is missing.
    package static func failure(_ reason: String, offersSettings: Bool) -> DesktopCard {
        DesktopCard(kind: .failure, text: reason, buttons: offersSettings ? [Button("Open Settings", .settings)] : [], hint: nil)
    }

    /// A short statement of what happened: done, stopped, passed on, or why the mode turned off. It has no buttons.
    package static func notice(_ text: String) -> DesktopCard {
        DesktopCard(kind: .notice, text: text, buttons: [], hint: nil)
    }

    /// The running task's chip: the task on the first line and, when the time shows, how long it has run on the second. It has no buttons and no timer; the
    /// controller removes it when the task ends.
    package static func task(_ task: String, running: String?) -> DesktopCard {
        DesktopCard(kind: .task, text: running.map { task + "\n" + $0 } ?? task, buttons: [], hint: nil)
    }

    /// The two lines of a task chip.
    package var taskLines: (task: String, running: String?)? {
        guard kind == .task else { return nil }
        let parts = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        return (parts.first ?? "", parts.count > 1 ? parts[1] : nil)
    }

    /// Whether a failure is one Settings can fix: the API key, the speech engine or server, or a missing microphone, Accessibility or
    /// Screen Recording permission. `missingKey` is the agent's own text for a missing key.
    package static func needsSettings(_ reason: String, missingKey: String) -> Bool {
        if reason == missingKey { return true }
        let markers = ["Privacy & Security", "Settings, Desktop agent", "Settings, under", "Settings under", "in Settings"]
        return markers.contains { reason.contains($0) }
    }

    /// The result of a request asks something back: its summary ends with a question mark.
    package static func asksBack(_ summary: String) -> Bool {
        summary.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?")
    }

    /// Seconds the card stays: a failure for `failureSeconds`, a question until it is answered.
    package var lifetime: Double? {
        switch kind {
        case .failure: return Self.failureSeconds
        case .notice: return DesktopEndNotice.noticeSeconds
        default: return nil
        }
    }

    package var offersSettings: Bool { buttons.contains { $0.role == .settings } }
}

/// A spoken correction as a struck-out word and its replacement: "Put the walk on Saturday" then "No, make it Sunday".
package enum DesktopCorrection {
    package struct Swap: Equatable {
        package var struck: String
        package var inserted: String
        package var request: String
        package init(struck: String, inserted: String, request: String = "") {
            self.struck = struck
            self.inserted = inserted
            self.request = request
        }
    }

    private static let weekdays: Set<String> = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]
    private static let months: Set<String> = ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"]
    private static let filler: Set<String> = ["no", "actually", "make", "it", "instead", "i", "meant", "change", "to", "the", "rather", "sorry", "wait", "on", "at", "in"]

    /// Only a plain swap of one day, month or number for another is a correction. Anything else is not guessed.
    package static func make(request: String, correction: String) -> Swap? {
        let new = words(correction).filter { !filler.contains($0.lowercased()) }
        guard new.count == 1, let inserted = new.first else { return nil }
        let key = inserted.lowercased()
        let kind: (String) -> Bool
        if weekdays.contains(key) { kind = { weekdays.contains($0.lowercased()) }
        } else if months.contains(key) { kind = { months.contains($0.lowercased()) }
        } else if Int(key) != nil { kind = { Int($0) != nil }
        } else { return nil }
        let old = words(request).filter(kind)
        guard old.count == 1, let struck = old.first, struck.lowercased() != key else { return nil }
        return Swap(struck: struck, inserted: inserted, request: request)
    }

    private static func words(_ text: String) -> [String] {
        text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }
}

/// Where the card goes: beside the avatar, never over the target, on screen, on the display the avatar is on. All rectangles share one
/// coordinate system (the one the avatar's frame is in).
package enum DesktopCardPlacement {
    package static let gap = 8.0
    package static let margin = 8.0

    package static func frame(size: (width: Double, height: Double), anchor pet: DesktopRect, target: DesktopRect?, screens: [DesktopRect],
                              side: DesktopHelperSide = .right, pet avatarPet: DesktopRect? = nil, keepClear: [DesktopRect] = []) -> DesktopRect {
        let screen = screens.max { overlap($0, pet) < overlap($1, pet) } ?? screens.first
            ?? DesktopRect(x: pet.x - 400, y: pet.y - 400, width: 1600, height: 1000)
        func clamped(_ x: Double, _ y: Double) -> DesktopRect {
            let maxX = screen.x + screen.width - size.width - margin
            let maxY = screen.y + screen.height - size.height - margin
            return DesktopRect(x: min(max(x, screen.x + margin), max(maxX, screen.x + margin)),
                               y: min(max(y, screen.y + margin), max(maxY, screen.y + margin)), width: size.width, height: size.height)
        }
        let beside = pet.y + pet.height / 2 - size.height / 2
        let right = clamped(pet.x + pet.width + gap, beside)
        let left = clamped(pet.x - size.width - gap, beside)
        // Beside the avatar first (its own side, then the other), then above and below, each kept on screen.
        let candidates = [
            side == .right ? right : left,
            side == .right ? left : right,
            clamped(pet.x + pet.width / 2 - size.width / 2, pet.y + pet.height + gap),
            clamped(pet.x + pet.width / 2 - size.width / 2, pet.y - size.height - gap),
        ]
        func cost(_ rect: DesktopRect) -> Double {
            overlap(rect, pet) * 4 + (avatarPet.map { overlap(rect, $0) } ?? 0) * 4 + (target.map { overlap(rect, $0) } ?? 0) * 1000
                + keepClear.reduce(0) { $0 + overlap(rect, $1) } * 1000
        }
        return candidates.min { cost($0) < cost($1) } ?? candidates[0]
    }

    static func overlap(_ a: DesktopRect, _ b: DesktopRect) -> Double {
        let w = min(a.x + a.width, b.x + b.width) - max(a.x, b.x)
        let h = min(a.y + a.height, b.y + b.height) - max(a.y, b.y)
        return w > 0 && h > 0 ? w * h : 0
    }
}

/// The agent's own overlay windows (avatar, card, outline) are left out of its screenshots: a window of this process is never part of a
/// picture of a display.
package enum DesktopOverlayWindows {
    /// The bundle id prefix of the IronPet desktop app (Windows and Linux builds draw the same windows on a Mac server).
    package static let desktopAppPrefix = "ai.ironpet.desktop"

    package static func isDesktopApp(bundleId: String?) -> Bool {
        bundleId?.hasPrefix(desktopAppPrefix) ?? false
    }

    package static func excluded(windows: [(id: UInt32, pid: Int32)], ownPid: Int32) -> [UInt32] {
        windows.filter { $0.pid == ownPid }.map(\.id)
    }

    /// The windows of this process and of the desktop app, which draws the flame, the card and the ink for this server.
    package static func excluded(windows: [(id: UInt32, pid: Int32, bundleId: String?)], ownPid: Int32) -> [UInt32] {
        windows.filter { $0.pid == ownPid || isDesktopApp(bundleId: $0.bundleId) }.map(\.id)
    }
}
