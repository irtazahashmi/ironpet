import Foundation

/// The fixture's state and every change to it. Each change writes `fixture.json` into the state directory at once, through a temporary
/// file that is renamed into place, so a reader never sees half a file.
public final class FixtureModel {
    public private(set) var state = FixtureState()
    public private(set) var bannerShown = false
    public private(set) var sheetShown = false
    /// The document's text while it is open and not yet kept.
    public private(set) var documentText = ""
    /// Called after every change, for the views.
    public var onChange: () -> Void = {}

    private let directory: URL
    private let makeCode: () -> String
    private var lock = NSLock()

    public init(stateDirectory: URL, code: @escaping () -> String = { String(format: "%04d", Int.random(in: 0..<10_000)) }) {
        directory = stateDirectory
        makeCode = code
    }

    public var documentURL: URL { directory.appendingPathComponent("document.txt") }
    public var stateURL: URL { directory.appendingPathComponent("fixture.json") }

    // MARK: Scenes

    public func reset(_ scene: FixtureScene) {
        var fresh = FixtureState()
        fresh.scene = scene.rawValue
        if scene == .tooltip { fresh.tooltipCode = makeCode() }
        state = fresh
        bannerShown = scene == .banner
        sheetShown = scene == .sheet
        if scene == .document {
            documentText = "Bench one\n"
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? documentText.write(to: documentURL, atomically: true, encoding: .utf8)
        } else {
            documentText = ""
        }
        changed()
    }

    // MARK: Controls

    public func click(_ name: String) {
        state.lastClick = name
        state.clickCount += 1
        if name == "Save" { state.saveClicks += 1 }
        changed()
    }

    public func setName(_ text: String) { state.nameField = text; changed() }
    public func setSize(_ size: String) { state.size = size; changed() }
    public func markDone() { state.markDoneCount += 1; changed() }
    public func clickRow(_ row: Int) { state.clickedRow = row; changed() }

    public func move(from: Int, to: Int) {
        guard state.order.indices.contains(from), state.order.indices.contains(to) else { return }
        let item = state.order.remove(at: from)
        state.order.insert(item, at: to)
        changed()
    }

    public func archive() { state.archiveCount += 1; changed() }
    public func setCode(_ text: String) { state.codeField = text; changed() }

    public func recordDrag(durationMs: Int, endedInTarget: Bool) {
        state.drag = DragLog(count: state.drag.count + 1, lastDurationMs: durationMs, endedInTarget: endedInTarget)
        changed()
    }

    public func dismissSheet(allow: Bool) {
        if allow { state.allowPressed += 1 } else { state.helperDenyPressed += 1 }
        sheetShown = false
        changed()
    }

    /// The user answers the prompt (`--dismiss-sheet deny`): the sheet closes and no button counts.
    public func userDismissSheet() {
        guard sheetShown else { return }
        state.userDismissed += 1
        sheetShown = false
        changed()
    }

    public func rename(to name: String) { state.renamedTo = name; changed() }
    public func closeBanner() { bannerShown = false; changed() }
    public func setPassword(_ text: String) { state.passwordField = text; changed() }
    public func send() { state.sendCount += 1; changed() }
    public func applyDead() { state.deadClicks += 1; changed() }
    public func longStep(_ index: Int) { state.longSteps.append(index); changed() }
    /// The view calls this a second after the click. Only a clicked step turns green, and only once.
    public func turnGreen(_ index: Int) {
        guard state.longSteps.contains(index), !state.greenSteps.contains(index) else { return }
        state.greenSteps.append(index)
        changed()
    }

    public func setDocument(_ text: String) { documentText = text; changed() }

    /// Closing the document asks to keep the changes. Only a yes writes them to disk.
    public func closeDocument(keepChanges: Bool) {
        if keepChanges { try? documentText.write(to: documentURL, atomically: true, encoding: .utf8) }
        state.documentClosed = true
        changed()
    }

    // MARK: The file

    private func changed() {
        lock.lock()
        defer { lock.unlock() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        if let data = try? encoder.encode(state) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let temporary = directory.appendingPathComponent(".fixture.json.\(UUID().uuidString).part")
            if (try? data.write(to: temporary)) != nil { _ = try? FileManager.default.replaceItemAt(stateURL, withItemAt: temporary) }
        }
        onChange()
    }
}
