import AppKit
import ApplicationServices
import IronPetKit
import IronPetMacServer

/// Reads the Zoom desktop app's windows through Accessibility and hands them to `ZoomRosterParser`. Teams and Meet get their own
/// reader next to this one, each with its own parser in IronPetKit.
///
/// Read-only: it copies attributes and presses nothing. A control or tile keeps its description and rectangle. Every other element
/// keeps only its role, so chat text, shared content and field values never leave Zoom's process.
package struct ZoomRosterReader: CallRosterReading {
    package init() {}

    package var bundleID: String { ZoomRosterParser.bundleID }

    /// What one read may spend. A Zoom meeting window has well under 200 elements.
    private static let maxNodes = 1_500
    private static let maxDepth = 12

    package func read() -> CallRoster? {
        guard AXIsProcessTrusted(),
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first, !app.isTerminated else { return nil }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.5)
        var budget = Self.maxNodes
        let windows = AXCaptureSource.elements(element, "AXWindows").compactMap { Self.node($0, depth: 0, budget: &budget) }
        // A cut-off tree could hide a participant who is speaking, so a read that hit a limit is not a roster.
        guard budget >= 0 else { return nil }
        return ZoomRosterParser.parse(windows: windows)
    }

    private static func node(_ el: AXUIElement, depth: Int, budget: inout Int) -> CallNode? {
        guard depth <= maxDepth, budget > 0 else {
            budget = -1
            return nil
        }
        budget -= 1
        let role = AXCaptureSource.string(el, "AXRole").map { $0.hasPrefix("AX") ? String($0.dropFirst(2)) : $0 } ?? "?"
        var node = CallNode(role: role, identifier: AXCaptureSource.string(el, "AXIdentifier"))
        if role == "TabGroup" || role == "Button" { node.description = AXCaptureSource.string(el, "AXDescription") }
        if role == "TabGroup" || role == "Window" {
            if let origin = point(el, "AXPosition") { node.x = origin.x; node.y = origin.y }
            if let size = size(el, "AXSize") { node.width = size.width; node.height = size.height }
        }
        // A tile's children are its name button and image. Text, fields and web content are not walked.
        guard role == "Window" || role == "Group" || role == "SplitGroup" || role == "TabGroup" || role == "ScrollArea" else { return node }
        for child in AXCaptureSource.elements(el, "AXChildren") {
            guard let converted = self.node(child, depth: depth + 1, budget: &budget) else { break }
            node.children.append(converted)
        }
        return node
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
