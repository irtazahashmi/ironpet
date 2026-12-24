import Foundation

/// Finds and opens apps by name, for "open the browser". The Mac one asks NSWorkspace.
@MainActor
package protocol DesktopAppLauncher: AnyObject {
    func exists(_ name: String) -> Bool
    /// Another app's normalized name starts with this one and is longer.
    func nameContinues(_ name: String) -> Bool
    /// Opens or switches to the app and returns its name, or nil when there is none by that name.
    func open(_ name: String) async -> String?
    /// Like `open`, but says why nothing opened: several apps match the name, or none does and these are the closest.
    func openResult(_ name: String) async -> DesktopAppOpen
    /// Brings a running process to the front: shows it, restores a minimised window, and gives it a window when it has none.
    func bringToFront(pid: Int32, name: String) async -> DesktopAppOpen
    /// The user's home folder.
    var homeFolder: URL { get }
    /// The names of the directories directly in the home folder.
    func homeDirectories() -> [String]
    /// Shows the folder in Finder. False when it did not open.
    func openFolder(_ url: URL) async -> Bool
}

package enum DesktopAppOpen: Equatable {
    case opened(String)
    case ambiguous([String])
    case notFound(closest: [String])
    /// The app exists but did not open or did not come to the front. The text says why, in plain words.
    case couldNotOpen(String)
}

