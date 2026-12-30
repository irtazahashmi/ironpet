import Foundation

/// The picture side of the remote screen: the display as a JPEG from the desktop app, its map, the grey prints for a wait, and the tools
/// that take pixels of that picture (`click_at`, `hover`, `drag`, `element_at`, `screenshot`) or act on that computer's menus and keys.
/// Pixels are mapped to display points here, with the display frame and the size of the picture the app sent, so a scaled picture and a
/// second display land where a local run lands.
extension DeviceDesktopScreen {
    /// The longest side to ask the app for: the model's limit, within what one frame of the channel holds.
    static let longEdgeRange = 640...1_920

    package func setPictureLimit(_ limit: DesktopImageLimit, tiles: Bool) {
        pictureLimit = limit
    }

    static func rect(_ value: Any?) -> DesktopRect? {
        guard let item = value as? [String: Any], let x = DesktopToolCall.number(item["x"]), let y = DesktopToolCall.number(item["y"]),
              let width = DesktopToolCall.number(item["width"]), let height = DesktopToolCall.number(item["height"]) else { return nil }
        return DesktopRect(x: x, y: y, width: width, height: height)
    }

    /// What `desktop_screen` says about its picture.
    struct Facts: Equatable {
        var map: DesktopPictureMap
        var pointer: DesktopPoint?
        var frontApp: String?
        var frontWindow: String
        var scaled: Bool
    }

    static func parseFacts(_ text: String) -> Facts? {
        guard let object = DeviceDesktopJSON.object(text), let frame = rect(object["frame"]), let width = DesktopToolCall.int(object["width"]), let height = DesktopToolCall.int(object["height"]),
              width > 0, height > 0 else { return nil }
        var pointer: DesktopPoint?
        if let item = object["pointer"] as? [String: Any], let x = DesktopToolCall.number(item["x"]), let y = DesktopToolCall.number(item["y"]) {
            pointer = DesktopPoint(x: x, y: y)
        }
        let front = object["front"] as? [String: Any]
        let map = DesktopPictureMap(display: frame, displayNumber: DesktopToolCall.int(object["display_number"]) ?? 1,
                                    displayCount: DesktopToolCall.int(object["display_count"]) ?? 1, width: width, height: height)
        return Facts(map: map, pointer: pointer, frontApp: front?["app"] as? String, frontWindow: front?["window"] as? String ?? "",
                     scaled: object["scaled"] as? Bool == true)
    }

    /// The display picture of now, or why there is none.
    private func takePicture(_ arguments: [String: Any] = [:]) async -> (facts: Facts, picture: DesktopPicture)? {
        var request = arguments
        request["long_edge"] = min(Self.longEdgeRange.upperBound, max(Self.longEdgeRange.lowerBound, pictureLimit.maxLongEdge))
        var reply = await send("desktop_screen", request)
        // A picture over the model's limit is asked for again smaller, so the model never gets one that the provider would scale.
        for _ in 0..<2 {
            guard !reply.isError, let facts = Self.parseFacts(reply.text), !pictureLimit.accepts(width: facts.map.width, height: facts.map.height) else { break }
            request["long_edge"] = max(Self.longEdgeRange.lowerBound, Int(Double(max(facts.map.width, facts.map.height)) * 0.8))
            reply = await send("desktop_screen", request)
        }
        pictureFailure = nil
        if reply.isError {
            pictureFailure = reply.text
            return nil
        }
        guard let facts = Self.parseFacts(reply.text), let image = reply.images.first else {
            pictureFailure = "the app answered without a picture."
            return nil
        }
        let map = facts.map
        return (facts, DesktopPicture(data: image, mediaType: "image/jpeg", width: map.width, height: map.height))
    }

