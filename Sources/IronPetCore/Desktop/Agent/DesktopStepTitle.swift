import Foundation

/// Plain step titles for the capsule, derived from the tool call alone: no extra model call and nothing the model has to write.
/// Typed text, addresses past the host, and password fields never appear.
package enum DesktopStepTitle {
    package static let fallback = "Working on it"

    /// `label` is what the element shows. `secure` is a password field, which gets a generic title.
    package static func title(for call: DesktopToolCall, label: String = "", secure: Bool = false) -> String {
        let shown = secure ? "" : clean(label)
        switch call.name {
        case "open_app":
            let name = clean(call.args["name"] as? String ?? "")
            return name.isEmpty ? "Opening an app" : "Opening \(name)"
        case "open_url":
            let host = host(of: call.args["url"] as? String ?? "")
            return host.isEmpty ? "Opening a page" : "Opening \(host)"
        case "press", "click":
            return shown.isEmpty ? "Clicking a button" : "Clicking \u{201C}\(shown)\u{201D}"
        case "focus":
            return shown.isEmpty ? "Selecting a field" : "Selecting \u{201C}\(shown)\u{201D}"
        case "set_value", "type_text":
            if secure { return "Filling in a field" }
            return shown.isEmpty ? "Typing" : "Typing into \u{201C}\(shown)\u{201D}"
        case "edit_text":
            if secure { return "Filling in a field" }
            return shown.isEmpty ? "Editing the text" : "Editing \u{201C}\(shown)\u{201D}"
        case "read_text": return "Reading the text"
        case "system_key":
            switch DesktopSystemKeyAction.parse(call.args["name"] as? String ?? "") {
            case .success(let action): return Self.title(for: action)
            case .failure: return "Pressing a key"
            }
        case "key":
            let combos = DesktopKeyList.combos(of: call)
            if combos.count > 1 { return "Pressing \(combos.count) keys" }
            let combo = clean(combos.first ?? "")
            return combo.isEmpty ? "Pressing a key" : "Pressing \(combo)"
        case "scroll":
            let direction = (call.args["direction"] as? String) ?? "down"
            return "Scrolling \(["up", "down", "left", "right"].contains(direction) ? direction : "down")"
        case "click_at": return "Clicking on the screen"
        case "hover": return shown.isEmpty ? "Pointing at something" : "Pointing at \u{201C}\(shown)\u{201D}"
        case "show_menu": return shown.isEmpty ? "Opening a menu" : "Opening the menu of \u{201C}\(shown)\u{201D}"
        case "drag": return "Dragging"
        case "screenshot": return "Looking at the screen"
        case "capture": return DesktopCaptureText.stepTitle(label: call.args["label"] as? String)
        case "list_windows", "read_window": return "Looking at the windows"
        case "focus_window": return "Switching window"
        case "menu_bar": return "Opening a menu"
        case "draw": return "Showing you where"
        case "wait": return "Waiting"
        case "done": return "Finishing up"
        default: return fallback
        }
    }

    /// Only the host of an address: the path, query and login parts are never shown.
    static func host(of address: String) -> String {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = text.range(of: "://") { text = String(text[range.upperBound...]) }
        if let at = text.lastIndex(of: "@") { text = String(text[text.index(after: at)...]) }
        let end = text.firstIndex(where: { "/?#:".contains($0) }) ?? text.endIndex
        var host = String(text[..<end])
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return clean(host)
    }

    static func title(for action: DesktopSystemKeyAction) -> String {
        switch action {
        case .volumeUp: return "Turning the volume up"
        case .volumeDown: return "Turning the volume down"
        case .mute: return "Muting or unmuting"
        case .brightnessUp: return "Turning the brightness up"
        case .brightnessDown: return "Turning the brightness down"
        case .playPause: return "Playing or pausing"
        case .nextTrack: return "Next track"
        case .previousTrack: return "Previous track"
        case .appSwitcher: return "Switching app"
        case .spotlight: return "Opening Spotlight"
        case .missionControl: return "Opening Mission Control"
        }
    }

    private static func clean(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return flat.count > 40 ? String(flat.prefix(39)) + "\u{2026}" : flat
    }
}
