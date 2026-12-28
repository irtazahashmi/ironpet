import AppKit
import ApplicationServices
import IronPetKit
import IronPetMacServer

/// Reads the Google Meet call page in Chrome through Accessibility and hands it to `MeetRosterParser`.
///
/// Read-only except for one switch. A window is read only when its title, the title of its active tab, is the Meet call page, so a
/// Meet tab in the background, another tab and another window are never walked. The walk skips the tab strip, the toolbar and the
/// address bar. A group keeps its CSS classes, and nothing else keeps text: `AXValue` is read only from a static text inside a tile
/// whose buttons have not already given the name, and a title only when it names a person. Chat, captions and the People panel are
/// not inside a tile, so their text never leaves Chrome's process.
///
/// Chrome builds a page tree only for a client that asks. The first three dumps of the real call were readable before anything set
/// `AXManualAccessibility`, but another app may have set it, so the reader sets that one flag, and only when the Meet page it found
/// has no content. It never sets `AXEnhancedUserInterface`.
package final class MeetRosterReader: CallRosterReading {
    package var bundleID: String { MeetRosterParser.bundleID }

    /// What one read may spend. A call with a few people is a few hundred elements, and the People panel and chat add some.
    private static let maxNodes = 4_000
    private static let maxDepth = 60
    /// Where a tile can be and where the Meet page can be. The tab strip, toolbar and address bar are never entered.
    private static let skippedForPage: Set<String> = ["AXTabGroup", "AXToolbar", "AXTextField", "AXTextArea", "AXMenuBar"]
    private var askedForTree = false

    package init() {}

    /// The state of one tile while its subtree is walked. `known` turns true when a button's title gives the name.
    private final class TileScope { var known = false }

    package func read() -> CallRoster? {
        guard AXIsProcessTrusted(),
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first, !app.isTerminated else { return nil }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.5)
        var budget = Self.maxNodes
        var pages: [CallNode] = []
        var empty = false
        // A minimised window is not one the user is looking at, and Meet may keep a stale marker in it.
        for window in AXCaptureSource.elements(element, "AXWindows") where CallRosterAX.flag(window, "AXMinimized") != true {
            guard let title = AXCaptureSource.string(window, "AXTitle"), MeetRosterParser.isCallWindowTitle(title),
                  let area = Self.webArea(window, depth: 0) else { continue }
            guard let page = Self.node(area, depth: 0, budget: &budget, scope: nil) else { break }
            if page.children.isEmpty { empty = true }
            pages.append(page)
        }
        if empty, !askedForTree {
            askedForTree = true
            AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        // A cut-off tree could hide a participant who is speaking, so a read that hit a limit is not a roster.
        guard budget >= 0 else { return nil }
        return MeetRosterParser.parse(windows: pages)
    }

    /// The first web area below a window, not looking into the tab strip, toolbar or address bar.
    private static func webArea(_ el: AXUIElement, depth: Int) -> AXUIElement? {
        let role = AXCaptureSource.string(el, "AXRole") ?? ""
        if role == "AXWebArea" { return el }
        guard depth < 25, !skippedForPage.contains(role) else { return nil }
        for child in AXCaptureSource.elements(el, "AXChildren") {
            if let found = webArea(child, depth: depth + 1) { return found }
        }
        return nil
    }

    private static func node(_ el: AXUIElement, depth: Int, budget: inout Int, scope: TileScope?) -> CallNode? {
        guard depth <= maxDepth, budget > 0 else {
            budget = -1
            return nil
        }
        budget -= 1
        let role = AXCaptureSource.string(el, "AXRole").map { $0.hasPrefix("AX") ? String($0.dropFirst(2)) : $0 } ?? "?"
        var node = CallNode(role: role)
        var inner = scope
        switch role {
        case "WebArea":
            node.title = AXCaptureSource.string(el, "AXTitle").flatMap { $0.hasPrefix(MeetRosterParser.pageTitlePrefix) ? $0 : nil }
            setFrame(&node, el)
        case "Group":
            node.domClasses = CallRosterAX.classes(el)
            if MeetRosterParser.startsTile(node.domClasses) {
                inner = TileScope()
                setFrame(&node, el)
            }
        case "Button", "PopUpButton":
            if let scope, let title = AXCaptureSource.string(el, "AXTitle"), MeetRosterParser.name(fromTitle: title) != nil {
                node.title = title
                scope.known = true
            }
        case "StaticText":
            if let scope, !scope.known { node.value = AXCaptureSource.string(el, "AXValue") }
        default:
            break
        }
        guard role == "WebArea" || role == "Group" else { return node }
        for child in AXCaptureSource.elements(el, "AXChildren") {
            guard let converted = self.node(child, depth: depth + 1, budget: &budget, scope: inner) else { break }
            node.children.append(converted)
        }
        return node
    }

    private static func setFrame(_ node: inout CallNode, _ el: AXUIElement) {
        if let origin = CallRosterAX.point(el, "AXPosition") { node.x = origin.x; node.y = origin.y }
        if let size = CallRosterAX.size(el, "AXSize") { node.width = size.width; node.height = size.height }
    }
}
