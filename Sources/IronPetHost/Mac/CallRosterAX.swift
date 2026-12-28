import AppKit
import ApplicationServices

/// Attribute reads that the call-window readers share. Each one copies a single attribute and changes nothing.
package enum CallRosterAX {
    package static func classes(_ el: AXUIElement) -> [String] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, "AXDOMClassList" as CFString, &value) == .success, let value else { return [] }
        if let list = value as? [String] { return list }
        return (value as? String)?.split(separator: " ").map(String.init) ?? []
    }

    package static func flag(_ el: AXUIElement, _ name: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success, let number = value as? NSNumber else { return nil }
        return number.boolValue
    }

    package static func point(_ el: AXUIElement, _ name: String) -> CGPoint? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success, let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var result = CGPoint.zero
        return AXValueGetValue(value as! AXValue, .cgPoint, &result) ? result : nil
    }

    package static func size(_ el: AXUIElement, _ name: String) -> CGSize? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success, let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var result = CGSize.zero
        return AXValueGetValue(value as! AXValue, .cgSize, &result) ? result : nil
    }
}
