import Foundation

/// What the capsule shows. Built from the agent's state, so the view only draws it.
package struct DesktopCapsule: Equatable {
    package struct Button: Equatable {
        package enum Role: String, Equatable { case primary, secondary, stop, done }
        package var title: String
        package var role: Role
        package init(_ title: String, _ role: Role) {
            self.title = title
            self.role = role
        }
    }

    package struct Correction: Equatable {
        /// The word that no longer holds (struck out) and the one that replaces it (highlighted).
        package var struck: String
        package var inserted: String
        /// The request as first said, so the capsule can show all of it with the old word struck out.
        package var request: String
        package init(struck: String, inserted: String, request: String = "") {
            self.struck = struck
            self.inserted = inserted
            self.request = request
        }

        /// The request split around the struck word: text before it, and text after it. Nil when the word is not in the request.
        package var parts: (before: String, after: String)? {
            guard let range = request.range(of: struck) else { return nil }
            return (String(request[..<range.lowerBound]), String(request[range.upperBound...]))
        }
    }

    package enum Icon: String, Equatable { case flame, check, blue, warning }

    package var presence: DesktopPresence
    package var icon: Icon
    package var title: String
    /// The request, a question, or an error detail.
    package var detail: String
    package var correction: Correction?
    /// The mic row: "Mic open, talk any time", or the words just heard.
    package var micRow: String?
    /// Whether the mic row's flames follow the voice.
    package var micHeard: Bool
    package var buttons: [Button]
    /// Whether the Stop button shows at the top right.
    package var showsStop: Bool
    /// A countdown bar (a question that times out, "Anything else?"), 0 to 1, or nil.
    package var countdown: Double?
    /// Lines the title may take. A question gets two, so a total in "Pay €42.10 at shop.example?" is never cut.
    package var titleLines = 1
    /// Lines the detail may take. The end of a task gets four, since it says what is done and what is left.
    package var detailLines = 2

    package static let micOpenText = "Mic open, talk any time"

    /// The capsule for a state.
    /// `step` is the part of a request with steps that is being worked on ("3 of 8: butter"). While the agent works it becomes the
    /// title and the action becomes the detail. `canResume` makes the Failed capsule's button say "Continue".
    package static func make(presence: DesktopPresence, title: String, detail: String = "", heard: String = "", micOpen: Bool = false,
                             correction: Correction? = nil, countdown: Double? = nil, canRetry: Bool = false, yesTitle: String = "Yes",
                             step: String? = nil, canResume: Bool = false) -> DesktopCapsule {
        var capsule = DesktopCapsule(presence: presence, icon: .flame, title: title, detail: detail, correction: correction, micRow: nil,
                                     micHeard: false, buttons: [], showsStop: true, countdown: nil)
        switch presence {
        case .idle, .activated:
            capsule.title = title.isEmpty ? "Starting the microphone\u{2026}" : title
        case .listening:
            capsule.micRow = "Say what to do"
            capsule.micHeard = false
        case .gotIt, .correction:
            capsule.icon = .check
        case .onTheWay, .clicking, .typing, .dragging, .changingCourse:
            if let step, !step.isEmpty {
                capsule.title = step
                capsule.detail = title
            }
            // A rule that sends waits 2 seconds with a Cancel.
            if let countdown {
                capsule.countdown = countdown
                capsule.buttons = [Button("Cancel", .secondary)]
            }
        case .asking:
            capsule.titleLines = 2
            capsule.buttons = [Button(yesTitle, .primary), Button("No", .secondary)]
            capsule.countdown = countdown
        case .paused:
            capsule.icon = .blue
            capsule.buttons = [Button("Carry on", .primary), Button("Stop", .stop)]
            capsule.showsStop = false
        case .finished:
            capsule.icon = .check
            capsule.buttons = [Button("Done", .done)]
            capsule.showsStop = false
            capsule.detailLines = 4
        case .anythingElse:
            capsule.icon = .check
            capsule.buttons = [Button("Done", .done)]
            capsule.showsStop = false
            capsule.countdown = countdown
            capsule.detailLines = 4
        case .failed:
            capsule.icon = .warning
            capsule.buttons = canRetry ? [Button(canResume ? "Continue" : "Try again", .primary), Button("Close", .secondary)] : [Button("Close", .secondary)]
            capsule.showsStop = false
            capsule.detailLines = 4
        }
        // The mic row shows while the mic is open after the first sentence, never in the listening state (the words are the detail).
        if micOpen, presence != .listening, presence != .idle, presence != .activated {
            if presence == .failed {
                capsule.micRow = canRetry ? (canResume ? "or say continue" : "or say try again") : micOpenText
            } else if !heard.isEmpty {
                capsule.micRow = "\u{201C}\(heard)\u{201D}"
                capsule.micHeard = true
            } else {
                capsule.micRow = presence == .anythingElse ? "Anything else? Just say it" : micOpenText
            }
        }
        return capsule
    }
}

