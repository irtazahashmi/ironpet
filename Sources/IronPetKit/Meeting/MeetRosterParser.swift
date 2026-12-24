import Foundation

/// Reads the Google Meet call page in Chrome, as `AXUIElement` nodes reduced to `CallNode`, into a `CallRoster`.
///
/// What Meet exposes (see the fixtures in the tests): the page is a web area titled `Meet - <code>`. Each remote person, and the
/// user in the grid layout, is a group whose `AXDOMClassList` has `MeetClasses.tile`. In the one-remote layout the user is a
/// small floating tile (`MeetClasses.floating`) with no tile group. The tile of the current or last speaker has
/// `MeetClasses.speaking` on its outer group and on some groups inside it. The name is an `AXStaticText` at the bottom of the
/// tile. The tile's buttons carry the name in their titles when the pointer is over it.
///
/// The marker stays on a tile while nobody speaks, so the sampler must use it only at the times of a voice's segments.
///
/// The parser fails closed. A tile it cannot read makes the whole read nil, because a skipped tile could be the one that is
/// speaking. Names come only from inside a tile, never from the People panel. When Meet renames a class, no tile is marked, or
/// the user's own tile is not found, and nobody gets a name. The button titles are Meet's English ones.
package enum MeetRosterParser {
    /// Chrome is the app the user records. Other browsers are not read.
    package static let bundleID = "com.google.Chrome"
    /// The Meet call page's web area, and its Chrome window, start with this.
    package static let pageTitlePrefix = "Meet - "

    /// Every generated class name this parser depends on. A Meet release that renames one needs an edit here and a new fixture.
    /// There is no sturdier rule than the marker class. In the 2026-12-23 dumps the other classes of the marked tile change between
    /// samples (`i8wGAe` is on it in one and not in the next), so "the tile whose class list differs" would name a tile by layout.
    package enum MeetClasses {
        /// The outer group of a participant tile in the grid.
        static let tile = "dkjMxf"
        /// On the outer group of the tile of the current or last speaker, and on some groups inside it.
        static let speaking = "kssMZb"
        /// Inside the user's own tile when it shows the camera picture. The user's tile in the grid has it.
        static let selfView = "Gv1mTb-PVLJEc"
        /// The container of the user's small floating tile. It is empty in the grid layout.
        static let floating = "aGWPv"
    }

    /// Whether a group starts a tile, so the reader knows where names are read.
    package static func startsTile(_ classes: [String]) -> Bool {
        classes.contains(MeetClasses.tile) || classes.contains(MeetClasses.floating)
    }

    /// Whether a Chrome window shows the Meet call page, from the window's own title (the title of its active tab).
    package static func isCallWindowTitle(_ title: String) -> Bool { title.hasPrefix(pageTitlePrefix) }

    /// The name in a tile button's title ("More options for <name>", "Pin <name> to your main screen"), or nil for any other title.
    /// The "Mute <name>'s microphone" button is not used, because a name that ends in an s has no clear end there.
    package static func name(fromTitle title: String) -> String? {
        let name: String
        if title.hasPrefix(moreOptions) {
            name = String(title.dropFirst(moreOptions.count))
        } else if title.hasPrefix(pin), title.hasSuffix(pinSuffix), title.count > pin.count + pinSuffix.count {
            name = String(title.dropFirst(pin.count).dropLast(pinSuffix.count))
        } else {
            return nil
        }
        return name.isEmpty ? nil : name
    }

    private static let moreOptions = "More options for "
    private static let pin = "Pin "
    private static let pinSuffix = " to your main screen"

    private struct Tile {
        var name: String
        var frame: CallFrame
        var marked: Bool
        var local: Bool
        var inGrid: Bool
    }

    /// `windows` are the web areas of the Chrome windows whose title shows the Meet call page.
    package static func parse(windows: [CallNode]) -> CallRoster? {
        let pages = windows.filter { $0.role == "WebArea" && $0.title?.hasPrefix(pageTitlePrefix) == true && contains($0) { startsTile($0.domClasses) } }
        // A second Meet page with tiles would be a page this parser does not know.
        guard pages.count == 1, let page = pages.first else { return nil }
        var tiles: [Tile] = []
        var unreadable = false
        func collect(_ node: CallNode) {
            if node.domClasses.contains(MeetClasses.tile) {
                if let tile = read(node, inGrid: true) { tiles.append(tile) } else { unreadable = true }
            } else if node.domClasses.contains(MeetClasses.floating) {
                // The floating container is empty in the grid layout.
                guard contains(node, { $0.role == "StaticText" || $0.title != nil }) else { return }
                if let tile = read(node, inGrid: false) { tiles.append(tile) } else { unreadable = true }
            } else {
                node.children.forEach(collect)
            }
        }
        collect(page)
        let locals = Set(tiles.filter(\.local).map(\.name))
        // Without exactly one tile known to be the user's, a marked tile could be the user's own.
        guard !unreadable, locals.count == 1 else { return nil }
        return CallRoster(tiles: tiles.filter(\.inGrid).map { CallTile(name: $0.name, micOn: true, frame: $0.frame) }, localName: locals.first,
                          windowFrame: page.width > 0 && page.height > 0 ? page.frame : nil,
                          markedSpeakers: tiles.filter(\.marked).map(\.name))
    }

    private static func read(_ node: CallNode, inGrid: Bool) -> Tile? {
        var titled: Set<String> = []
        var labels: Set<String> = []
        var marked = false
        var selfView = !inGrid
        visit(node) {
            if let title = $0.title, let named = Self.name(fromTitle: title) { titled.insert(named) }
            if $0.role == "StaticText", let value = $0.value { labels.insert(value) }
            if $0.domClasses.contains(MeetClasses.speaking) { marked = true }
            if $0.domClasses.contains(MeetClasses.selfView) { selfView = true }
        }
        // A title that carries the name wins. Without one, the tile must show exactly one text.
        let name: String
        if titled.count == 1, let one = titled.first {
            name = one
        } else if titled.isEmpty, labels.count == 1, let one = labels.first, !one.isEmpty {
            name = one
        } else {
            return nil
        }
        return Tile(name: name, frame: node.frame, marked: marked, local: selfView, inGrid: inGrid)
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
