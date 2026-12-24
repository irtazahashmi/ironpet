import Foundation

/// How a fast-path command is checked, with no model call: after the command the agent waits once for the screen to settle and
/// compares what it sees with what the command should have done. A command whose effect the screen cannot show says so.
package enum DesktopFastCheck {
    package enum Kind: Equatable {
        /// The picture changed between the first and the last print of the settle.
        case screenChanged
        /// The app named is in front (Finder with a window titled as the folder for `open_folder`). `""` is any app, as for `open_url`,
        /// whose browser the model may not have named: the front window's title must then differ from before.
        case front(String)
        /// The focused field shows the typed text.
        case focusedValue(String)
        /// The volume key's read-back, which the key tool already checks and reports as an error when the volume did not move.
        case volume
        /// Copy, select all and media keys leave nothing to see.
        case notVisible
    }

    /// What the agent saw before and after the commands.
    package struct Observation: Equatable {
        package var beforeApp = ""
        package var beforeWindow = ""
        package var afterApp = ""
        package var afterWindow = ""
        /// The first and the last print of the settle differ. Nil when there is no picture source.
        package var pictureChanged: Bool?
        /// The tree changed between the two reads.
        package var treeChanged = false
        /// The tree text after the commands, or nil when it could not be read.
        package var tree: String?
        /// The tool itself confirmed the effect (a scroll whose view probe saw the content move).
        package var toolConfirmed = false

        package init() {}
    }

    package struct Verdict: Equatable {
        package var result: DesktopEndCheck.Result
        /// What is off, for a failed check, as the end of "Not done: ".
        package var problem: String?
    }

    private static let notVisibleKeys: Set<String> = ["cmd+c", "cmd+a", "command+c", "command+a"]

    package static func kind(for call: DesktopToolCall) -> Kind {
        switch call.name {
        case "scroll": return .screenChanged
        case "key":
            let combo = ((call.args["combo"] as? String) ?? "").lowercased().replacingOccurrences(of: " ", with: "")
            return notVisibleKeys.contains(combo) ? .notVisible : .screenChanged
        case "system_key":
            let name = (call.args["name"] as? String) ?? ""
            switch DesktopSystemKeyAction.parse(name) {
            case .success(let action):
                switch action {
                case .volumeUp, .volumeDown, .mute: return .volume
                case .appSwitcher, .spotlight, .missionControl: return .screenChanged
                case .brightnessUp, .brightnessDown, .playPause, .nextTrack, .previousTrack: return .notVisible
                }
            case .failure: return .notVisible
            }
        case "open_app": return .front((call.args["name"] as? String) ?? "")
        case "open_folder": return .front("Finder")
        case "open_url": return .front((call.args["app"] as? String) ?? "")
        case "type_text": return .focusedValue((call.args["text"] as? String) ?? "")
        default: return .notVisible
        }
    }

    /// The verdict for one command. `folder` names the folder `open_folder` opened, for the front window's title.
    package static func evaluate(_ kind: Kind, call: DesktopToolCall, folder: String? = nil, _ seen: Observation) -> Verdict {
        switch kind {
        case .notVisible:
            return Verdict(result: .notRun, problem: nil)
        case .volume:
            // The tool reported an error when the volume did not move, so a command that got here moved it.
            return Verdict(result: .passed, problem: nil)
        case .screenChanged:
            if seen.toolConfirmed { return Verdict(result: .passed, problem: nil) }
            // A scroll that nothing confirmed is not reported as done, whether or not there is a picture to look at.
            if call.name == "scroll" {
                let shown = seen.pictureChanged == true || seen.treeChanged
                return shown ? Verdict(result: .passed, problem: nil) : Verdict(result: .failed, problem: failedText(call))
            }
            guard let changed = seen.pictureChanged else {
                return seen.treeChanged ? Verdict(result: .passed, problem: nil) : Verdict(result: .notRun, problem: nil)
            }
            if changed || seen.treeChanged { return Verdict(result: .passed, problem: nil) }
            return Verdict(result: .failed, problem: failedText(call))
        case .front(let name):
            if call.name == "open_folder" {
                let wanted = (folder ?? "").lowercased()
                let ok = seen.afterApp == "Finder" && (wanted.isEmpty || seen.afterWindow.lowercased().contains(wanted))
                return ok ? Verdict(result: .passed, problem: nil) : Verdict(result: .failed, problem: failedText(call, folder: folder))
            }
            if call.name == "open_url" && name.isEmpty {
                let moved = seen.afterWindow != seen.beforeWindow || seen.afterApp != seen.beforeApp
                return moved ? Verdict(result: .passed, problem: nil) : Verdict(result: .failed, problem: failedText(call))
            }
            let front = seen.afterApp.lowercased()
            let wanted = name.lowercased()
            let ok = wanted.isEmpty ? !front.isEmpty : (front.contains(wanted) || wanted.contains(front) && !front.isEmpty)
            return ok ? Verdict(result: .passed, problem: nil) : Verdict(result: .failed, problem: failedText(call))
        case .focusedValue(let text):
            guard let tree = seen.tree else { return Verdict(result: .notRun, problem: nil) }
            return tree.contains(text) ? Verdict(result: .passed, problem: nil) : Verdict(result: .failed, problem: failedText(call))
        }
    }

    /// What is off, for "Not done: ".
    package static func failedText(_ call: DesktopToolCall, folder: String? = nil) -> String {
        switch call.name {
        case "scroll": return "the page did not move."
        case "open_folder": return "Finder did not show \((folder ?? (call.args["name"] as? String) ?? "the folder").capitalized)."
        case "type_text": return "the field does not show the typed text."
        case "open_app": return "\((call.args["name"] as? String) ?? "the app") did not come to the front."
        case "open_url": return "the browser window did not change."
        default: return "nothing changed on screen."
        }
    }

    /// The line of a passed or unchecked command: `passed` is the short line ("Scrolled down."), and the unchecked form drops its period.
    package static func uncheckedLine(_ passed: String) -> String {
        let base = passed.hasSuffix(".") ? String(passed.dropLast()) : passed
        return base + ", but I could not check it on screen."
    }

    /// Short lines for commands the agent has no sentence for: "Copied", "Pressed the key" and so on.
    package static func shortLine(for call: DesktopToolCall) -> String {
        switch call.name {
        case "key":
            let combo = ((call.args["combo"] as? String) ?? "").lowercased().replacingOccurrences(of: " ", with: "")
            if combo == "cmd+c" || combo == "command+c" { return "Copied." }
            if combo == "cmd+a" || combo == "command+a" { return "Selected all." }
            return "Pressed the key."
        case "system_key":
            let name = ((call.args["name"] as? String) ?? "").replacingOccurrences(of: "_", with: " ")
            return name.isEmpty ? "Pressed the key." : name.prefix(1).uppercased() + name.dropFirst() + "."
        default: return "Done."
        }
    }
}