/// A spoken correction as a struck-out word and its replacement: "Put the walk on Saturday" then "No, make it Sunday".
package enum DesktopCorrection {
    private static let weekdays: Set<String> = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]
    private static let months: Set<String> = ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"]
    private static let filler: Set<String> = ["no", "actually", "make", "it", "instead", "i", "meant", "change", "to", "the", "rather", "sorry", "wait", "on", "at", "in"]

    /// Only a plain swap of one day, month or number for another is shown as a correction. Anything else is not guessed.
    package static func make(request: String, correction: String) -> DesktopCapsule.Correction? {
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
        return DesktopCapsule.Correction(struck: struck, inserted: inserted, request: request)
    }

    private static func words(_ text: String) -> [String] {
        text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }
}

/// Where the capsule goes: beside the pet, never over the target, on screen, on the display the pet is on. All rectangles share one
/// coordinate system (the one the pet's frame is in).
package enum DesktopCapsulePlacement {
    package static let gap = 8.0
    package static let margin = 8.0

    package static func frame(size: (width: Double, height: Double), pet: DesktopRect, target: DesktopRect?, screens: [DesktopRect]) -> DesktopRect {
        let screen = screens.max { overlap($0, pet) < overlap($1, pet) } ?? screens.first
            ?? DesktopRect(x: pet.x - 400, y: pet.y - 400, width: 1600, height: 1000)
        func clamped(_ x: Double, _ y: Double) -> DesktopRect {
            let maxX = screen.x + screen.width - size.width - margin
            let maxY = screen.y + screen.height - size.height - margin
            return DesktopRect(x: min(max(x, screen.x + margin), max(maxX, screen.x + margin)),
                               y: min(max(y, screen.y + margin), max(maxY, screen.y + margin)), width: size.width, height: size.height)
        }
        // Beside the pet first (right, left), then above and below, each kept on screen.
        let candidates = [
            clamped(pet.x + pet.width + gap, pet.y + pet.height / 2 - size.height / 2),
            clamped(pet.x - size.width - gap, pet.y + pet.height / 2 - size.height / 2),
            clamped(pet.x + pet.width / 2 - size.width / 2, pet.y + pet.height + gap),
            clamped(pet.x + pet.width / 2 - size.width / 2, pet.y - size.height - gap),
        ]
        func cost(_ rect: DesktopRect) -> Double {
            overlap(rect, pet) * 4 + (target.map { overlap(rect, $0) } ?? 0) * 1000
        }
        return candidates.min { cost($0) < cost($1) } ?? candidates[0]
    }

    static func overlap(_ a: DesktopRect, _ b: DesktopRect) -> Double {
        let w = min(a.x + a.width, b.x + b.width) - max(a.x, b.x)
        let h = min(a.y + a.height, b.y + b.height) - max(a.y, b.y)
        return w > 0 && h > 0 ? w * h : 0
    }
}

/// The agent's own overlay windows (lantern, flame, outline, capsule) are left out of its screenshots: a window of this process is
/// never part of a picture of a display.
package enum DesktopOverlayWindows {
    package static func excluded(windows: [(id: UInt32, pid: Int32)], ownPid: Int32) -> [UInt32] {
        windows.filter { $0.pid == ownPid }.map(\.id)
    }
}