    package func screenBlock(after: DesktopSettle.Outcome?, tree: DesktopTree) async -> DesktopScreenBlock {
        let how: DesktopScreenBlock.Settle
        switch after {
        case .none, .noSource, .stopped?: how = .first
        case .settled(let seconds)?: how = .settled(after: seconds)
        case .stillChanging?: how = .stillChanging(after: DesktopSettle.cap)
        }
        func withoutPicture(_ reason: String) -> DesktopScreenBlock {
            pictureMap = nil
            var text = DesktopScreenBlock.text(map: nil, front: nil, pointer: .unknown, settle: how, elements: [], failure: nil, listOn: true,
                                               pictureMissing: true, missingReason: reason)
            text += "\nThe front window as a tree:\n" + DesktopScreenBlock.cut(tree.shown)
            return DesktopScreenBlock(text: text)
        }
        guard pictureAllowed == true else {
            return withoutPicture("No picture: Screen Recording access is off on that computer. Work from the elements and read_window.")
        }
        guard let (facts, picture) = await takePicture() else {
            let failure = pictureFailure ?? ""
            if failure == Self.refusalText { return withoutPicture(ServiceDesktopScreen.privateWindowText) }
            return withoutPicture("No picture this step: \(failure) Work from the elements and read_window.")
        }
        pictureMap = facts.map
        pointerPoint = facts.pointer
        var elements: [DesktopScreenElement] = []
        for id in elementsOfLastRead.sorted() {
            guard let item = items[id], let frame = frames[item.ref] else { continue }
            elements.append(DesktopScreenElement(id: id, role: item.role, label: item.label, frame: frame, secure: item.secure,
                                                 actionable: !Self.staticRoles.contains(item.role)))
        }
        let lines = DesktopScreenElements.list(items: elements, map: facts.map, blanked: [])
        let place: DesktopScreenBlock.PointerPlace
        if let point = facts.pointer { place = facts.map.pixel(of: point).map { .at(x: $0.x, y: $0.y) } ?? .otherDisplay } else { place = .unknown }
        let front = facts.frontApp.map { (app: $0, window: facts.frontWindow) }
        var notes: [String] = []
        if facts.scaled { notes.append("The picture is scaled to fit one message from that computer.") }
        let text = DesktopScreenBlock.text(map: facts.map, front: front, pointer: place, settle: how, elements: lines, failure: nil, listOn: true,
                                           pictureMissing: false, notes: notes)
        return DesktopScreenBlock(text: text, picture: picture)
    }

    static let staticRoles: Set<String> = ["StaticText", "Text", "Heading", "Group", "Image", "SplitGroup", "Unknown"]

    // MARK: Prints

    /// A 32 by 32 grey print of the display with the front window, made on that computer.
    func print() async -> DesktopPixelPrint? {
        let reply = await send("desktop_print", [:])
        guard !reply.isError, let object = DeviceDesktopJSON.object(reply.text),
              let width = DesktopToolCall.int(object["width"]), let height = DesktopToolCall.int(object["height"]),
              let encoded = object["cells"] as? String, let cells = Data(base64Encoded: encoded), width > 0, cells.count == width * height else { return nil }
        return DesktopPixelPrint(width: width, height: height, cells: [UInt8](cells))
    }

    package func settle(stopped: @escaping () -> Bool) async -> DesktopSettle.Result {
        guard pictureAllowed == true else { return DesktopSettle.Result(outcome: .noSource, first: nil, last: nil, elapsed: 0) }
        return await DesktopSettle().run(sample: { [weak self] in await self?.print() }, stopped: stopped)
    }

    package func windowChanged(first: DesktopPixelPrint?, last: DesktopPixelPrint?) async -> Bool? {
        guard let first, let last, let map = pictureMap, let window = windowFrame else { return nil }
        return DesktopPixelPrint.changed(first, last, inside: window, display: map.display, pointer: pointerPoint, masked: [])
    }

    package func frontState(tree: DesktopTree, print: DesktopPixelPrint?) async -> DesktopStepChange.State {
        DesktopStepChange.State(app: lastApp, window: lastWindow, lines: tree.shown.split(separator: "\n", omittingEmptySubsequences: false).map(String.init), print: print)
    }

    // MARK: Tools

    private func screenPoint(_ call: DesktopToolCall, _ xKey: String = "x", _ yKey: String = "y") -> DesktopPoint? {
        guard let map = pictureMap, let x = DesktopToolCall.number(call.args[xKey]), let y = DesktopToolCall.number(call.args[yKey]) else { return nil }
        return map.point(x: x, y: y)
    }

    private static let noPicture = "there is no current screen picture yet, so there are no pixels to use. Use element ids."

