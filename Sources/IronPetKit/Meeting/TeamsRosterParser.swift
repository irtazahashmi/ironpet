import Foundation

/// Reads a Microsoft Teams (new Teams, `com.microsoft.teams2`) meeting window, as `AXUIElement` nodes reduced to `CallNode`, into
/// a `CallRoster`.
///
/// What Teams exposes (see the fixtures in the tests): the window is a web page. Each participant is an `AXMenuItem`. A remote
/// tile's title is `<name>[ (Guest)][, muted][, video is on], Context menu is available`. The local tile's title is
/// `Myself video, <name>, Unmuted|Muted, Has context menu`. The tile of the person speaking holds an empty `AXGroup` whose
/// `AXDOMClassList` has `vdi-frame-occlusion`, the same element that draws the purple frame, in gallery and speaker view.
///
/// The parser fails closed. A tile it cannot read makes the whole read nil, because a skipped tile could be the one that is
/// speaking. When Teams renames the class, no tile is marked and nobody gets a name. The strings are Teams' English ones.
package enum TeamsRosterParser {
    package static let bundleID = "com.microsoft.teams2"
    static let speakingClass = "vdi-frame-occlusion"
    static let localPrefix = "Myself video, "
    static let localSuffix = ", Has context menu"
    package static let remoteSuffix = ", Context menu is available"
    static let guestSuffix = " (Guest)"
    static let remoteStates = [", video is on", ", muted"]

    package static func parse(windows: [CallNode]) -> CallRoster? {
        // The call window is the one with the local tile. A second window with one would be a window this parser does not know.
        let calls = windows.filter { contains($0) { isLocalTile($0) } }
        guard calls.count == 1, let window = calls.first else { return nil }
        var tiles: [CallTile] = []
        var marked: [String] = []
        var locals: Set<String> = []
        var unreadable = false
        visit(window) { node in
            guard let title = node.title else { return }
            if isLocalTile(node) {
                // The user's own tile is a menu item in a gallery and a floating image in a two-person call.
                guard let name = localName(title) else { unreadable = true; return }
                locals.insert(name)
                if node.role == "MenuItem" { tiles.append(CallTile(name: name, micOn: title.contains(", Unmuted"), frame: node.frame)) }
            } else if node.role == "MenuItem", title.hasSuffix(remoteSuffix) {
                guard let name = name(fromTitle: title) ?? labelName(node) else { unreadable = true; return }
                tiles.append(CallTile(name: name, micOn: !title.contains(", muted"), frame: node.frame))
                if contains(node, { $0.domClasses.contains(speakingClass) }) { marked.append(name) }
            }
        }
        guard !unreadable, locals.count == 1 else { return nil }
        return CallRoster(tiles: tiles, localName: locals.first, windowFrame: window.width > 0 && window.height > 0 ? window.frame : nil,
                          markedSpeakers: marked)
    }

    /// Whether a title belongs to a participant tile, so the reader keeps no other title (menu entries, image descriptions).
    package static func isTileTitle(_ title: String) -> Bool {
        title.hasSuffix(remoteSuffix) || title.hasPrefix(localPrefix)
    }

    /// The local user's own tile or self view. The roster's `localName` comes from it, so a marked tile with that name is never used.
    static func isLocalTile(_ node: CallNode) -> Bool {
        node.title?.hasPrefix(localPrefix) == true
    }

    /// The name in a remote tile's title, or nil when the title does not give one. Teams puts the guest label on the name and the
    /// states after it, so a name with a comma is read whole.
    package static func name(fromTitle title: String) -> String? {
        guard title.hasSuffix(remoteSuffix) else { return nil }
        var rest = String(title.dropLast(remoteSuffix.count))
        var stripped = true
        while stripped {
            stripped = false
            for state in remoteStates where rest.hasSuffix(state) {
                rest = String(rest.dropLast(state.count))
                stripped = true
            }
        }
        return clean(rest)
    }

    private static func localName(_ title: String) -> String? {
        guard title.hasSuffix(localSuffix) else { return nil }
        var rest = String(title.dropFirst(localPrefix.count).dropLast(localSuffix.count))
        guard let state = [", Unmuted", ", Muted"].first(where: { rest.hasSuffix($0) }) else { return nil }
        rest = String(rest.dropLast(state.count))
        return clean(rest)
    }

    /// The name label inside a tile, used only when the title gives no name.
    private static func labelName(_ tile: CallNode) -> String? {
        var found: [String] = []
        visit(tile) { if $0.role == "StaticText", let value = $0.value, let name = clean(value) { found.append(name) } }
        return Set(found).count == 1 ? found[0] : nil
    }

    private static func clean(_ text: String) -> String? {
        let name = text.hasSuffix(guestSuffix) ? String(text.dropLast(guestSuffix.count)) : text
        // A label that is only the guest tag has no name in it.
        return name.isEmpty || name == "(Guest)" ? nil : name
    }

    private static func contains(_ node: CallNode, _ test: (CallNode) -> Bool) -> Bool {
        if test(node) { return true }
        return node.children.contains { contains($0, test) }
    }

    private static func visit(_ node: CallNode, _ body: (CallNode) -> Void) {
        body(node)
        for child in node.children { visit(child, body) }
    }
}
