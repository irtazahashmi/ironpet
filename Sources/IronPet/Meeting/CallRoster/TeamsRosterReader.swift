import AppKit
import ApplicationServices
import IronPetKit

/// Reads the Microsoft Teams desktop app's windows through Accessibility and hands them to `TeamsRosterParser`.
///
/// Read-only: it copies attributes and presses nothing, and it does not set `AXManualAccessibility` or any other flag. A meeting
/// tile keeps its title, rectangle and the CSS classes of the groups inside it. `AXValue` is read only from a tile's name label
/// and only when the tile's title gives no name. Every other element keeps only its role, so chat text, shared content and field
/// values never leave Teams' process.
struct TeamsRosterReader: CallRosterReading {
    var bundleID: String { TeamsRosterParser.bundleID }

    /// What one read may spend. A Teams meeting window has a few hundred elements, tiles included.
    private static let maxNodes = 3_000
    private static let maxDepth = 40
    private static let walked: Set<String> = ["Window", "Group", "ScrollArea", "WebArea", "MenuItem", "SplitGroup"]

    func read() -> CallRoster? {
        guard AXIsProcessTrusted(),
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first, !app.isTerminated else { return nil }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.5)
        var budget = Self.maxNodes
        // A minimised window is not one the user is looking at, and Teams may keep a stale marker in it.
        let windows = AXCaptureSource.elements(element, "AXWindows")
            .filter { Self.flag($0, "AXMinimized") != true }
            .compactMap { Self.node($0, depth: 0, budget: &budget, inTile: false, nameKnown: true) }
        // A cut-off tree could hide a participant who is speaking, so a read that hit a limit is not a roster.
        guard budget >= 0 else { return nil }
        return TeamsRosterParser.parse(windows: windows)
    }

    private static func node(_ el: AXUIElement, depth: Int, budget: inout Int, inTile: Bool, nameKnown: Bool) -> CallNode? {
        guard depth <= maxDepth, budget > 0 else {
            budget = -1
            return nil
        }
        budget -= 1
        let role = AXCaptureSource.string(el, "AXRole").map { $0.hasPrefix("AX") ? String($0.dropFirst(2)) : $0 } ?? "?"
        var node = CallNode(role: role)
        var tile = inTile
        var known = nameKnown
        if role == "MenuItem" {
            node.title = AXCaptureSource.string(el, "AXTitle").flatMap { TeamsRosterParser.isTileTitle($0) ? $0 : nil }
            if let title = node.title, title.hasSuffix(TeamsRosterParser.remoteSuffix) {
                tile = true
                known = TeamsRosterParser.name(fromTitle: title) != nil
            }
        } else if role == "Image" {
            // In a two-person call the user's own tile is a floating image, not a menu item.
            node.title = AXCaptureSource.string(el, "AXTitle").flatMap { TeamsRosterParser.isTileTitle($0) ? $0 : nil }
        } else if role == "Group", tile {
            node.domClasses = classes(el)
        } else if role == "StaticText", tile, !known {
            node.value = AXCaptureSource.string(el, "AXValue")
        }
        if role == "MenuItem" || role == "Window" {
            if let origin = point(el, "AXPosition") { node.x = origin.x; node.y = origin.y }
            if let size = size(el, "AXSize") { node.width = size.width; node.height = size.height }
        }
        guard walked.contains(role) else { return node }
        for child in AXCaptureSource.elements(el, "AXChildren") {
            guard let converted = self.node(child, depth: depth + 1, budget: &budget, inTile: tile, nameKnown: known) else { break }
            node.children.append(converted)
        }
        return node
    }

    private static func classes(_ el: AXUIElement) -> [String] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, "AXDOMClassList" as CFString, &value) == .success, let value else { return [] }
        if let list = value as? [String] { return list }
        return (value as? String)?.split(separator: " ").map(String.init) ?? []
    }

    private static func flag(_ el: AXUIElement, _ name: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success, let number = value as? NSNumber else { return nil }
        return number.boolValue
    }

    private static func point(_ el: AXUIElement, _ name: String) -> CGPoint? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success, let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var result = CGPoint.zero
        return AXValueGetValue(value as! AXValue, .cgPoint, &result) ? result : nil
    }

    private static func size(_ el: AXUIElement, _ name: String) -> CGSize? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success, let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var result = CGSize.zero
        return AXValueGetValue(value as! AXValue, .cgSize, &result) ? result : nil
    }
}