    func performPicture(_ call: DesktopToolCall) async -> DesktopToolResult {
        let args = call.args
        func fail(_ message: String) -> DesktopToolResult { DesktopToolResult(text: "error: \(message)", isError: true) }
        func outside() -> DesktopToolResult { fail("give x and y of the current screen picture. " + (pictureMap?.outsideText ?? "")) }
        switch call.name {
        case "click_at":
            guard pictureMap != nil else { return fail(Self.noPicture) }
            guard let point = screenPoint(call) else { return outside() }
            var request: [String: Any] = ["screen_x": point.x, "screen_y": point.y]
            let twice = DesktopToolCall.int(args["count"]) == 2
            if twice { request["count"] = 2 }
            return result(await send("desktop_click", request), how: twice ? "double clicked" : "clicked")
        case "hover":
            var request: [String: Any]
            if let ref = ref(call) {
                request = ["ref": ref]
            } else {
                if args["id"] != nil { return fail("no element with id \(args["id"] ?? "nil"). Use an id from the latest tree.") }
                guard pictureMap != nil else { return fail(Self.noPicture) }
                guard let point = screenPoint(call) else { return outside() }
                request = ["screen_x": point.x, "screen_y": point.y]
            }
            let reply = await send("desktop_hover", request)
            if !reply.isError { hovering = true }
            return result(reply, how: "hovered")
        case "drag":
            return await drag(call)
        case "element_at":
            guard pictureMap != nil else { return fail(Self.noPicture) }
            guard let point = screenPoint(call) else { return outside() }
            return await elementAt(point)
        case "show_menu":
            guard let ref = ref(call) else { return fail("no element with id \(args["id"] ?? "nil"). Use an id from the latest tree.") }
            return result(await send("desktop_show_menu", ["ref": ref]), how: "opened menu")
        case "menu_bar":
            return await menuBar((args["name"] as? String)?.trimmingCharacters(in: .whitespaces) ?? "")
        case "system_key":
            var request: [String: Any] = ["name": args["name"] as? String ?? ""]
            if let count = DesktopToolCall.int(args["count"]) { request["count"] = count }
            return result(await send("desktop_system_key", request), how: "system key")
        default:
            return await screenshot(call)
        }
    }

    private func drag(_ call: DesktopToolCall) async -> DesktopToolResult {
        let args = call.args
        func fail(_ message: String) -> DesktopToolResult { DesktopToolResult(text: "error: \(message)", isError: true) }
        func end(_ side: String) -> DesktopPoint? {
            if let id = DesktopToolCall.int(args[side + "_id"]) { return items[id].flatMap { frames[$0.ref] }?.center }
            guard let map = pictureMap, let x = DesktopToolCall.number(args[side + "_x"]), let y = DesktopToolCall.number(args[side + "_y"]) else { return nil }
            return map.point(x: x, y: y)
        }
        let usesPixels = args["from_x"] != nil || args["to_x"] != nil || args["path"] != nil
        if usesPixels, pictureMap == nil { return fail(Self.noPicture) }
        guard let from = end("from"), let to = end("to") else {
            return fail("give from_id or from_x and from_y, and to_id or to_x and to_y. Pixels are those of the current screen picture.")
        }
        var route: [DesktopPoint] = [from]
        if let given = args["path"] {
            guard let list = given as? [Any] else { return fail("path is a list of [x, y] points of the current screen picture.") }
            guard list.count <= 200 else { return fail("path takes at most 200 points.") }
            for item in list {
                guard let pair = item as? [Any], pair.count == 2, let x = DesktopToolCall.number(pair[0]), let y = DesktopToolCall.number(pair[1]),
                      let point = pictureMap?.point(x: x, y: y) else { return fail("path is a list of [x, y] points of the current screen picture.") }
                route.append(point)
            }
        }
        route.append(to)
        let path = route.map { [$0.x, $0.y] }
        let reply = await send("desktop_drag", ["path": path])
        guard !reply.isError else { return result(reply) }
        return DesktopToolResult(text: "drag sent. It is not confirmed that the app took it. Look at the screen that follows.", how: "drag")
    }

    private func elementAt(_ point: DesktopPoint) async -> DesktopToolResult {
        let reply = await send("desktop_element_at", ["screen_x": point.x, "screen_y": point.y])
        guard !reply.isError else { return result(reply) }
        guard let object = DeviceDesktopJSON.object(reply.text),
              let ref = object["ref"] as? String else { return DesktopToolResult(text: reply.text, how: "element_at") }
        let role = object["role"] as? String ?? "Group"
        let label = object["name"] as? String ?? ""
        let secure = object["secure"] as? Bool == true
        let id = registry.id(for: "ref\u{1}" + ref)
        items[id] = DesktopTreeText.Item(id: id, ref: ref, role: secure ? "SecureTextField" : role, label: label, secure: secure)
        elementsOfLastRead.insert(id)
        var text = secure ? "textfield (password)" : DesktopScreenElements.role(role) + (label.isEmpty ? "" : " \"\(DesktopScreenElements.label(label, max: 60))\"")
        text += " [\(id)] in \(object["app"] as? String ?? "")"
        if let frame = Self.rect(object["frame"]) {
            frames[ref] = frame
            if let box = pictureMap?.pixelRect(of: frame) {
                text += ", from \(Int(box.x)),\(Int(box.y)) to \(Int(box.x + box.width)),\(Int(box.y + box.height)) in pixels"
            }
        }
        return DesktopToolResult(text: text + ".", how: "element_at")
    }

