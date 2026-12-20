import Foundation

/// The current screen for the model, and `element_at`.
extension ServiceDesktopScreen {
    /// The screen block of now: the text with the element list, the picture of the display that holds the front window, and nothing
    /// else. Without Screen Recording access the text says so and the request works from the elements.
    func screenBlock(settle: DesktopScreenBlock.Settle, listOn: Bool, tree: DesktopTree? = nil) async -> DesktopScreenBlock {
        var failure: String?
        var listed: [DesktopListedElement] = []
        if listOn {
            switch await service.screenElements() {
            case .success(let elements): listed = elements
            case .failure(let problem): failure = problem.message
            }
        }
        switch await service.screenPicture() {
        case .failure(let problem):
            pictureMap = nil
            let recordingOff = problem.message == DesktopService.screenRecordingOffText
            // The model is told the real reason, never that the screen is black or unreadable because of our own capture.
            let withText = problem.message == DesktopService.noUsablePictureText || problem.message == DesktopFrameStamp.notRefreshedText
                || problem.message.hasPrefix("No usable picture of ")
            let reason = recordingOff ? "No picture: Screen Recording access is off. Work from the elements, read_window and element_at."
                : withText ? problem.message + " Work from the window's text, read_window and element_at."
                : "No picture this step: \(problem.message) Work from the elements, read_window and element_at."
            var text = DesktopScreenBlock.text(map: nil, front: nil, pointer: .unknown, settle: settle, elements: [], failure: failure,
                                               listOn: listOn, pictureMissing: true, missingReason: reason)
            // Without a picture there are no pixels for the list, so the tree stands in for it. A picture that came back empty carries the
            // window's text for that turn whatever the list setting is.
            if let tree, listOn || withText {
                text += "\nThe front window as a tree:\n" + DesktopScreenBlock.cut(tree.shown)
            }
            return DesktopScreenBlock(text: text, log: problem.log, frame: problem.frame)
        case .success(let shot):
            pictureMap = shot.map
            var elements: [DesktopScreenElement] = []
            for item in listed {
                let id = elementID(ref: item.ref, role: item.role, label: item.label, secure: item.secure)
                var element = DesktopScreenElement(id: id, role: item.role, label: item.label, frame: item.frame, secure: item.secure,
                                                   actionable: item.actionable)
                element.help = item.help
                elements.append(element)
            }
            let lines = DesktopScreenElements.list(items: elements, map: shot.map, blanked: [])
            let front = shot.frontApp.map { (app: $0, window: shot.frontWindow) }
            let text = DesktopScreenBlock.text(map: shot.map, front: front, pointer: shot.pointer, settle: settle, elements: lines,
                                               failure: failure, listOn: listOn, pictureMissing: false, notes: shot.notes)
            // The note for the app in front goes at the end of this block, after the cache breakpoint, so the cached prefix is unchanged.
            let note = shot.frontBundleId.flatMap { DesktopAppNotes.note(for: $0) }.map { "\nApp note: " + $0 } ?? ""
            var block = DesktopScreenBlock(text: text + note, picture: shot.picture, log: shot.log, frame: shot.frame)
            block.tiles = shot.tiles
            await addWorkingRegion(to: &block, map: shot.map)
            return block
        }
    }

    package func setPictureLimit(_ limit: DesktopImageLimit, tiles: Bool) {
        service.imageLimit = limit
        service.tilesAllowed = tiles
    }

    package func settle(stopped: @escaping () -> Bool) async -> DesktopSettle.Result {
        await DesktopSettle().run(sample: { [service] in await service.screenPrint() }, stopped: stopped)
    }

    package func screenBlock(after: DesktopSettle.Outcome?, tree: DesktopTree) async -> DesktopScreenBlock {
        let how: DesktopScreenBlock.Settle
        switch after {
        case .none, .noSource, .stopped?: how = .first
        case .settled(let seconds)?: how = .settled(after: seconds)
        case .stillChanging?: how = .stillChanging(after: DesktopSettle.cap)
        }
        return await screenBlock(settle: how, listOn: elementListOn(), tree: tree)
    }

    package func frontState(tree: DesktopTree, print: DesktopPixelPrint?) async -> DesktopStepChange.State {
        let names = await service.frontNames()
        return DesktopStepChange.State(app: names.app, window: names.window,
                                       lines: tree.shown.split(separator: "\n", omittingEmptySubsequences: false).map(String.init), print: print)
    }

    /// The id the model uses for the element with this ref: the one the tree text gave it, else a new one that `press` and the other tools
    /// accept as well.
    func elementID(ref: String, role: String, label: String, secure: Bool) -> Int {
        if let known = items.first(where: { $0.value.ref == ref && lastRead.contains($0.key) })?.key { return known }
        let id = registry.id(for: "ref\u{1}" + ref)
        items[id] = DesktopTreeText.Item(id: id, ref: ref, role: secure ? "SecureTextField" : role, label: label, secure: secure)
        lastRead.insert(id)
        return id
    }

    /// `element_at`: pixels of the current picture to the element there.
    func elementAtTool(_ call: DesktopToolCall) async -> DesktopToolResult {
        func fail(_ message: String) -> DesktopToolResult { DesktopToolResult(text: "error: \(message)", isError: true) }
        guard let x = (call.args["x"] as? NSNumber)?.doubleValue, let y = (call.args["y"] as? NSNumber)?.doubleValue else {
            return fail("give x and y, pixels of the current screen picture.")
        }
        guard let map = pictureMap else { return fail("there is no current screen picture yet, so there are no pixels to read.") }
        guard let point = map.point(x: x, y: y) else { return fail(map.outsideText.prefix(1).uppercased() + map.outsideText.dropFirst()) }
        switch await service.elementAt(point) {
        case .failure(let failure):
            return fail(failure.message)
        case .success(let hit):
            var text = hit.secure ? "textfield (password)" : DesktopScreenElements.role(hit.role) + (hit.label.isEmpty ? "" : " \"\(DesktopScreenElements.label(hit.label, max: 60))\"")
            if let ref = hit.ref {
                let id = elementID(ref: ref, role: hit.role, label: hit.label, secure: hit.secure)
                text += " [\(id)]"
            }
            text += " in \(hit.app)"
            if let frame = hit.frame, let rect = map.pixelRect(of: frame) {
                text += ", from \(Int(rect.x)),\(Int(rect.y)) to \(Int(rect.x + rect.width)),\(Int(rect.y + rect.height)) in pixels"
            }
            return DesktopToolResult(text: text + ".", how: "element_at")
        }
    }
}