extension DesktopAppLauncher {
    package var homeFolder: URL { FileManager.default.homeDirectoryForCurrentUser }
    package func homeDirectories() -> [String] {
        let keys: [URLResourceKey] = [.isDirectoryKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: homeFolder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
        return urls.filter { (try? $0.resourceValues(forKeys: Set(keys)).isDirectory) == true }.map(\.lastPathComponent)
    }
    package func openFolder(_ url: URL) async -> Bool { false }
    package func nameContinues(_ name: String) -> Bool { false }
    package func openResult(_ name: String) async -> DesktopAppOpen {
        if let opened = await open(name) { return .opened(opened) }
        return .notFound(closest: [])
    }
    package func bringToFront(pid: Int32, name: String) async -> DesktopAppOpen { .couldNotOpen("\(name) cannot be brought to the front from here.") }
}

/// The Mac desktop for the agent: it reads the front window and runs every call through `DesktopService`, so the privacy rules, the
/// password rule and the approval gate are the ones the `desktop_*` tools have. It only adds the ids, the marker position and the
/// mapping from the agent's tools to the service's calls.
@MainActor
package final class ServiceDesktopScreen: DesktopScreen {
    package let service: DesktopService
    private let launcher: DesktopAppLauncher
    var registry = DesktopIdRegistry()
    /// How the pixels of the latest current-screen picture map to screen points (`DesktopPictureMap`). Nil before the first picture.
    var pictureMap: DesktopPictureMap?
    /// Whether the screen block carries the element list (`desktopControl.elementList`). Read at every block, so a change applies at the next step.
    package var elementListOn: () -> Bool = { true }
    var items: [Int: DesktopTreeText.Item] = [:]
    private var typedIntoSearchFlag = false
    /// The last element a focus, click or press reached was a search field, so typed text goes into it.
    private var searchFocused = false
    package var typedIntoSearch: Bool { typedIntoSearchFlag }
    /// The ids of the latest read of the front window. `items` keeps older ones, so a search of the window must not use it whole.
    var lastRead: Set<Int> = []
    private var window: DesktopRect?
    /// Shows the shapes of the `draw` tool on the overlay, or clears it (nil). It also gets the window they were drawn on and its app, so
    /// the drawing can clear when that window moves or goes away.
    package var drawSink: (([DesktopDrawShape]?, String?, DesktopRect?, String) -> Void)?
    /// Areas a drawing must stay out of, such as the confirmation pill.
    package var drawAvoid: () -> [DesktopRect] = { [] }
    /// The last screenshot's size in pixels, to turn click_at's pixels into points.
    var shot: DesktopShotMap?
    /// The part of the screen the model keeps at full resolution (part AY). It is cleared by `reset`, a redirect, and the checks of
    /// `workingRegionBlock` when its window or display changed.
    var workingRegion: DesktopWorkingRegion?
    /// Whether the Helper log line of the region was written since it was set.
    var regionAnnounced = false
    /// The app of the last window screenshot, so click_at and drag land in the window the picture shows, not the front one. Nil for a
    /// picture of a display, which cannot be clicked.
    var shotApp: String?
    /// The title of the window the last picture shows, so click_at and drag name that window and not the app's focused one.
    var shotWindow: String?
    /// The window each element id was read from, so an id from one window is never used as if it were in another.
    private var itemTag: [Int: String] = [:]
    var listing: [Int: DesktopWindowListing] = [:]
    /// Points of wheel scroll for one "page".
    private static let linesPerPage = 12

    /// Waits between the checks of whether a scroll moved the view. A test replaces it so it does not sleep.
    package var pause: (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1e9)) }
    /// How long a scroll may take to show, and how often it is checked. A browser scrolls smoothly, so its frames move for a while.
    private static let moveWait = 0.6
    private static let movePoll = 0.1

    package init(service: DesktopService, launcher: DesktopAppLauncher) {
        self.service = service
        self.launcher = launcher
    }

    package var unavailable: String? { service.accessibilityProblem }

    package func clearWorkingRegion() { workingRegion = nil }

    package func appExists(_ name: String) -> Bool { launcher.exists(name) }
    package func appNameContinues(_ name: String) -> Bool { launcher.nameContinues(name) }

    package func actionFinished(at time: Date) { service.actionClock.mark(time) }

    package func reset() {
        typedIntoSearchFlag = false
        searchFocused = false
        service.actionClock.reset()
        registry = DesktopIdRegistry()
        items = [:]
        window = nil
        shot = nil
        shotApp = nil
        shotWindow = nil
        workingRegion = nil
        itemTag = [:]
        listing = [:]
        Task { [service] in
            await service.closeMenu()
            await service.endHover()
        }
    }

    /// An element's window: its app and window title as read.
    private static func tag(_ app: CaptureApp, _ title: String) -> String { "\(app.pid)|\(title)" }

    package func readTree() async -> DesktopTree {
        switch await service.readFront(withActions: true) {
        case .failure(let failure):
            if failure.message == DesktopTargetApp.nothingToControl {
                return DesktopTree(text: "No app is in front, so there is no window to read. open_app, open_url, list_windows, menu_bar and answers work. "
                                   + "Actions on a window (press, click, type, key, scroll, screenshot) return an error until an app is open.",
                                   failure: failure.message, noApp: true)
            }
            if failure.refusedByPrivacy {
                // The privacy rules refused the window. The model learns only that, never the app, the title or the rule, and the request
                // still runs: hand_over, open_app and open_url need no window. Every action on the window stays refused by the service.
                return DesktopTree(text: Self.privateWindowText, failure: Self.privateWindowText, noApp: true)
            }
            return DesktopTree(text: failure.message, failure: failure.message)
        case .success(let front):
            let rendered = DesktopTreeText.render(front.tree, app: front.app.name, window: front.windowTitle, registry: registry)
            // Ids from earlier reads stay, so a call that names one still reaches its element while the window is the same.
            for (id, item) in rendered.items { items[id] = item; itemTag[id] = Self.tag(front.app, front.windowTitle) }
            window = front.windowFrame
            lastRead = Set(rendered.items.keys)
            if let note = front.note { return DesktopTree(text: rendered.text + "\n" + note, count: 0) }
            return DesktopTree(text: rendered.text, count: rendered.lineCount)
        }
    }

    package func windowChanged(first: DesktopPixelPrint?, last: DesktopPixelPrint?) async -> Bool? {
        guard let first, let last else { return nil }
        let result = await service.windowPrintChange(first: first, last: last, region: workingRegion?.rect)
        windowTrace = result.trace
        return result.changed
    }

    /// What the last `openEditStillOpen` saw: the id lookup, the front read and the decision. The agent writes it to the Helper log.
    package private(set) var openEditTrace = ""
    package private(set) var openEditCause = ""
    package private(set) var openEditNote = ""
    package private(set) var windowTrace = ""

    package func frontAppNote() async -> String {
        guard case .success(let front) = await service.readFront(withActions: false) else { return "" }
        return DesktopAppNotes.note(for: front.app.bundleId) ?? ""
    }

    package func openEditStillOpen(id: Int?) async -> Bool {
        var trace = "id \(id.map(String.init) ?? "none")"
        defer { openEditTrace = trace }
        openEditCause = ""
        openEditNote = ""
        guard case .success(let front) = await service.readFront(withActions: false) else { trace += "; front read failed"; return false }
        let nodes = DesktopSendGuard.preorder(front.tree)
        trace += "; front read \(front.app.name) / \"\(front.windowTitle)\" with \(nodes.count) nodes"
        let target: AXNode?
        if let id {
            // An element's ref hashes its content, so a value just typed gives the same field a new ref. The field is found again by its
            // role and label, which the edit does not change.
            guard let old = items[id] else { trace += "; id not in the item list"; return false }
            let rendered = DesktopTreeText.render(front.tree, app: front.app.name, window: front.windowTitle, registry: registry)
            let sameKind = rendered.items.values.filter { $0.role == old.role && $0.label == old.label }
            trace += "; looked for \(old.role) \"\(old.label)\", \(sameKind.count) found"
            let match = sameKind.first { $0.ref == old.ref } ?? sameKind.first
            target = match.flatMap { found in nodes.first { $0.ref == found.ref } }
        } else {
            target = nodes.first { $0.focused && ($0.role == "TextField" || $0.role == "TextArea" || $0.role == "ComboBox" || $0.role == "DateTimeArea") }
            trace += "; focused field \(target == nil ? "none" : "found")"
        }
        guard let target else { trace += "; field not in the front read"; return false }
        let open = DesktopSendGuard.opensEditGuard(app: front.app, ownBundleId: "", windowTitle: front.windowTitle, root: front.tree, target: target)
        trace += "; guard says \(open ? "open" : "not an edit")"
        if open {
            let name = items[id ?? -1]?.label ?? (target.title ?? target.description ?? target.value ?? "")
            let field = name.isEmpty ? "The field" : "The field \(name)"
            openEditCause = "\(field)\(id.map { " (id \($0))" } ?? "") in \(front.app.name) is still being edited, so the change is not saved yet."
            openEditNote = DesktopAppNotes.note(for: front.app.bundleId) ?? ""
        }
        return open
    }

    package func scrollAreaStates() async -> [DesktopEndGuard.ScrollArea] {
        // Read again, so the refs are those of the window as it is now, then ask each scroll area of the latest read for its bar.
        _ = await readTree()
        var found: [DesktopEndGuard.ScrollArea] = []
        for id in lastRead.sorted() {
            guard let item = items[id], item.role == "ScrollArea", let position = await service.scrollPosition(ofRef: item.ref) else { continue }
            found.append(DesktopEndGuard.ScrollArea(id: id, name: item.label, position: position))
        }
        return found
    }

    /// What the model reads for a window the privacy rules refuse. It names neither the app nor the window.
    package static let privateWindowText = "The window in front is private, so it cannot be read or used. hand_over, open_app and open_url work."

    package func handoverContext(with: DesktopHandoverWith) async -> DesktopHandoverContext? {
        await service.handoverContext(selection: with != .window, picture: with == .picture)
    }

    package func finish() async {
        await service.closeMenu()
        await service.endHover()
        service.restoreClipboard()
    }

    package func userTookMouse() { service.userTookMouse() }

    package func frontWindowProbe() async -> DesktopFrontProbe? {
        guard let found = await service.frontWindowProbe() else { return nil }
        return DesktopFrontProbe(app: found.app.bundleId.isEmpty ? found.app.name : found.app.bundleId, frame: found.frame, name: found.app.name)
    }

    package func readChange() async -> DesktopChangeSnapshot? {
        if let print = await service.screenPrint() { return DesktopChangeSnapshot(app: "", lines: [], pixels: print) }
        guard case .success(let front) = await service.readFront(app: nil) else { return nil }
        let id = front.app.bundleId.isEmpty ? front.app.name : front.app.bundleId
        return DesktopChangeSnapshot(app: id, lines: DesktopWaitWatch.treeLines(in: front.tree), pixels: nil)
    }

    package func target(of call: DesktopToolCall) async -> DesktopTarget {
        var target = await elementTarget(of: call)
        target.asksAboutSending = servicePutsQuestion(call)
        // A button that pays: the window is read now, so the question has the total that is on the page at this moment.
        if ["press", "click"].contains(call.name), !target.secure, DesktopPayment.isPayControl(target.label) {
            target.payment = await service.paymentOfFront() ?? DesktopPayment(total: nil, shop: "this page")
            // The service asks about it itself, with a fresh read, so the pill's own question would only ask twice.
            target.asksAboutPaying = true
        }
        return target
    }

    /// Whether the service asks about the message itself for this call, so the pill's own question would only ask twice. It does only
    /// for a press, click or drag on an element whose role and name could be a send control or a reaction.
    private func servicePutsQuestion(_ call: DesktopToolCall) -> Bool {
        func control(_ id: Int?) -> Bool {
            guard let id, let item = items[id] else { return false }
            return DesktopSendGuard.mayBeControl(role: item.role, name: item.label)
        }
        switch call.name {
        case "press", "click": return control(call.elementID)
        case "drag": return control(DesktopToolCall.int(call.args["from_id"])) || control(DesktopToolCall.int(call.args["to_id"]))
        default: return false
        }
    }

    private func elementTarget(of call: DesktopToolCall) async -> DesktopTarget {
        switch call.name {
        case "hover" where call.elementID == nil:
            return DesktopTarget(point: screenPoint(x: DesktopToolCall.number(call.args["x"]), y: DesktopToolCall.number(call.args["y"])))
        case "press", "click", "set_value", "edit_text", "read_text", "focus", "hover", "show_menu":
            guard let id = call.elementID, let item = items[id] else { return DesktopTarget() }
            let frame = await service.frame(ofRef: item.ref)
            return DesktopTarget(point: frame?.center, label: item.label, secure: item.secure, frame: frame)
        case "scroll":
            // Without an id the wheel goes to the largest scroll area (see `perform`), so that area is the target: the helper card keeps
            // clear of it. Aimed at the window centre, the card could stand over the point the wheel was posted to and take the wheel (bench test 4).
            guard let id = call.elementID, let item = items[id] else {
                guard let area = await scrollAreas().max(by: { $0.size < $1.size }) else { return DesktopTarget(point: window?.center) }
                let frame = await service.frame(ofRef: area.ref)
                return DesktopTarget(point: frame?.center ?? window?.center, label: area.label, frame: frame)
            }
            let frame = await service.frame(ofRef: item.ref)
            return DesktopTarget(point: frame?.center, label: item.label, secure: item.secure, frame: frame)
        case "click_at":
            return DesktopTarget(point: screenPoint(x: DesktopToolCall.number(call.args["x"]), y: DesktopToolCall.number(call.args["y"])))
        case "drag":
            var target: DesktopTarget
            if let id = DesktopToolCall.int(call.args["from_id"]), let item = items[id] {
                let frame = await service.frame(ofRef: item.ref)
                target = DesktopTarget(point: frame?.center, label: item.label, secure: item.secure, frame: frame)
            } else {
                target = DesktopTarget(point: screenPoint(x: DesktopToolCall.number(call.args["from_x"]), y: DesktopToolCall.number(call.args["from_y"])))
            }
            if let id = DesktopToolCall.int(call.args["to_id"]), let item = items[id] {
                target.dropFrame = await service.frame(ofRef: item.ref)
                target.dropPoint = target.dropFrame?.center
            } else {
                target.dropPoint = screenPoint(x: DesktopToolCall.number(call.args["to_x"]), y: DesktopToolCall.number(call.args["to_y"]))
            }
            return target
        default:
            return DesktopTarget()
        }
    }

    /// A pixel of the current screen picture as a global screen point.
    private func screenPoint(x: Double?, y: Double?) -> DesktopPoint? {
        guard let x, let y, let pictureMap else { return nil }
        return pictureMap.point(x: x, y: y)
    }

    package func perform(_ call: DesktopToolCall, approved: Bool, ask: @escaping (String) async -> Bool) async -> DesktopToolResult {
        let declined = Flag()
        let approver: @Sendable (DesktopApproval) async -> Bool = { approval in
            // An earlier yes covers the question it was asked about. A message to a person is asked again with its own words, because
            // "Press Send?" did not say what would be sent or to whom.
            if approved, !approval.sendsMessage, !approval.paysMoney { return true }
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

    func run(_ call: DesktopToolCall) async -> DesktopToolResult {
        let args = call.args
        func fail(_ message: String) -> DesktopToolResult { DesktopToolResult(text: "error: \(message)", isError: true) }
        func ref(_ key: String = "id") -> String? { DesktopToolCall.int(args[key]).flatMap { items[$0]?.ref } }
        func unknown(_ key: String = "id") -> DesktopToolResult { fail("no element with id \(args[key] ?? "nil"). Use an id from the latest tree.") }
        if ["list_windows", "read_window", "menu_bar", "focus_window"].contains(call.name) || (call.name == "screenshot" && (args["window"] != nil || args["display"] != nil) && args["region"] == nil) {
            return await windowsTool(call)
        }
        // A system key goes to the whole system: no front app, no window check.
        if call.name == "system_key" { return await systemKeyTool(call) }
        if call.name == "element_at" { return await elementAtTool(call) }
        if let problem = windowMismatch(call) { return fail(problem) }
        if call.name == "capture" { return await captureTool(call) }
        guard let front = service.frontApp() else {
            if ["press", "set_value", "edit_text", "read_text", "focus", "type_text", "key", "scroll", "click", "click_at", "drag", "screenshot", "hover", "show_menu", "draw"].contains(call.name) {
                return fail(DesktopTargetApp.nothingToControl)
            }
            return await runWithoutFront(call)
        }
        let app = front.bundleId.isEmpty ? front.name : front.bundleId
        switch call.name {
        case "press":
            guard let ref = ref() else { return unknown() }
            if let action = (args["action"] as? String)?.trimmingCharacters(in: .whitespaces), !action.isEmpty {
                return await tool(.action(action, ref: ref), done: "ran \(action) on [\(call.elementID ?? 0)]")
            }
            return await tool("desktop_press", ["ref": ref], done: "pressed [\(call.elementID ?? 0)]")
        case "draw":
            var frames: [Int: DesktopRect] = [:]
            var secure = Set<Int>()
            for id in DesktopDraw.ids(in: args) {
                guard let item = items[id] else { continue }
                if item.secure { secure.insert(id) }
                if let frame = await service.frame(ofRef: item.ref) { frames[id] = frame }
            }
            let map = pictureMap
            let place = DesktopDraw.Place(frames: frames, secure: secure, pixel: { x, y in map?.point(x: x, y: y) }, avoid: drawAvoid())
            switch DesktopDraw.resolve(args, in: place) {
            case .clear:
                drawSink?(nil, nil, window, app)
                return DesktopToolResult(text: "cleared the drawing", how: "draw")
            case .failure(let message):
                return fail(message)
            case .draw(let shapes, let message, let notes):
                drawSink?(shapes, message, window, app)
                var said = shapes.isEmpty ? "" : "drew \(shapes.count) shape\(shapes.count == 1 ? "" : "s")."
                if message != nil { said += (said.isEmpty ? "" : " ") + "showed the message." }
                return DesktopToolResult(text: said + (notes.isEmpty ? "" : " " + notes.joined(separator: " ")), how: "draw")
            }
        case "show_menu":
            guard let ref = ref() else { return unknown() }
            return await tool(.showMenu(ref: ref), done: "opened the menu of [\(call.elementID ?? 0)]. If it is not in the next tree, take a screenshot")
        case "hover":
            if let ref = ref() {
                return await tool(.hover(ref: ref), done: "pointer is over [\(call.elementID ?? 0)]")
            }
            if args["id"] != nil { return unknown() }
            guard pictureMap != nil else { return fail(Self.noPicture) }
            guard let point = screenPoint(x: DesktopToolCall.number(args["x"]), y: DesktopToolCall.number(args["y"])) else {
                return fail("give id, or x and y of the current screen picture. " + (pictureMap?.outsideText ?? ""))
            }
            return await tool(.hoverScreen(point), done: "pointer is over the pixel")
        case "click":
            guard let ref = ref() else { return unknown() }
            searchFocused = call.elementID.flatMap { items[$0]?.search } == true
            var request: [String: Any] = ["ref": ref]
            let twice = DesktopToolCall.int(args["count"]) == 2
            if twice { request["count"] = 2 }
            return await tool("desktop_click", request, done: "\(twice ? "double clicked" : "clicked") [\(call.elementID ?? 0)]")
        case "focus":
            guard let ref = ref() else { return unknown() }
            searchFocused = call.elementID.flatMap { items[$0]?.search } == true
            return await tool("desktop_focus", ["ref": ref], done: "focused [\(call.elementID ?? 0)]")
        case "set_value":
            guard let ref = ref() else { return unknown() }
            let outcome = await tool("desktop_set_value", ["ref": ref, "text": args["text"] as? String ?? ""], done: "set [\(call.elementID ?? 0)]")
            if !outcome.isError, call.elementID.flatMap({ items[$0]?.search }) == true { typedIntoSearchFlag = true }
            guard !outcome.isError, args["submit"] as? Bool == true else { return outcome }
            return await tool("desktop_key", ["app": app, "key": "return"], done: outcome.text, how: outcome.how + " + return")
        case "read_text":
            if args["id"] != nil, ref() == nil { return unknown() }
            return textResult(await service.readText(ref: ref(), offset: DesktopToolCall.int(args["offset"]) ?? 0), id: call.elementID)
        case "edit_text":
            if args["id"] != nil, ref() == nil { return unknown() }
            let name = (args["action"] as? String)?.trimmingCharacters(in: .whitespaces).lowercased() ?? "replace"
            guard let mode = DesktopTextEditor.Mode(rawValue: name.isEmpty ? "replace" : name) else {
                return fail("action is replace, insert_before, insert_after or select.")
            }
            guard let find = args["find"] as? String, !find.isEmpty else { return fail("find is required: the passage to change, quoted exactly as read_text shows it.") }
            guard mode == .select || args["text"] is String else {
                return fail("text is required. Give an empty text with replace to delete the passage.")
            }
            return textResult(await service.editText(ref: ref(), mode: mode, find: find, text: args["text"] as? String ?? ""), id: call.elementID)
        case "type_text":
            if searchFocused { typedIntoSearchFlag = true }
            let outcome = await tool(.typeFocused(app: app, text: args["text"] as? String ?? ""), done: "typed")
            guard !outcome.isError, args["submit"] as? Bool == true else { return outcome }
            return await tool("desktop_key", ["app": app, "key": "return"], done: outcome.text, how: outcome.how + " + return")
        case "key":
            let parsed: DesktopKeyList.Parsed
            switch DesktopKeyList.parse(args) {
            case .failure(let problem): return fail(problem.message)
            case .success(let value): parsed = value
            }
            if args["sequence"] != nil {
                var request: [String: Any] = ["app": app, "keys": parsed.combos, "gap_ms": parsed.gapMs]
                if let window = args["window"] as? String { request["window"] = window }
                let result = await tool("desktop_key", request, done: "pressed \(parsed.combos.count) key\(parsed.combos.count == 1 ? "" : "s")")
                return result.isError ? result : DesktopToolResult(text: result.text, how: "keys \(parsed.combos.count)")
            }
            let combo = parsed.combos[0]
            var done = "pressed \(combo)"
            if case .success(let stroke) = DesktopKeys.parse(combo), DesktopSystemKeys.switchesFront(stroke) { done += ". " + DesktopSystemKeys.afterNote }
            return await tool("desktop_key", ["app": app, "key": combo], done: done)
        case "scroll":
            let pages = DesktopToolCall.number(args["amount"]) ?? 1
            let lines = max(1, min(DesktopMouse.maxScrollLines, Int((pages * Double(Self.linesPerPage)).rounded())))
            let direction = (args["direction"] as? String ?? "down").lowercased()
            let vertical = direction == "up" || direction == "down"
            var request: [String: Any] = ["direction": args["direction"] as? String ?? "down", "amount": lines]
            // No id: the wheel goes to the centre of the largest scroll area the last read listed, not to the middle of the window, which
            // may be a toolbar or the gap between two panes (bench test 4).
            let areas = await scrollAreas()
            let probeRef = ref() ?? areas.max { $0.size < $1.size }?.ref
            if let probeRef { request["ref"] = probeRef } else { request["app"] = app }
            let before = await service.viewProbe(app: app, ref: probeRef, horizontal: !vertical)
            let scrolled = await tool("desktop_scroll", request, done: "scrolled \(request["direction"] ?? "")")
            // With nothing to compare (no element under any probe point) the scroll is taken as it was posted.
            guard !scrolled.isError, let before else { return scrolled }
            if await viewMoved(from: before, app: app, ref: probeRef, horizontal: !vertical) {
                var moved = scrolled
                moved.text += ", content moved"
                moved.contentMoved = true
                return moved
            }
            guard vertical else {
                return fail("the view did not move: scrolled \(direction), no content change (already at the end?).")
            }
            let name = direction == "down" ? "Page Down" : "Page Up"
            for _ in 0..<max(1, Int(pages.rounded())) {
                let key = await tool("desktop_key", ["app": app, "key": direction == "down" ? "pagedown" : "pageup"], done: "pressed \(name)")
                if key.isError { return key }
            }
            if await viewMoved(from: before, app: app, ref: probeRef, horizontal: false) {
                var worked = DesktopToolResult(text: "scrolled \(direction), content moved (the wheel did nothing, \(name) worked)", how: "scroll + \(name)")
                worked.contentMoved = true
                return worked
            }
            return fail("the page did not scroll. The wheel and \(name) both left the view as it was (no content change, already at the end?). "
                        + Self.scrollAreasAdvice(areas))
        case "click_at":
            guard pictureMap != nil else { return fail(Self.noPicture) }
            guard let point = screenPoint(x: DesktopToolCall.number(args["x"]), y: DesktopToolCall.number(args["y"])) else {
                return fail("give x and y of the current screen picture. " + (pictureMap?.outsideText ?? ""))
            }
            let twice = DesktopToolCall.int(args["count"]) == 2
            return await tool(.clickScreen(point, count: twice ? 2 : 1), done: twice ? "double clicked" : "clicked")
        case "drag":
            let usesPixels = args["from_x"] != nil || args["to_x"] != nil
            if usesPixels, pictureMap == nil { return fail(Self.noPicture) }
            guard let from = dragEnd(args, "from"), let to = dragEnd(args, "to") else {
                return fail("give from_id or from_x and from_y, and to_id or to_x and to_y. Pixels are those of the current screen picture.")
            }
            let pixels = [("from_x", "from_y"), ("to_x", "to_y")].map { x, y in
                DesktopToolCall.number(args[x]).flatMap { px in DesktopToolCall.number(args[y]).map { DesktopPoint(x: px, y: $0) } }
            }
            let pixelPair = pixels[0].flatMap { a in pixels[1].map { (from: a, to: $0) } }
            var route: [DesktopPoint] = []
            if let given = args["path"] {
                guard pictureMap != nil else { return fail(Self.noPicture) }
                guard let list = given as? [Any] else { return fail("path is a list of [x, y] points of the current screen picture.") }
                guard list.count <= Self.maxPathPoints else { return fail("path takes at most \(Self.maxPathPoints) points.") }
                for item in list {
                    guard let pair = item as? [Any], pair.count == 2, let x = DesktopToolCall.number(pair[0]), let y = DesktopToolCall.number(pair[1]) else {
                        return fail("path is a list of [x, y] points of the current screen picture.")
                    }
                    guard let point = screenPoint(x: x, y: y) else { return fail("give x and y of the current screen picture. " + (pictureMap?.outsideText ?? "")) }
                    route.append(point)
                }
            }
            return await tool(.drag(app: app, window: nil, from: from, to: to, pixels: pixelPair, path: route), done: "drag sent. It is not confirmed that the app took it. Look at the screen that follows.")
        case "screenshot":
            return await takeScreenshot(call)
        default:
            return await runWithoutFront(call)
        }
    }

    /// Polls the view probe until it differs from `before`, for about `moveWait` seconds.
    /// The scroll areas of the last read of the front window with the room each takes, so a scroll can aim at the biggest and an error can list them.
    private func scrollAreas() async -> [(id: Int, label: String, ref: String, size: Double)] {
        var found: [(id: Int, label: String, ref: String, size: Double)] = []
        for id in lastRead.sorted() {
            guard let item = items[id], item.role == "ScrollArea", let frame = await service.frame(ofRef: item.ref) else { continue }
            found.append((id, item.label, item.ref, frame.width * frame.height))
        }
        return found
    }

    static func scrollAreasAdvice(_ areas: [(id: Int, label: String, ref: String, size: Double)]) -> String {
        guard !areas.isEmpty else { return "Click into the page first, or press End." }
        let list = areas.map { "[\($0.id)] ScrollArea" + ($0.label.isEmpty ? "" : " \"\($0.label)\"") }.joined(separator: ", ")
        let first = areas.max { $0.size < $1.size }?.id ?? areas[0].id
        return "Scroll areas in this window: \(list). Scroll with id \(first), or press End after clicking that list, or type in its search field."
    }

    private func viewMoved(from before: DesktopViewProbe, app: String, ref: String?, horizontal: Bool) async -> Bool {
        var waited = 0.0
        while waited < Self.moveWait {
            await pause(Self.movePoll)
            waited += Self.movePoll
            if let now = await service.viewProbe(app: app, ref: ref, horizontal: horizontal), await service.viewMoved(from: before, to: now, horizontal: horizontal) { return true }
        }
        return false
    }

    private func runWithoutFront(_ call: DesktopToolCall) async -> DesktopToolResult {
        let args = call.args
        switch call.name {
        case "open_app":
            let name = args["name"] as? String ?? ""
            // Several processes of one app: the one in front is the one meant, and with none in front nothing opens.
            switch await service.processCheck(name) {
            case .ambiguous(let message): return DesktopToolResult(text: "error: \(message)", isError: true)
            case .inFront(let opened): return DesktopToolResult(text: "\(opened) is already in front, nothing changed", how: "already in front")
            case .chosen(let pid, let chosen):
                // Two real processes and none in front: the one used last, never an automation's helper.
                return await openResult(await launcher.bringToFront(pid: pid, name: chosen), requested: name)
            case .single: break
            }
            return await openResult(await launcher.openResult(name), requested: name)
        case "open_folder":
            let spoken = args["name"] as? String ?? ""
            guard let url = DesktopHomeFolders.resolve(spoken, home: launcher.homeFolder, list: launcher.homeDirectories()) else {
                return DesktopToolResult(text: "error: no folder named \"\(spoken)\" in the home folder.", isError: true)
            }
            guard await launcher.openFolder(url) else { return DesktopToolResult(text: "error: Finder did not open \(url.lastPathComponent).", isError: true) }
            return DesktopToolResult(text: "Opened \(url.lastPathComponent) in Finder.", how: "opened folder")
        case "open_url":
            var request: [String: Any] = ["url": args["url"] as? String ?? ""]
            if let browser = args["app"] as? String, !browser.isEmpty { request["browser"] = browser }
            if let window = args["window"] as? String, !window.isEmpty { request["window"] = window }
            if let profile = args["profile"] as? String, !profile.isEmpty { request["profile"] = profile }
            return await tool("desktop_open_url", request, done: "opened \(args["url"] as? String ?? "")")
        default:
            return DesktopToolResult(text: "error: unknown tool \(call.name)", isError: true)
        }
    }

    /// What the model and the log are told about an app that was asked to open.
    private func openResult(_ outcome: DesktopAppOpen, requested name: String) async -> DesktopToolResult {
        switch outcome {
        case .opened(let opened):
            service.recordAppOpen(requested: name, outcome: .done, note: "asked for \"\(name)\", opened \(opened)")
            return DesktopToolResult(text: "opened \(opened)", how: "opened app")
        case .ambiguous(let all):
            let options = all.filter { service.allowsAppName($0) }
            service.recordAppOpen(requested: name, outcome: .refused, note: "several apps match: " + options.joined(separator: ", "))
            return DesktopToolResult(text: "error: several apps match \"\(name)\": \(options.joined(separator: ", ")). Ask the user which one.", isError: true)
        case .notFound(let closest):
            var near = closest.filter { service.allowsAppName($0) }
            for suggestion in await service.suggestApps(for: name) where !near.contains(suggestion) { near.append(suggestion) }
            service.recordAppOpen(requested: name, outcome: .failed, note: "no app matches" + (near.isEmpty ? "" : "; closest: " + near.joined(separator: ", ")))
            return DesktopToolResult(text: "error: no app named \"\(name)\"." + (near.isEmpty ? "" : " The closest are: \(near.joined(separator: ", ")).")
                                     + " Use menu_bar to look for a menu bar app.", isError: true)
        case .couldNotOpen(let reason):
            service.recordAppOpen(requested: name, outcome: .failed, note: reason)
            return DesktopToolResult(text: "error: \(name) did not open. \(reason) Tell the user plainly that it did not open.", isError: true)
        }
    }

    private func dragEnd(_ args: [String: Any], _ side: String) -> DesktopDragEnd? {
        if let id = DesktopToolCall.int(args["\(side)_id"]) { return items[id].map { .ref($0.ref) } }
        guard let point = screenPoint(x: DesktopToolCall.number(args["\(side)_x"]), y: DesktopToolCall.number(args["\(side)_y"])) else { return nil }
        return .screen(point)
    }

    /// The most points `drag` takes in its `path`.
    static let maxPathPoints = 200

    static let noPicture = "No picture of the screen: use element ids, element_at or read_window."

    /// `screenshot` with no display or window: only a region of the current screen picture gives a picture. Without it the model is
    /// told that the screen already comes with every message.
    private func takeScreenshot(_ call: DesktopToolCall) async -> DesktopToolResult {
        func fail(_ message: String) -> DesktopToolResult { DesktopToolResult(text: "error: \(message)", isError: true) }
        if call.args["region"] is NSNull, call.args["window"] == nil, call.args["display"] == nil {
            let had = workingRegion != nil
            workingRegion = nil
            return DesktopToolResult(text: had ? "The working region is cleared." : "There was no working region.", how: "region cleared")
        }
        guard let region = call.args["region"] as? [String: Any] else {
            return fail("The current screen is already at the end of every message. Use screenshot only with display, window or region.")
        }
        guard let x = DesktopToolCall.number(region["x"]), let y = DesktopToolCall.number(region["y"]),
              let width = DesktopToolCall.number(region["width"]), let height = DesktopToolCall.number(region["height"]), width > 0, height > 0 else {
            return fail("region needs x, y, width and height in pixels of the current screen picture.")
        }
        guard let map = pictureMap else { return fail(Self.noPicture) }
        guard let corner = map.point(x: x, y: y), let far = map.point(x: x + width, y: y + height) ?? map.point(x: min(x + width, Double(map.width)), y: min(y + height, Double(map.height))) else {
            return fail(map.outsideText)
        }
        let rect = DesktopRect(x: corner.x, y: corner.y, width: far.x - corner.x, height: far.y - corner.y)
        if call.args["keep"] as? Bool == true { return await keepRegion(rect, map: map) }
        switch await service.screenRegion(rect, display: map.displayNumber, longEdge: DesktopWorkingRegion.longEdge) {
        case .failure(let failure): return fail(failure.message)
        case .success(let picture):
            let box = "\(Int(x)),\(Int(y)) to \(Int(x + width)),\(Int(y + height))"
            return DesktopToolResult(
                text: "A closer look at \(box) of the current screen comes with the next screen. Its pixels are not for click_at: click_at takes pixels of the current screen picture.",
                image: picture.data, how: "closer look")
        }
    }

    /// Remembers how a picture maps to the screen, so click_at and drag pixels land in the window it shows. `app` is nil for a display.
    private func finishShot(_ png: Data, frame: DesktopRect?, app: String?, tag: String?, windowTitle: String? = nil, what: String) async -> DesktopToolResult {
        shotApp = nil
        shotWindow = nil
        shot = nil
        guard let size = Self.pngSize(png), let frame else {
            return DesktopToolResult(text: "Screenshot of \(what).", image: png, how: "screenshot")
        }
        guard let map = DesktopShotMap(pixelWidth: size.width, pixelHeight: size.height, window: frame) else {
            return DesktopToolResult(text: "Picture of \(what), for looking only.", image: png, how: "screenshot")
        }
        let note = "\(Int(size.width))x\(Int(size.height))"
        guard let app else {
            return DesktopToolResult(text: "Picture of \(what), \(note) pixels. It is for looking only; click_at takes pixels of the current screen picture.", image: png, how: note)
        }
        shot = map
        shotApp = app
        shotWindow = windowTitle.flatMap { $0.isEmpty ? nil : $0 }
        return DesktopToolResult(text: "Picture of \(what), \(note) pixels. It is for looking only; click_at takes pixels of the current screen picture.", image: png, how: note)
    }

    // MARK: Other windows, displays and the menu bar

    /// The window a call names with `window`, as "w2" or 2.
    func listed(_ raw: Any?) -> DesktopWindowListing? {
        let text = (raw as? String) ?? raw.map { "\($0)" } ?? ""
        let digits = text.lowercased().drop { $0 == "w" }
        return Int(digits).flatMap { listing[$0] }
    }

    /// Refuses an element id that was read from another window than the one the call names.
    private func windowMismatch(_ call: DesktopToolCall) -> String? {
        let args = call.args
        var ids = [call.elementID].compactMap { $0 }
        for key in ["from_id", "to_id"] { if let id = DesktopToolCall.int(args[key]) { ids.append(id) } }
        if args["window"] != nil {
            guard let window = listed(args["window"]) else { return "no window \(args["window"] ?? ""). Call list_windows first." }
            let wanted = Self.tag(CaptureApp(bundleId: window.bundleId, name: window.app, pid: window.pid), window.title)
            for id in ids where itemTag[id] != wanted { return "element \(id) belongs to another window than w\(window.handle). Read that window first, then use its ids." }
        }
        return nil
    }

    private func windowsTool(_ call: DesktopToolCall) async -> DesktopToolResult {
        let args = call.args
        func fail(_ message: String) -> DesktopToolResult { DesktopToolResult(text: "error: \(message)", isError: true) }
        switch call.name {
        case "list_windows":
            switch await service.windowList() {
            case .failure(let failure): return fail(failure.message)
            case .success(let windows):
                listing = Dictionary(uniqueKeysWithValues: windows.map { ($0.handle, $0) })
                return DesktopToolResult(text: windows.isEmpty ? "No windows." : windows.map(\.line).joined(separator: "\n"), how: "listed \(windows.count) windows")
            }
        case "focus_window":
            var target: DesktopWindowListing?
            if args["window"] == nil, let other = args["other_of"] as? String {
                // "My other window": a fresh list, and with exactly two windows of the app, the one not in front.
                switch await service.windowList() {
                case .failure(let failure): return fail(failure.message)
                case .success(let windows):
                    listing = Dictionary(uniqueKeysWithValues: windows.map { ($0.handle, $0) })
                    switch DesktopWindowList.other(of: other, in: windows) {
                    case .ask(let reason): return fail(reason)
                    case .window(let window): target = window
                    }
                }
            } else {
                guard let window = listed(args["window"]) else {
                    return fail(args["window"] == nil ? "give window (a handle from list_windows) or other_of (an app name)." : "no window \(args["window"] ?? ""). Call list_windows first.")
                }
                target = window
            }
            guard let window = target else { return fail("say which window to bring to the front.") }
            switch await service.focusWindow(window) {
            case .failure(let failure): return fail(failure.message)
            case .success(let result):
                let shown = result.title.isEmpty ? result.app : "\(result.app) - \"\(result.title)\""
                if result.alreadyInFront {
                    return DesktopToolResult(text: "w\(window.handle) (\(shown)) is already in front, nothing changed.", how: "already in front")
                }
                return DesktopToolResult(text: "brought w\(window.handle) (\(shown)) to the front" + (result.restored ? ", restored from the Dock" : "")
                                         + ". It is the front window now: its tree comes next.", how: "focused window")
            }
        case "read_window":
            guard let window = listed(args["window"]) else { return fail("no window \(args["window"] ?? ""). Call list_windows first.") }
            switch await service.readWindow(window) {
            case .failure(let failure): return fail(failure.message)
            case .success(let read):
                let rendered = DesktopTreeText.render(read.tree, app: read.app.name, window: read.windowTitle, registry: registry, heading: "Window w\(window.handle) of")
                let tag = Self.tag(read.app, read.windowTitle)
                for (id, item) in rendered.items { items[id] = item; itemTag[id] = tag }
                return DesktopToolResult(text: rendered.text, how: "read window")
            }
        case "menu_bar":
            let name = (args["name"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
            if name.isEmpty {
                switch await service.menuBarList() {
                case .failure(let failure): return fail(failure.message)
                case .success(let list): return DesktopToolResult(text: list.isEmpty ? "No menu bar items." : list.map(\.line).joined(separator: "\n"), how: "listed menu bar")
                }
            }
            switch await service.openMenuBarItem(named: name) {
            case .failure(let failure): return fail(failure.message)
            case .success(let read):
                let rendered = DesktopTreeText.render(read.tree, app: read.app.name, window: read.windowTitle, registry: registry, heading: "Open menu of")
                let tag = Self.tag(read.app, read.windowTitle)
                for (id, item) in rendered.items { items[id] = item; itemTag[id] = tag }
                return DesktopToolResult(text: rendered.text, how: "opened menu")
            }
        default: // screenshot of another window or a display, without bringing it to the front
            if let raw = args["display"] {
                guard let number = DesktopToolCall.int(raw) else { return fail("display is a number, 1 for the first display.") }
                switch await service.screenshotDisplay(number) {
                case .failure(let failure): return fail(failure.message)
                case .success(let png): return await finishShot(png, frame: await service.screenshotFrame(), app: nil, tag: nil, what: "display \(number)")
                }
            }
            guard let window = listed(args["window"]) else { return fail("no window \(args["window"] ?? ""). Call list_windows first.") }
            switch await service.screenshotWindow(window) {
            case .failure(let failure): return fail(failure.message)
            case .success(let png):
                let app = window.bundleId.isEmpty ? window.app : window.bundleId
                return await finishShot(png, frame: await service.screenshotFrame(), app: app, tag: Self.tag(CaptureApp(bundleId: window.bundleId, name: window.app, pid: window.pid), window.title), windowTitle: window.title, what: "window w\(window.handle)")
            }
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

    private func systemKeyTool(_ call: DesktopToolCall) async -> DesktopToolResult {
        switch await service.systemKey(call.args["name"] as? String ?? "", count: DesktopToolCall.int(call.args["count"])) {
        case .failure(let failure): return DesktopToolResult(text: "error: \(failure.message)", isError: true, how: "system key")
        case .success(let output):
            var text = "done"
            if case .value(let value) = output, let info = value as? [String: Any], let said = info["text"] as? String { text = said }
            return DesktopToolResult(text: text, how: "system key")
        }
    }

    private enum Call {
        case tool(String, [String: Any])
        case typeFocused(app: String, text: String)
        case drag(app: String, window: String?, from: DesktopDragEnd, to: DesktopDragEnd, pixels: (from: DesktopPoint, to: DesktopPoint)?, path: [DesktopPoint])
        case action(String, ref: String)
        case showMenu(ref: String)
        case hover(ref: String)
        case hoverScreen(DesktopPoint)
        case clickScreen(DesktopPoint, count: Int)
    }

    /// The result of `read_text` or `edit_text`. Its text may hold the document, so it goes to the model only.
    private func textResult(_ result: Result<DesktopOutput, DesktopService.Failure>, id: Int?) -> DesktopToolResult {
        switch result {
        case .failure(let failure):
            return DesktopToolResult(text: "error: \(failure.message)", isError: true, declined: failure.message.hasPrefix("the user declined"))
        case .success(let output):
            guard case .value(let value) = output, let info = value as? [String: Any] else { return DesktopToolResult(text: "error: no result", isError: true) }
            let place = id.map { "[\($0)]" } ?? "the focused text"
            if let text = info["text"] as? String {
                let offset = info["offset"] as? Int ?? 0, total = info["total"] as? Int ?? text.utf16.count
                var out = "Text of \(place), characters \(offset) to \(offset + text.utf16.count) of \(total). \(info["note"] as? String ?? "")\n---\n\(text)\n---"
                if let next = info["next_offset"] as? Int { out += "\nMore follows: call read_text again with offset \(next)." }
                return DesktopToolResult(text: out, how: "read text")
            }
            return DesktopToolResult(text: "edited \(place). \(info["note"] as? String ?? "")", how: info["action"] as? String ?? "edit text")
        }
    }

    private func tool(_ name: String, _ args: [String: Any], done: String, how: String? = nil) async -> DesktopToolResult {
        await tool(.tool(name, args), done: done, how: how)
    }

    private func tool(_ call: Call, done: String, how: String? = nil) async -> DesktopToolResult {
        let result: Result<DesktopOutput, DesktopService.Failure>
        switch call {
        case .tool(let name, let args): result = await service.call(name, args)
        case .typeFocused(let app, let text): result = await service.typeFocused(app: app, text: text)
        case .drag(let app, let window, let from, let to, let pixels, let path): result = await service.drag(app: app, window: window, from: from, to: to, pixels: pixels, path: path)
        case .action(let name, let ref): result = await service.perform(action: name, ref: ref)
        case .showMenu(let ref): result = await service.showMenu(ref: ref)
        case .hover(let ref): result = await service.hover(ref: ref)
        case .hoverScreen(let point): result = await service.hover(screen: point)
        case .clickScreen(let point, let count): result = await service.click(screen: point, count: count)
        }
        switch result {
        case .failure(let failure):
            return DesktopToolResult(text: "error: \(failure.message)", isError: true, declined: failure.message.hasPrefix("the user declined"))
        case .success(let output):
            var method = how ?? ""
            if how == nil, case .value(let value) = output, let info = value as? [String: Any], let action = info["action"] as? String { method = action }
            var result = DesktopToolResult(text: done, how: method)
            if case .value(let value) = output, let info = value as? [String: Any], let element = info["element"] as? String {
                result.menuItem = DesktopRepeatGuard.menuItemName(inElement: element)
            }
            return result
        }
    }
}
