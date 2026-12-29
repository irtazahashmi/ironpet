import ApplicationServices
import Foundation
import IronPetCore

/// Text reading, selection and editing of the live adapter. A native text view answers AXValue, AXSelectedText and AXSelectedTextRange.
/// A WebKit editor (a mail body, a web editor) has no string AXValue, so its text is read and selected through text markers. An
/// attribute an app lacks gives nil or false, and the editor turns that into an error the model can read.
extension LiveDesktopAX {
    private func copy(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success ? value : nil
    }

    private func copy(_ el: AXUIElement, _ name: String, with parameter: CFTypeRef) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyParameterizedAttributeValue(el, name as CFString, parameter, &value) == .success ? value : nil
    }

    private func isSecureField(_ el: AXUIElement) -> Bool {
        (copy(el, "AXSubrole") as? String) == "AXSecureTextField" || (copy(el, "AXRole") as? String) == "AXSecureTextField"
    }

    private func range(from value: CFTypeRef?) -> NSRange? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .cfRange else { return nil }
        var found = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &found), found.location != kCFNotFound, found.location >= 0, found.length >= 0 else { return nil }
        return NSRange(location: found.location, length: found.length)
    }

    package func textContent(of element: DesktopElement) -> String? {
        guard let el = ax(element), !isSecureField(el) else { return nil }
        if let text = copy(el, "AXValue") as? String { return text }
        // No string value: a WebKit editor. Its whole text is the string of its own marker range.
        guard let whole = copy(el, "AXTextMarkerRangeForUIElement", with: el) else { return nil }
        return copy(el, "AXStringForTextMarkerRange", with: whole) as? String
    }

    package func selectedRange(of element: DesktopElement) -> NSRange? {
        guard let el = ax(element), !isSecureField(el) else { return nil }
        return range(from: copy(el, "AXSelectedTextRange"))
    }

    package func setSelectedRange(_ range: NSRange, on element: DesktopElement) -> Bool {
        guard let el = ax(element), !isSecureField(el) else { return false }
        if copy(el, "AXValue") is String || copy(el, "AXSelectedTextRange") != nil {
            var value = CFRange(location: range.location, length: range.length)
            guard let packed = AXValueCreate(.cfRange, &value) else { return false }
            return AXUIElementSetAttributeValue(el, "AXSelectedTextRange" as CFString, packed) == .success
        }
        guard let markers = markerRange(for: range, in: el) else { return false }
        return AXUIElementSetAttributeValue(el, "AXSelectedTextMarkerRange" as CFString, markers) == .success
    }

    package func selectedText(of element: DesktopElement) -> String? {
        guard let el = ax(element), !isSecureField(el) else { return nil }
        if let text = copy(el, "AXSelectedText") as? String { return text }
        guard let selected = copy(el, "AXSelectedTextMarkerRange") else { return nil }
        return copy(el, "AXStringForTextMarkerRange", with: selected) as? String
    }

    package func isEditableText(_ element: DesktopElement) -> Bool {
        guard let el = ax(element), !isSecureField(el) else { return false }
        if copy(el, "AXEditableAncestor") != nil || copy(el, "AXHighestEditableAncestor") != nil { return true }
        return isSettable("AXValue", on: element) || isSettable("AXSelectedText", on: element)
    }

    /// The marker range of `range`, counted from the start of the element's own text.
    private func markerRange(for range: NSRange, in el: AXUIElement) -> CFTypeRef? {
        guard let whole = copy(el, "AXTextMarkerRangeForUIElement", with: el),
              let start = copy(el, "AXStartTextMarkerForTextMarkerRange", with: whole),
              let base = (copy(el, "AXIndexForTextMarker", with: start) as? NSNumber)?.intValue,
              let first = copy(el, "AXTextMarkerForIndex", with: NSNumber(value: base + range.location)),
              let last = copy(el, "AXTextMarkerForIndex", with: NSNumber(value: base + range.location + range.length)) else { return nil }
        return copy(el, "AXTextMarkerRangeForUnorderedTextMarkers", with: [first, last] as CFArray)
    }
}
