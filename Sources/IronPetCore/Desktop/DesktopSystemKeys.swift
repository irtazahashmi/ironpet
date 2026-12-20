import Foundation

/// One key event of a sequence that goes to the whole system, not to one app.
package struct DesktopKeyEvent: Equatable {
    package enum Kind: Equatable {
        /// A modifier key going down or up. The Mac adapter posts it as a flags-changed event.
        case modifier
        case key
        /// A media or brightness key (`NSSystemDefined`, subtype 8). `keyCode` holds the NX key code and `flags` is empty.
        case media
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

/// Posts key events and typed text to the whole system (the HID event stream), so the app in front and the system's own shortcuts both
/// see them. Behind a protocol so tests can record the events.
package protocol DesktopKeyPoster: AnyObject {
    /// Posts the events in order with a short pause between them. False when one could not be created or posted.
    func post(_ events: [DesktopKeyEvent]) -> Bool
    /// Types the text as key events that carry the characters (chunks of at most `DesktopKeySequence.typeChunk` UTF-16 units). False
    /// when one could not be posted.
    func type(_ text: String) -> Bool
}

/// The key events of one key press: each modifier goes down, the key goes down and up, each modifier goes up in reverse. A modifier
/// event carries the flags held after it, so an app sees the same stream a keyboard makes.
package enum DesktopKeySequence {
    /// The most UTF-16 units a typed chunk holds.
    package static let typeChunk = 16

    /// The modifier key codes, in the order a label lists them (cmd, shift, opt, ctrl).
    private static let modifierKeys: [(flag: DesktopKeyFlags, code: UInt16)] = [
        (.maskCommand, 55), (.maskShift, 56), (.maskAlternate, 58), (.maskControl, 59),
    ]

    package static func events(for stroke: DesktopKeyStroke) -> [DesktopKeyEvent] {
        let held = modifierKeys.filter { stroke.flags.contains($0.flag) }
        var list: [DesktopKeyEvent] = []
        var flags: DesktopKeyFlags = []
        for modifier in held {
            flags.insert(modifier.flag)
            list.append(DesktopKeyEvent(kind: .modifier, keyCode: modifier.code, down: true, flags: flags))
        }
        list.append(DesktopKeyEvent(kind: .key, keyCode: stroke.keyCode, down: true, flags: stroke.flags))
        list.append(DesktopKeyEvent(kind: .key, keyCode: stroke.keyCode, down: false, flags: stroke.flags))
        for modifier in held.reversed() {
            flags.remove(modifier.flag)
            list.append(DesktopKeyEvent(kind: .modifier, keyCode: modifier.code, down: false, flags: flags))
        }
        return list
    }

    /// The text cut into chunks of at most `typeChunk` UTF-16 units, never inside a character.
    package static func chunks(of text: String) -> [String] {
        var out: [String] = []
        var current = ""
        var units = 0
        for character in text {
            let size = String(character).utf16.count
            if units + size > typeChunk, !current.isEmpty {
                out.append(current)
                current = ""
                units = 0
            }
            current.append(character)
            units += size
        }
        if !current.isEmpty { out.append(current) }
        return out
    }
}

/// The keys that change the front app, and the codes of the keys `system_key` posts.
package enum DesktopSystemKeys {
    package static let commandCode: UInt16 = 55
    package static let spaceCode: UInt16 = 49
    package static let missionControlCode: UInt16 = 160
    package static let tabCode: UInt16 = 48
    package static let backtickCode: UInt16 = 50

    /// Exactly Cmd+Tab or Cmd+backtick, with no other modifier. The system switches the front app or window, so the next action
    /// reads the front app again.
    package static func switchesFront(_ stroke: DesktopKeyStroke) -> Bool {
        stroke.flags == .maskCommand && (stroke.keyCode == tabCode || stroke.keyCode == backtickCode)
    }

    /// The `data1` of a media key event: the NX key code in the high half, 0xA00 for down and 0xB00 for up in the low half.
    package static func mediaData1(code: UInt16, down: Bool) -> Int { (Int(code) << 16) | ((down ? 0xA : 0xB) << 8) }

    /// The modifier flags a media key event carries: 0xA00 for down and 0xB00 for up.
    package static func mediaFlags(down: Bool) -> UInt { down ? 0xA00 : 0xB00 }

    package static let afterNote = "Sent to the whole system, so another app may be in front now. The next action reads the front app first."
}
