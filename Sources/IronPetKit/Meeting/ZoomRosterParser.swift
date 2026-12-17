import Foundation

/// Reads a Zoom meeting window, as `AXUIElement` nodes reduced to `CallNode`, into a `CallRoster`.
///
/// What Zoom exposes (see the fixtures in the tests): the meeting window has the identifier `zm.meeting.window.main`. Each
/// participant is an `AXTabGroup` whose description is `<name>, Computer audio muted|unmuted[, Video on|off][, Reaction: x]`
/// and whose child button's description is the bare name. Zoom has no active-speaker attribute. In speaker view the largest tile
/// is the promoted speaker. The user's own name is on the account button of the Zoom Workplace window.
///
/// The parser fails closed. A tile it cannot read, or a tile whose name does not match its name button, makes the whole read nil,
/// because a skipped tile could be the one that is speaking. The strings are Zoom's English ones.
package enum ZoomRosterParser {
    package static let bundleID = "us.zoom.xos"
    static let meetingWindowID = "zm.meeting.window.main"
    static let audioMarker = ", Computer audio "
    static let accountPrefix = "Zoom, "
    static let accountSuffix = ", In a Zoom Meeting"

    package static func parse(windows: [CallNode]) -> CallRoster? {
        guard let meeting = windows.first(where: { $0.identifier == meetingWindowID }) else { return nil }
        var tiles: [CallTile] = []
        var unreadable = false
        visit(meeting) { node in
            guard node.role == "TabGroup", let text = node.description, text.contains(audioMarker) else { return }
            if let tile = tile(node, text) { tiles.append(tile) } else { unreadable = true }
        }
        guard !unreadable, !tiles.isEmpty else { return nil }
        return CallRoster(tiles: tiles, localName: localName(in: windows),
                          windowFrame: meeting.width > 0 && meeting.height > 0 ? meeting.frame : nil)
    }

    private static func tile(_ node: CallNode, _ text: String) -> CallTile? {
        // The name is the child button's text, so a name with a comma is read whole.
        guard let name = node.children.first(where: { $0.role == "Button" })?.description, !name.isEmpty,
              text.hasPrefix(name + audioMarker) else { return nil }
        let rest = text.dropFirst(name.count + audioMarker.count)
        let state = rest.prefix { $0 != "," }
        switch state {
        case "unmuted": return CallTile(name: name, micOn: true, frame: node.frame)
        case "muted": return CallTile(name: name, micOn: false, frame: node.frame)
        default: return nil
        }
    }

    private static func localName(in windows: [CallNode]) -> String? {
        var found: [String] = []
        for window in windows {
            visit(window) { node in
                guard node.role == "Button", let text = node.description, text.hasPrefix(accountPrefix),
                      let end = text.range(of: accountSuffix) else { return }
                let name = String(text[text.index(text.startIndex, offsetBy: accountPrefix.count)..<end.lowerBound])
                if !name.isEmpty { found.append(name) }
            }
        }
        return found.count == 1 ? found[0] : nil
    }

    private static func visit(_ node: CallNode, _ body: (CallNode) -> Void) {
        body(node)
        for child in node.children { visit(child, body) }
    }
}