    private func menuBar(_ name: String) async -> DesktopToolResult {
        let reply = await send("desktop_menu_bar", name.isEmpty ? [:] : ["name": name])
        guard !reply.isError else { return result(reply) }
        if name.isEmpty {
            guard let object = DeviceDesktopJSON.object(reply.text),
                  let list = object["items"] as? [[String: Any]] else { return DesktopToolResult(text: reply.text, how: "listed menu bar") }
            let lines = list.map { item -> String in
                let app = item["app"] as? String ?? "", title = item["name"] as? String ?? ""
                return item["status_item"] as? Bool == true ? "\(app) status item: \(title)" : "\(app) menu: \(title)"
            }
            return DesktopToolResult(text: lines.isEmpty ? "No menu bar items." : lines.joined(separator: "\n"), how: "listed menu bar")
        }
        menuOpen = true
        guard let read = Self.parse(reply.text) else { return DesktopToolResult(text: reply.text, how: "opened menu") }
        let rendered = DesktopTreeText.render(read.tree, app: read.app, window: read.window, registry: registry, heading: "Open menu of")
        for (id, item) in rendered.items { items[id] = item }
        elementsOfLastRead.formUnion(rendered.items.keys)
        frames.merge(read.frames) { _, new in new }
        return DesktopToolResult(text: rendered.text, how: "opened menu")
    }

    private func screenshot(_ call: DesktopToolCall) async -> DesktopToolResult {
        let args = call.args
        func fail(_ message: String) -> DesktopToolResult { DesktopToolResult(text: "error: \(message)", isError: true) }
        if args["region"] is NSNull, args["window"] == nil, args["display"] == nil {
            return DesktopToolResult(text: "There was no working region.", how: "region cleared")
        }
        var request: [String: Any] = [:]
        var what = "a closer look"
        if let raw = args["display"] {
            guard let number = DesktopToolCall.int(raw) else { return fail("display is a number, 1 for the first display.") }
            request["display"] = number
            what = "display \(number)"
        } else if let raw = args["window"] {
            guard let named = windowNamed(raw) else { return fail("no window \(raw). Call list_windows first.") }
            request["app"] = named.app
            request["window"] = named.title
            what = "that window"
        } else if let region = args["region"] as? [String: Any] {
            guard let x = DesktopToolCall.number(region["x"]), let y = DesktopToolCall.number(region["y"]),
                  let width = DesktopToolCall.number(region["width"]), let height = DesktopToolCall.number(region["height"]), width > 0, height > 0 else {
                return fail("region needs x, y, width and height in pixels of the current screen picture.")
            }
            guard let map = pictureMap else { return fail(Self.noPicture) }
            guard let corner = map.point(x: x, y: y),
                  let far = map.point(x: x + width, y: y + height) ?? map.point(x: min(x + width, Double(map.width)), y: min(y + height, Double(map.height))) else {
                return fail(map.outsideText)
            }
            request["region"] = ["x": corner.x, "y": corner.y, "width": far.x - corner.x, "height": far.y - corner.y]
            request["display"] = map.displayNumber
        } else {
            return fail("The current screen is already at the end of every message. Use screenshot only with display, window or region.")
        }
        let reply = await send("desktop_screen", request.merging(["long_edge": 1_024]) { current, _ in current })
        guard !reply.isError else { return result(reply) }
        guard let image = reply.images.first else { return fail("the app answered without a picture.") }
        var text = "A picture of \(what) comes with the next screen. Its pixels are not for click_at: click_at takes pixels of the current screen picture."
        if args["keep"] as? Bool == true {
            text += " A working region at full resolution is not kept on this run: this is one picture, scaled to fit one message."
        }
        return DesktopToolResult(text: text, image: image, how: "closer look")
    }
}
