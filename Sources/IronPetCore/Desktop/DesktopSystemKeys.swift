import Foundation

/// One key event of a sequence that goes to the whole system, not to one app.
package struct DesktopSystemKeyEvent: Equatable {
    package enum Kind: Equatable {
        /// A modifier key going down or up. The Mac adapter posts it as a flags-changed event.
        case modifier
        case key
    }

    package var kind: Kind
    package var keyCode: UInt16
    package var down: Bool
    /// The modifiers held while this event happens.
    package var flags: DesktopKeyFlags
    /// Goes in the event's user-data field, so `DesktopInputGuard` can tell ironpet's events from the user's.
    package var marker: Int64

    package init(kind: Kind, keyCode: UInt16, down: Bool, flags: DesktopKeyFlags, marker: Int64 = DesktopInputGuard.ownEventMarker) {
        self.kind = kind
        self.keyCode = keyCode
        self.down = down
        self.flags = flags
        self.marker = marker
    }
}

/// Posts key events to the whole system (the HID event stream), so the system's own shortcuts see them. Behind a protocol so tests can
/// record the events.
package protocol DesktopSystemKeyPoster: AnyObject {
    /// Posts the events in order with a short pause between them. False when one could not be created or posted.
    func post(_ events: [DesktopSystemKeyEvent]) -> Bool
}

/// The two shortcuts the system handles itself, so a key posted to one app never reaches them: the app switcher and the window switcher
/// of the front app. Every other key stays with one app's process.
package enum DesktopSystemKeys {
    package static let commandCode: UInt16 = 55
    package static let tabCode: UInt16 = 48
    package static let backtickCode: UInt16 = 50

    /// Exactly Cmd+Tab or Cmd+backtick, with no other modifier.
    package static func isSystemWide(_ stroke: DesktopKeyStroke) -> Bool {
        stroke.flags == .maskCommand && (stroke.keyCode == tabCode || stroke.keyCode == backtickCode)
    }

    /// Cmd down, the key down, the key up, Cmd up. The system switches when Cmd goes up.
    package static func sequence(for stroke: DesktopKeyStroke) -> [DesktopSystemKeyEvent] {
        guard isSystemWide(stroke) else { return [] }
        return [
            DesktopSystemKeyEvent(kind: .modifier, keyCode: commandCode, down: true, flags: .maskCommand),
            DesktopSystemKeyEvent(kind: .key, keyCode: stroke.keyCode, down: true, flags: .maskCommand),
            DesktopSystemKeyEvent(kind: .key, keyCode: stroke.keyCode, down: false, flags: .maskCommand),
            DesktopSystemKeyEvent(kind: .modifier, keyCode: commandCode, down: false, flags: []),
        ]
    }

    package static let afterNote = "Sent to the whole system, so another app may be in front now. The next action reads the front app first."
}
