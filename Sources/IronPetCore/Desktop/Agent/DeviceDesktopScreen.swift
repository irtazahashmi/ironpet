import Foundation
import IronPetKit

/// The calls the voice agent makes to the tools of one paired desktop app. The server's `DeviceToolChannels` carries them; a test
/// replaces them with a fake. A call that the device may have run but never answered throws `.resultUnknown`, and a device with no open
/// channel throws `.notReachable`. Neither is sent again.
@MainActor
package protocol DeviceDesktopCalls: AnyObject {
    func call(_ name: String, _ arguments: [String: Any]) async throws -> DeviceDesktopReply
}

package struct DeviceDesktopReply: Sendable, Equatable {
    package var text: String
    package var isError: Bool
    package var images: [Data]

    package init(text: String, isError: Bool = false, images: [Data] = []) {
        self.text = text
        self.isError = isError
        self.images = images
    }
}

package enum DeviceDesktopFailure: Error, Equatable {
    case notReachable(device: String)
    case resultUnknown(device: String)
    case failed(String)

    /// The sentence the card shows when the connection to the computer is gone.
    package var lostText: String? {
        switch self {
        case .notReachable(let device), .resultUnknown(let device): return "The connection to \(device) dropped, so the request stopped."
        case .failed: return nil
        }
    }
}

/// The calls of one device over the server's tool channels.
@MainActor
package final class ChannelDeviceCalls: DeviceDesktopCalls {
    private let channels: DeviceToolChannels
    private let deviceID: String
    private let deviceName: String

    package init(channels: DeviceToolChannels, device: RemoteDevice) {
        self.channels = channels
        self.deviceID = device.id
        self.deviceName = device.name
    }

    package func call(_ name: String, _ arguments: [String: Any]) async throws -> DeviceDesktopReply {
        do {
            let (result, _) = try await channels.call(deviceID: deviceID, name: name, arguments: arguments, agent: "desktop-agent")
            return DeviceDesktopReply(text: result.text, isError: result.isError, images: result.images.compactMap { Data(base64Encoded: $0.data) })
        } catch let failure as RemoteFailure {
            switch failure.code {
            case "not_reachable": throw DeviceDesktopFailure.notReachable(device: deviceName)
            case "result_unknown": throw DeviceDesktopFailure.resultUnknown(device: deviceName)
            default: throw DeviceDesktopFailure.failed(failure.message)
            }
        }
    }
}

