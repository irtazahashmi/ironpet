import Foundation

/// Finds and opens apps by name, for "open Safari". The Mac one asks NSWorkspace.
@MainActor
package protocol DesktopAppLauncher: AnyObject {
    func exists(_ name: String) -> Bool
    /// Opens or switches to the app and returns its name, or nil when there is none by that name.
    func open(_ name: String) async -> String?
}

/// The Mac desktop for the agent: it reads the front window and runs every call through `DesktopService`, so the privacy rules, the
/// password rule and the approval gate are the ones the `desktop_*` tools have. It only adds the ids, the marker position and the
/// mapping from the agent's tools to the service's calls.
@MainActor
package final class ServiceDesktopScreen: DesktopScreen {
    private let service: DesktopService
    private let launcher: DesktopAppLauncher
    private var registry = DesktopIdRegistry()
    private var items: [Int: DesktopTreeText.Item] = [:]
    private var window: DesktopRect?
    /// The last screenshot's size in pixels, to turn click_at's pixels into points.
    private var shot: DesktopShotMap?
    /// Points of wheel scroll for one "page".
    private static let linesPerPage = 12

    package init(service: DesktopService, launcher: DesktopAppLauncher) {
        self.service = service
        self.launcher = launcher
    }

    package var unavailable: String? { service.accessibilityProblem }

    package func appExists(_ name: String) -> Bool { launcher.exists(name) }

    package func reset() {
        registry = DesktopIdRegistry()
        items = [:]
        window = nil
        shot = nil
    }

    package func readTree() async -> DesktopTree {
        switch await service.readFront() {
        case .failure(let failure):
            return DesktopTree(text: failure.message, failure: failure.message)
        case .success(let front):
            let rendered = DesktopTreeText.render(front.tree, app: front.app.name, window: front.windowTitle, registry: registry)
            // Ids from earlier reads stay, so a call that names one still reaches its element while the window is the same.
            for (id, item) in rendered.items { items[id] = item }
            window = front.windowFrame
            return DesktopTree(text: rendered.text, count: rendered.lineCount)
        }
    }

    package func readLines(app: String?) async -> DesktopLines? {
        guard case .success(let front) = await service.readFront(app: app) else { return nil }
        return DesktopLines(app: front.app.bundleId.isEmpty ? front.app.name : front.app.bundleId, lines: DesktopReplyWatcher.textLines(in: front.tree))
    }

    package func target(of call: DesktopToolCall) async -> DesktopTarget {
        switch call.name {
        case "press", "click", "set_value", "focus":
            guard let id = call.elementID, let item = items[id] else { return DesktopTarget() }
            return DesktopTarget(point: await service.center(ofRef: item.ref), label: item.label, secure: item.secure)
        case "scroll":
            guard let id = call.elementID, let item = items[id] else { return DesktopTarget(point: window?.center) }
            return DesktopTarget(point: await service.center(ofRef: item.ref), label: item.label)
        case "click_at":
            return DesktopTarget(point: screenPoint(x: DesktopToolCall.number(call.args["x"]), y: DesktopToolCall.number(call.args["y"])))
        case "drag":
            if let id = DesktopToolCall.int(call.args["from_id"]), let item = items[id] {
                return DesktopTarget(point: await service.center(ofRef: item.ref), label: item.label)
            }
            return DesktopTarget(point: screenPoint(x: DesktopToolCall.number(call.args["from_x"]), y: DesktopToolCall.number(call.args["from_y"])))
        default:
            return DesktopTarget()
        }
    }

    /// A pixel of the last screenshot as a screen point.
    private func screenPoint(x: Double?, y: Double?) -> DesktopPoint? {
        guard let x, let y, let shot else { return nil }
        return shot.screenPoint(x: x, y: y)
    }

    /// The same pixel as points from the window's top-left corner, which the service's mouse calls take.
    private func windowPoint(x: Double?, y: Double?) -> (Double, Double)? {
        guard let x, let y, let shot else { return nil }
        let point = shot.windowPoint(x: x, y: y)
        return (point.x, point.y)
    }

    package func perform(_ call: DesktopToolCall, approved: Bool, ask: @escaping (String) async -> Bool) async -> DesktopToolResult {
        let declined = Flag()
        let approver: @Sendable (DesktopApproval) async -> Bool = { approval in
            if approved { return true }
            let yes = await ask(approval.title)
            if !yes { declined.set() }
            return yes
        }
        let result = await DesktopService.$approver.withValue(approver) { await self.run(call) }
        if declined.value, result.isError { var out = result; out.declined = true; return out }
        return result
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = false
        func set() { lock.lock(); stored = true; lock.unlock() }
        var value: Bool { lock.lock(); defer { lock.unlock() }; return stored }
    }

    private func run(_ call: DesktopToolCall) async -> DesktopToolResult {
        let args = call.args
        func fail(_ message: String) -> DesktopToolResult { DesktopToolResult(text: "error: \(message)", isError: true) }
        func ref(_ key: String = "id") -> String? { DesktopToolCall.int(args[key]).flatMap { items[$0]?.ref } }
        func unknown(_ key: String = "id") -> DesktopToolResult { fail("no element with id \(args[key] ?? "nil"). Use an id from the latest tree.") }
        guard let front = service.frontApp() else {
            if ["press", "set_value", "focus", "type_text", "key", "scroll", "click", "click_at", "drag", "screenshot"].contains(call.name) {
                return fail(DesktopTargetApp.nothingToControl)
            }
            return await runWithoutFront(call)
        }
        let app = front.bundleId.isEmpty ? front.name : front.bundleId
        switch call.name {
        case "press":
            guard let ref = ref() else { return unknown() }
            return await tool("desktop_press", ["ref": ref], done: "pressed [\(call.elementID ?? 0)]")
        case "click":
            guard let ref = ref() else { return unknown() }
            return await tool("desktop_click", ["ref": ref], done: "clicked [\(call.elementID ?? 0)]")
        case "focus":
            guard let ref = ref() else { return unknown() }
            return await tool("desktop_focus", ["ref": ref], done: "focused [\(call.elementID ?? 0)]")
        case "set_value":
            guard let ref = ref() else { return unknown() }
            let outcome = await tool("desktop_set_value", ["ref": ref, "text": args["text"] as? String ?? ""], done: "set [\(call.elementID ?? 0)]")
            guard !outcome.isError, args["submit"] as? Bool == true else { return outcome }
            return await tool("desktop_key", ["app": app, "key": "return"], done: outcome.text, how: outcome.how + " + return")
        case "type_text":
            let outcome = await tool(.typeFocused(app: app, text: args["text"] as? String ?? ""), done: "typed")
            guard !outcome.isError, args["submit"] as? Bool == true else { return outcome }
            return await tool("desktop_key", ["app": app, "key": "return"], done: outcome.text, how: outcome.how + " + return")
        case "key":
            return await tool("desktop_key", ["app": app, "key": args["combo"] as? String ?? ""], done: "pressed \(args["combo"] as? String ?? "")")
        case "scroll":
            let pages = DesktopToolCall.number(args["amount"]) ?? 1
            let lines = max(1, min(DesktopMouse.maxScrollLines, Int((pages * Double(Self.linesPerPage)).rounded())))
            var request: [String: Any] = ["direction": args["direction"] as? String ?? "down", "amount": lines]
            if let ref = ref() { request["ref"] = ref } else { request["app"] = app }
            return await tool("desktop_scroll", request, done: "scrolled \(request["direction"] ?? "")")
        case "click_at":
            guard let (x, y) = windowPoint(x: DesktopToolCall.number(args["x"]), y: DesktopToolCall.number(args["y"])) else {
                return fail("take a screenshot first")
            }
            return await tool("desktop_click", ["app": app, "x": x, "y": y], done: "clicked")
        case "drag":
            guard let from = dragEnd(args, "from"), let to = dragEnd(args, "to") else {
                return fail("give from_id or from_x and from_y, and to_id or to_x and to_y. Pixels need a screenshot first.")
            }
            let pixels = [("from_x", "from_y"), ("to_x", "to_y")].map { x, y in
                DesktopToolCall.number(args[x]).flatMap { px in DesktopToolCall.number(args[y]).map { DesktopPoint(x: px, y: $0) } }
            }
            let pixelPair = pixels[0].flatMap { a in pixels[1].map { (from: a, to: $0) } }
            return await tool(.drag(app: app, from: from, to: to, pixels: pixelPair), done: "drag sent. It is not confirmed that the app took it. Check the screenshot that follows.")
        case "screenshot":
            return await takeScreenshot(app: app)
        default:
            return await runWithoutFront(call)
        }
    }

    private func runWithoutFront(_ call: DesktopToolCall) async -> DesktopToolResult {
        let args = call.args
        switch call.name {
        case "open_app":
            let name = args["name"] as? String ?? ""
            guard let opened = await launcher.open(name) else { return DesktopToolResult(text: "error: no app named \"\(name)\"", isError: true) }
            return DesktopToolResult(text: "opened \(opened)", how: "opened app")
        case "open_url":
            var request: [String: Any] = ["url": args["url"] as? String ?? ""]
            if let browser = args["app"] as? String, !browser.isEmpty { request["browser"] = browser }
            return await tool("desktop_open_url", request, done: "opened \(args["url"] as? String ?? "")")
        case "wait":
            let seconds = min(3, max(0, DesktopToolCall.number(args["seconds"]) ?? 1))
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            return DesktopToolResult(text: "waited", how: "waited")
        default:
            return DesktopToolResult(text: "error: unknown tool \(call.name)", isError: true)
        }
    }

    private func dragEnd(_ args: [String: Any], _ side: String) -> DesktopDragEnd? {
        if let id = DesktopToolCall.int(args["\(side)_id"]) { return items[id].map { .ref($0.ref) } }
        guard let point = windowPoint(x: DesktopToolCall.number(args["\(side)_x"]), y: DesktopToolCall.number(args["\(side)_y"])) else { return nil }
        return .point(x: point.0, y: point.1)
    }

    private func takeScreenshot(app: String) async -> DesktopToolResult {
        let result = await service.call("desktop_screenshot", ["app": app])
        switch result {
        case .failure(let failure): return DesktopToolResult(text: "error: \(failure.message)", isError: true)
        case .success(.value): return DesktopToolResult(text: "error: no picture", isError: true)
        case .success(.image(let png, _)):
            // The frame is read when the picture is taken, not when the tree was read: the window may have moved since.
            let frame = await service.screenshotFrame() ?? window
            guard let size = Self.pngSize(png), let frame else {
                shot = nil
                return DesktopToolResult(text: "Screenshot of the front window.", image: png, how: "screenshot")
            }
            guard let map = DesktopShotMap(pixelWidth: size.width, pixelHeight: size.height, window: frame) else {
                shot = nil
                return DesktopToolResult(text: "Screenshot of the front window. Its size does not match the window, so click_at and drag cannot use its pixels. Use element ids.",
                                         image: png, how: "screenshot")
            }
            shot = map
            let note = "\(Int(size.width))x\(Int(size.height))"
            return DesktopToolResult(text: "Screenshot of the front window, \(note) pixels. click_at and drag use these pixel coordinates.", image: png, how: note)
        }
    }

    /// Width and height from a PNG's header, or nil for anything else.
    package static func pngSize(_ data: Data) -> (width: Double, height: Double)? {
        let bytes = [UInt8](data.prefix(24))
        guard bytes.count == 24, Array(bytes[1...3]) == [0x50, 0x4E, 0x47] else { return nil }
        func value(_ at: Int) -> Double { Double(bytes[at]) * 16_777_216 + Double(bytes[at + 1]) * 65_536 + Double(bytes[at + 2]) * 256 + Double(bytes[at + 3]) }
        return (value(16), value(20))
    }

    // MARK: Calling the service

    private enum Call {
        case tool(String, [String: Any])
        case typeFocused(app: String, text: String)
        case drag(app: String, from: DesktopDragEnd, to: DesktopDragEnd, pixels: (from: DesktopPoint, to: DesktopPoint)?)
    }

    private func tool(_ name: String, _ args: [String: Any], done: String, how: String? = nil) async -> DesktopToolResult {
        await tool(.tool(name, args), done: done, how: how)
    }

    private func tool(_ call: Call, done: String, how: String? = nil) async -> DesktopToolResult {
        let result: Result<DesktopOutput, DesktopService.Failure>
        switch call {
        case .tool(let name, let args): result = await service.call(name, args)
        case .typeFocused(let app, let text): result = await service.typeFocused(app: app, text: text)
        case .drag(let app, let from, let to, let pixels): result = await service.drag(app: app, from: from, to: to, pixels: pixels)
        }
        switch result {
        case .failure(let failure):
            return DesktopToolResult(text: "error: \(failure.message)", isError: true, declined: failure.message.contains("declined"))
        case .success(let output):
            var method = how ?? ""
            if how == nil, case .value(let value) = output, let info = value as? [String: Any], let action = info["action"] as? String { method = action }
            return DesktopToolResult(text: done, how: method)
        }
    }
}