/// The desktop of a computer with the desktop app, as the voice agent drives it from a server on another computer. Every read and every
/// action is a call to that app's tools (`desktop_read`, `desktop_press`, ...), so Accessibility runs on the computer the user speaks to
/// and the server's own screen is never touched. Frames come back in that computer's display points, so the marker and the ink land where
/// the element is there.
///
/// A password field is never typed into or set, whatever the model asks: the read says which elements are secure, and this refuses
/// before a call goes out. The app refuses it too.
@MainActor
package final class DeviceDesktopScreen: DesktopScreen {
    private let device: DeviceDesktopCalls
    let registry = DesktopIdRegistry()
    var items: [Int: DesktopTreeText.Item] = [:]
    var frames: [String: DesktopRect] = [:]
    var focusedRef: String?
    var lastApp = ""
    var lastBundle = ""
    var lastWindow = ""
    var windowFrame: DesktopRect?
    var listing: [Int: (app: String, title: String)] = [:]
    private var lostText: String?
    /// What the last read said about Screen Recording on that computer. Nil before the first read: the pixel tools stay hidden until it says yes.
    var pictureAllowed: Bool?
    /// Where the pixels of the latest picture go on that computer's display. Nil without one.
    var pictureMap: DesktopPictureMap?
    var pictureFailure: String?
    var pictureLimit = DesktopImageLimits.claudeStandard
    var pointerPoint: DesktopPoint?
    var elementsOfLastRead: Set<Int> = []
    var hovering = false
    var menuOpen = false

    /// Shows the shapes of the `draw` tool, as `ServiceDesktopScreen.drawSink` does.
    package var drawSink: (([DesktopDrawShape]?, String?, DesktopRect?, String) -> Void)?
    /// Areas a drawing must stay out of, such as the confirmation pill.
    package var drawAvoid: () -> [DesktopRect] = { [] }
    /// The displays of the device's computer, from its last read.
    package private(set) var displays: [DesktopRect] = []
    /// Told once when the connection to the device is gone. The request stops and nothing is sent again.
    package var onLost: (String) -> Void = { _ in }

    package init(device: DeviceDesktopCalls) { self.device = device }

    package var unavailable: String? { nil }
    package var hasLostConnection: Bool { lostText != nil }

    /// Tools the model is never offered on a remote run: they save a recording on the server's computer, read with the server's own OCR
    /// or belong to the server's rules.
    package static let unsupportedTools: Set<String> = ["capture", "read_text", "edit_text", "trigger_rule"]
    /// The tools that need a picture of that computer's screen. They are offered only while it allows Screen Recording.
    package static let pictureTools: Set<String> = ["click_at", "element_at", "screenshot"]
    package var hiddenTools: Set<String> { pictureAllowed == true ? [] : Self.pictureTools }

    /// How the desktop app on Windows ends its answer for a window that runs as administrator, which ironpet cannot operate. The request
    /// stops with that sentence on the card, as it does for a lost connection: no other call can do what this one could not.
    package static let elevatedEnding = " runs as administrator, so ironpet cannot operate it."

    /// What the app answers for a window the privacy rules refuse. A remote run says what a local run says.
    package static let refusalText = "That window is private, so ironpet reads and operates nothing in it."

    /// The request ended: a hover gives the pointer back and an open menu is closed, on that computer.
    package func finish() async {
        if hovering {
            hovering = false
            _ = await send("desktop_pointer_back", [:])
        }
        if menuOpen {
            menuOpen = false
            _ = await send("desktop_close_menu", [:])
        }
    }

    package func userTookMouse() {
        guard hovering else { return }
        hovering = false
        Task { _ = await send("desktop_pointer_back", [:]) }
    }

    package func appExists(_ name: String) -> Bool { false }
    package func appNameContinues(_ name: String) -> Bool { false }

    package func reset() {
        items = [:]
        frames = [:]
        focusedRef = nil
        listing = [:]
        windowFrame = nil
        pictureMap = nil
        pointerPoint = nil
        elementsOfLastRead = []
    }

    // MARK: Calls

    /// One call. A lost connection is told once and ends every later call at once.
    func send(_ name: String, _ arguments: [String: Any]) async -> DeviceDesktopReply {
        if let lostText { return DeviceDesktopReply(text: lostText, isError: true) }
        do {
            let reply = try await device.call(name, arguments)
            if reply.isError, reply.text.hasSuffix(Self.elevatedEnding) {
                lostText = reply.text
                onLost(reply.text)
            }
            return reply
        } catch let failure as DeviceDesktopFailure {
            if let text = failure.lostText {
                lostText = text
                onLost(text)
                return DeviceDesktopReply(text: text, isError: true)
            }
            if case .failed(let message) = failure { return DeviceDesktopReply(text: message, isError: true) }
            return DeviceDesktopReply(text: "the call failed", isError: true)
        } catch {
            return DeviceDesktopReply(text: error.localizedDescription, isError: true)
        }
    }

    func result(_ reply: DeviceDesktopReply, how: String = "") -> DesktopToolResult {
        if reply.isError, reply.text == Self.refusalText { return DesktopToolResult(text: "error: " + ServiceDesktopScreen.privateWindowText, isError: true, how: how) }
        return DesktopToolResult(text: reply.isError ? "error: \(reply.text)" : reply.text, isError: reply.isError, how: how)
    }

    // MARK: Reading

    package struct Read: Equatable {
        package var app: String
        package var bundle: String
        package var window: String
        package var frame: DesktopRect?
        package var displays: [DesktopRect]
        package var tree: AXNode
        package var frames: [String: DesktopRect]
        package var focused: String?
        package var truncated: Bool
        /// Whether ironpet may take a picture of that computer's screen. Nil when the app does not say.
        package var screenRecording: Bool?
    }

    /// Parses the text of `desktop_read`. Nil when it is not that text.
    package static func parse(_ text: String) -> Read? {
        guard let object = DeviceDesktopJSON.object(text), let elements = object["elements"] as? [[String: Any]] else { return nil }
        func rect(_ value: Any?) -> DesktopRect? {
            guard let item = value as? [String: Any], let x = DesktopToolCall.number(item["x"]), let y = DesktopToolCall.number(item["y"]),
                  let width = DesktopToolCall.number(item["width"]), let height = DesktopToolCall.number(item["height"]) else { return nil }
            return DesktopRect(x: x, y: y, width: width, height: height)
        }
        var frames: [String: DesktopRect] = [:]
        var focused: String?
        var flat: [(depth: Int, node: AXNode)] = []
        for item in elements {
            let ref = item["ref"] as? String ?? ""
            let secure = item["secure"] as? Bool == true
            var node = AXNode(role: item["role"] as? String ?? "Group", subrole: secure ? "SecureTextField" : item["subrole"] as? String,
                              title: item["name"] as? String, value: secure ? nil : item["value"] as? String, focused: item["focused"] as? Bool == true)
            node.ref = ref
            node.actions = item["actions"] as? [String] ?? []
            if let frame = rect(item["frame"]) { frames[ref] = frame }
            if node.focused { focused = ref }
            flat.append((max(0, DesktopToolCall.int(item["depth"]) ?? 0), node))
        }
        guard !flat.isEmpty else { return nil }
        // Pre-order with depths: a node's children are the nodes after it that are one level deeper, up to the next node at its own depth.
        func build(_ index: inout Int) -> AXNode {
            let depth = flat[index].depth
            var node = flat[index].node
            index += 1
            while index < flat.count, flat[index].depth > depth { node.children.append(build(&index)) }
            return node
        }
        var index = 0
        let root = build(&index)
        return Read(app: object["app"] as? String ?? "", bundle: object["bundle"] as? String ?? "", window: object["window"] as? String ?? "",
                    frame: rect(object["frame"]), displays: (object["displays"] as? [Any] ?? []).compactMap(rect), tree: root, frames: frames,
                    focused: focused, truncated: object["truncated"] as? Bool == true, screenRecording: object["screen_recording"] as? Bool)
    }

    package func readTree() async -> DesktopTree {
        let reply = await send("desktop_read", [:])
        if reply.isError {
            if lostText != nil { return DesktopTree(text: reply.text, failure: reply.text) }
            if reply.text == Self.refusalText {
                pictureMap = nil
                return DesktopTree(text: ServiceDesktopScreen.privateWindowText, failure: ServiceDesktopScreen.privateWindowText, noApp: true)
            }
            // No app in front, no access, a private window: the client says which, in its own words.
            return DesktopTree(text: reply.text, failure: reply.text)
        }
        guard let read = Self.parse(reply.text) else {
            return DesktopTree(text: reply.text, count: 0, failure: nil, noApp: true)
        }
        let rendered = DesktopTreeText.render(read.tree, app: read.app, window: read.window, registry: registry)
        for (id, item) in rendered.items { items[id] = item }
        elementsOfLastRead = Set(rendered.items.keys)
        pictureAllowed = read.screenRecording == true
        frames.merge(read.frames) { _, new in new }
        focusedRef = read.focused
        lastApp = read.app
        lastBundle = read.bundle
        lastWindow = read.window
        windowFrame = read.frame
        if !read.displays.isEmpty { displays = read.displays }
        var text = rendered.text
        if read.truncated { text += "\nThe read stopped early, so the rest of the window is missing." }
        return DesktopTree(text: text, count: rendered.lineCount)
    }

    package func readChange() async -> DesktopChangeSnapshot? {
        let reply = await send("desktop_read", [:])
        guard !reply.isError, let read = Self.parse(reply.text) else { return nil }
        pictureAllowed = read.screenRecording == true
        let pixels = pictureAllowed == true ? await print() : nil
        return DesktopChangeSnapshot(app: read.bundle.isEmpty ? read.app : read.bundle, lines: DesktopWaitWatch.treeLines(in: read.tree), pixels: pixels)
    }

    package func frontWindowProbe() async -> DesktopFrontProbe? {
        // The ink's life rules look at the front window about once a second. `watch` keeps those looks out of the person's tool log and
        // leaves out the window title, which they do not use.
        let reply = await send("desktop_front", ["watch": true])
        guard !reply.isError, let object = DeviceDesktopJSON.object(reply.text), let app = object["app"] as? String, !app.isEmpty else { return nil }
        var frame: DesktopRect?
        if let item = object["frame"] as? [String: Any], let x = DesktopToolCall.number(item["x"]), let y = DesktopToolCall.number(item["y"]),
           let width = DesktopToolCall.number(item["width"]), let height = DesktopToolCall.number(item["height"]) {
            frame = DesktopRect(x: x, y: y, width: width, height: height)
        }
        let bundle = object["bundle"] as? String ?? ""
        return DesktopFrontProbe(app: bundle.isEmpty ? app : bundle, frame: frame, name: app)
    }

    // MARK: Targets

    package func target(of call: DesktopToolCall) async -> DesktopTarget {
        switch call.name {
        case "press", "click", "set_value", "focus":
            guard let id = call.elementID, let item = items[id] else { return DesktopTarget() }
            let frame = frames[item.ref]
            return DesktopTarget(point: frame?.center, label: item.label, secure: item.secure, frame: frame)
        case "type_text":
            // Text goes to the focused field. If that is a password field the confirmation says so.
            guard let ref = focusedRef, let id = items.first(where: { $0.value.ref == ref })?.key, let item = items[id] else { return DesktopTarget() }
            let frame = frames[ref]
            return DesktopTarget(point: frame?.center, label: item.label, secure: item.secure, frame: frame)
        case "scroll":
            guard let id = call.elementID, let item = items[id] else { return DesktopTarget(point: windowFrame?.center) }
            let frame = frames[item.ref]
            return DesktopTarget(point: frame?.center, label: item.label, secure: item.secure, frame: frame)
        default:
            return DesktopTarget()
        }
    }

    // MARK: Actions

    func ref(_ call: DesktopToolCall, _ key: String = "id") -> String? { DesktopToolCall.int(call.args[key]).flatMap { items[$0]?.ref } }

    /// Whether a key combination types a character: no command, control or option held, and not a key that only moves or confirms.
    private static func typesACharacter(_ combo: String) -> Bool {
        let parts = combo.lowercased().split(separator: "+").map(String.init)
        guard let key = parts.last else { return false }
        if parts.dropLast().contains(where: { ["cmd", "command", "ctrl", "control", "alt", "option", "opt"].contains($0) }) { return false }
        return !["return", "enter", "tab", "escape", "esc", "left", "right", "up", "down", "home", "end", "pageup", "pagedown"].contains(key)
    }

    private func isSecure(ref: String?) -> Bool {
        guard let ref else { return false }
        return items.values.contains { $0.ref == ref && $0.secure }
    }

    /// An element the model pressed, clicked or focused takes the keyboard focus before the next read says so. A password field that
    /// got it stays the focused field, so keys typed in the same turn are still refused.
    private func noteFocus(_ ref: String) {
        if isSecure(ref: ref) { focusedRef = ref }
    }

    package static let passwordRefusal = "error: that is a password field. ironpet never types into or sets a password field. Ask the user to type it."

    package func perform(_ call: DesktopToolCall, approved: Bool, ask: @escaping (String) async -> Bool) async -> DesktopToolResult {
        let args = call.args
        func fail(_ message: String) -> DesktopToolResult { DesktopToolResult(text: "error: \(message)", isError: true) }
        func unknown() -> DesktopToolResult { fail("no element with id \(args["id"] ?? "nil"). Use an id from the latest tree.") }
        let app = lastApp
        switch call.name {
        case "press":
            if let action = (args["action"] as? String)?.trimmingCharacters(in: .whitespaces), !action.isEmpty {
                return fail("running the action \(action) is not available on this computer. Press the element, or use another way.")
            }
            guard let ref = ref(call) else { return unknown() }
            let pressed = result(await send("desktop_press", ["ref": ref]), how: "pressed")
            if !pressed.isError { noteFocus(ref) }
            return pressed
        case "click":
            guard let ref = ref(call) else { return unknown() }
            var request: [String: Any] = ["ref": ref]
            if DesktopToolCall.int(args["count"]) == 2 { request["count"] = 2 }
            let clicked = result(await send("desktop_click", request), how: "clicked")
            if !clicked.isError { noteFocus(ref) }
            return clicked
        case "focus":
            guard let ref = ref(call) else { return unknown() }
            let focused = result(await send("desktop_focus", ["ref": ref]), how: "focused")
            if !focused.isError { noteFocus(ref) }
            return focused
        case "set_value":
            guard let ref = ref(call) else { return unknown() }
            if isSecure(ref: ref) { return DesktopToolResult(text: Self.passwordRefusal, isError: true) }
            let outcome = result(await send("desktop_set_value", ["ref": ref, "text": args["text"] as? String ?? ""]), how: "set")
            guard !outcome.isError, args["submit"] as? Bool == true else { return outcome }
            return result(await send("desktop_key", ["app": app, "key": "return"]), how: "set + return")
        case "type_text":
            guard let ref = focusedRef else { return fail("no field has the keyboard focus. Press or focus a text field first, then type.") }
            if isSecure(ref: ref) { return DesktopToolResult(text: Self.passwordRefusal, isError: true) }
            let outcome = result(await send("desktop_type", ["ref": ref, "text": args["text"] as? String ?? ""]), how: "typed")
            guard !outcome.isError, args["submit"] as? Bool == true else { return outcome }
            return result(await send("desktop_key", ["app": app, "key": "return"]), how: "typed + return")
        case "key":
            let parsed: DesktopKeyList.Parsed
            switch DesktopKeyList.parse(args) {
            case .failure(let problem): return fail(problem.message)
            case .success(let value): parsed = value
            }
            // A key that types a character goes to the focused field, so it is refused while the focused field is a password field.
            if let ref = focusedRef, isSecure(ref: ref), parsed.combos.contains(where: Self.typesACharacter) {
                return DesktopToolResult(text: Self.passwordRefusal, isError: true)
            }
            var last = DeviceDesktopReply(text: "")
            for (index, combo) in parsed.combos.enumerated() {
                if index > 0 { try? await Task.sleep(nanoseconds: UInt64(parsed.gapMs) * 1_000_000) }
                last = await send("desktop_key", ["app": app, "key": combo])
                if last.isError { return result(last) }
            }
            return result(last, how: parsed.combos.count == 1 ? "key" : "keys \(parsed.combos.count)")
        case "scroll":
            let pages = DesktopToolCall.number(args["amount"]) ?? 1
            let lines = max(1, min(20, Int((pages * 12).rounded())))
            var request: [String: Any] = ["direction": args["direction"] as? String ?? "down", "amount": lines]
            if let ref = ref(call) { request["ref"] = ref } else { request["app"] = app }
            return result(await send("desktop_scroll", request), how: "scrolled")
        case "open_app":
            return result(await send("desktop_open_app", ["name": args["name"] as? String ?? ""]), how: "opened app")
        case "open_url":
            var request: [String: Any] = ["url": args["url"] as? String ?? ""]
            if let browser = args["app"] as? String, !browser.isEmpty { request["browser"] = browser }
            return result(await send("desktop_open_url", request), how: "opened url")
        case "list_windows":
            return await listWindows()
        case "read_window":
            guard let named = windowNamed(args["window"]) else { return fail("window is a handle from list_windows, such as w2.") }
            let reply = await send("desktop_read", ["app": named.app, "window": named.title])
            guard !reply.isError else { return result(reply) }
            guard let read = Self.parse(reply.text) else { return DesktopToolResult(text: reply.text) }
            let rendered = DesktopTreeText.render(read.tree, app: read.app, window: read.window, registry: registry, heading: "Window")
            for (id, item) in rendered.items { items[id] = item }
            frames.merge(read.frames) { _, new in new }
            return DesktopToolResult(text: rendered.text, how: "read window")
        case "focus_window":
            guard let named = windowNamed(args["window"]) else { return fail("window is a handle from list_windows, such as w2.") }
            return result(await send("desktop_focus_window", ["app": named.app, "window": named.title]), how: "focused window")
        case "draw":
            return draw(call, app: app)
        case "click_at", "hover", "drag", "element_at", "show_menu", "menu_bar", "system_key", "screenshot":
            return await performPicture(call)
        default:
            return fail("\(call.name) is not available on this computer.")
        }
    }

    func windowNamed(_ value: Any?) -> (app: String, title: String)? {
        let text = (value as? String)?.lowercased().trimmingCharacters(in: .whitespaces) ?? ""
        guard text.hasPrefix("w"), let number = Int(text.dropFirst()) else { return nil }
        return listing[number]
    }

    private func listWindows() async -> DesktopToolResult {
        let reply = await send("desktop_windows", [:])
        guard !reply.isError else { return result(reply) }
        guard let list = DeviceDesktopJSON.array(reply.text) else {
            return DesktopToolResult(text: reply.text)
        }
        listing = [:]
        var lines: [String] = []
        for (index, item) in list.enumerated() {
            let handle = index + 1
            let app = item["app"] as? String ?? ""
            let title = item["title"] as? String ?? ""
            listing[handle] = (app, title)
            lines.append("w\(handle) \(app)\(title.isEmpty ? "" : " - \(title)")\(item["front"] as? Bool == true ? " (front)" : "")")
        }
        return DesktopToolResult(text: lines.isEmpty ? "No windows are open." : lines.joined(separator: "\n"), how: "listed windows")
    }

    private func draw(_ call: DesktopToolCall, app: String) -> DesktopToolResult {
        var framesByID: [Int: DesktopRect] = [:]
        var secure = Set<Int>()
        for id in DesktopDraw.ids(in: call.args) {
            guard let item = items[id] else { continue }
            if item.secure { secure.insert(id) }
            if let frame = frames[item.ref] { framesByID[id] = frame }
        }
        let place = DesktopDraw.Place(frames: framesByID, secure: secure, pixel: { [pictureMap] x, y in pictureMap?.point(x: x, y: y) }, avoid: drawAvoid())
        switch DesktopDraw.resolve(call.args, in: place) {
        case .clear:
            drawSink?(nil, nil, windowFrame, app)
            return DesktopToolResult(text: "cleared the drawing", how: "draw")
        case .failure(let message):
            return DesktopToolResult(text: "error: \(message)", isError: true)
        case .draw(let shapes, let message, let notes):
            drawSink?(shapes, message, windowFrame, app)
            var said = shapes.isEmpty ? "" : "drew \(shapes.count) shape\(shapes.count == 1 ? "" : "s")."
            if message != nil { said += (said.isEmpty ? "" : " ") + "showed the message." }
            return DesktopToolResult(text: said + (notes.isEmpty ? "" : " " + notes.joined(separator: " ")), how: "draw")
        }
    }
}
