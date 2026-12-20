import XCTest
@testable import IronPetCore

/// S392, S393: how bright a frame and the front window's region are, and the Helper log line for a frame. S403: the dev build's saved frames.
final class DesktopFrameBrightnessTests: XCTestCase {
    private let stats = DesktopFrameCheck.Stats(width: 1280, height: 800)
    /// Cells 4 to 21 across and 3 to 21 down hold the window (a picture rect of 177, 88, 711 x 445 pixels).
    private let window = DesktopRect(x: 177, y: 88, width: 711, height: 445)

    private func print(inside: UInt8, outside: UInt8 = 120, edges: Bool = false) -> DesktopPixelPrint {
        var cells = [UInt8](repeating: outside, count: 1024)
        for row in 0..<32 {
            for column in 0..<32 {
                let centre = DesktopPoint(x: (Double(column) + 0.5) * 40, y: (Double(row) + 0.5) * 25)
                if centre.x >= window.x, centre.x <= window.x + window.width, centre.y >= window.y, centre.y <= window.y + window.height {
                    cells[row * 32 + column] = inside
                    if edges, (row + column) % 3 == 0 { cells[row * 32 + column] = inside &+ 40 }
                }
            }
        }
        return DesktopPixelPrint(width: 32, height: 32, cells: cells)
    }

    func testABlackWindowRegionInsideAFrameWithContentIsBlack() {
        let measured = DesktopFrameBrightness.measure(print: print(inside: 0), stats: stats, window: window, blanked: [])
        XCTAssertTrue(measured.regionIsBlack)
        XCTAssertEqual(measured.region?.mean ?? 1, 0, accuracy: 0.001)
        XCTAssertGreaterThan(measured.mean, 0.2, "the rest of the display has content")
    }

    func testADarkModeWindowIsNotBlack() {
        let measured = DesktopFrameBrightness.measure(print: print(inside: 30, edges: true), stats: stats, window: window, blanked: [])
        XCTAssertFalse(measured.regionIsBlack)
        XCTAssertEqual(measured.region?.mean ?? 0, 0.14, accuracy: 0.05)
    }

    func testARegionPaintedOnPurposeIsNotJudged() {
        let measured = DesktopFrameBrightness.measure(print: print(inside: 0), stats: stats, window: window, blanked: [window])
        XCTAssertNil(measured.region, "all of the window is painted on purpose")
        XCTAssertFalse(measured.regionIsBlack)
        XCTAssertGreaterThan(measured.paintedShare, 0.2)
    }

    func testOnlyTheCellsOutsideThePaintedFieldsAreJudged() {
        let field = DesktopRect(x: 300, y: 200, width: 200, height: 60)
        let measured = DesktopFrameBrightness.measure(print: print(inside: 90), stats: stats, window: window, blanked: [field])
        XCTAssertFalse(measured.regionIsBlack)
        XCTAssertEqual(measured.region?.mean ?? 0, 90.0 / 255, accuracy: 0.01)
    }

    func testNoFrontWindowGivesNoRegion() {
        XCTAssertNil(DesktopFrameBrightness.measure(print: print(inside: 0), stats: stats, window: nil, blanked: []).region)
    }

    func testTheHelperLogLineHasTheSourceTheMeansAndThePaintedShare() {
        let brightness = DesktopFrameBrightness(mean: 0.43, region: .init(mean: 0.31, spread: 90), paintedShare: 0.314)
        var facts = DesktopFrameFacts(app: "Calendar", origin: .stream, brightness: brightness, painted: .no, paintedShare: 0)
        XCTAssertEqual(facts.logLine, "Frame: source stream, mean 0.43, front window Calendar mean 0.31 (painted: no), painted 31 %")
        facts = DesktopFrameFacts(app: "Calendar", origin: .oneShotDisplay, brightness: brightness, painted: .unread, paintedShare: 0)
        XCTAssertEqual(facts.logLine, "Frame: source one-shot display, mean 0.43, front window Calendar mean 0.31 (painted: unread), painted 31 %")
        facts = DesktopFrameFacts(app: "Calendar", origin: .window, brightness: nil, painted: .privacy, paintedShare: 0.04)
        XCTAssertEqual(facts.logLine, "Frame: source window, mean n/a, front window Calendar mean n/a (painted: privacy), painted 4 %")
    }

    func testTheBlackTextNamesTheMeasuredMeanAndNothingElse() {
        let brightness = DesktopFrameBrightness(mean: 0.4, region: .init(mean: 0.01, spread: 0), paintedShare: 0)
        let facts = DesktopFrameFacts(app: "Calendar", origin: .oneShotDisplay, brightness: brightness, painted: .no, paintedShare: 0, blackAfterAllCaptures: true, treeRead: false)
        XCTAssertEqual(facts.blackText, "No usable picture of Calendar's window this step: the capture came back black (mean 0.01).")
        XCTAssertTrue(facts.measuredBlack)
    }

    // MARK: S403

    private func makeTemporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("frames-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    /// S435: the setting or the variable switches saving on in any build; the variable wins; relative paths and git repositories are refused.
    func testFramesAreSavedFromTheSettingOrTheVariableWhateverTheBuild() throws {
        let root = try makeTemporaryFolder()
        let target = root.appendingPathComponent("frames").path
        let other = root.appendingPathComponent("other").path
        // Compare as URLs: Windows spells the same folder with slashes or backslashes.
        let targetPath = URL(fileURLWithPath: target, isDirectory: true).standardizedFileURL.path
        XCTAssertEqual(DesktopFrameSaver.folder(setting: target, environment: [:])?.path, targetPath, "the setting alone")
        XCTAssertEqual(DesktopFrameSaver.folder(setting: "", environment: [DesktopFrameSaver.variable: target])?.path, targetPath, "the variable alone")
        XCTAssertEqual(DesktopFrameSaver.folder(setting: other, environment: [DesktopFrameSaver.variable: target])?.path, targetPath, "the variable wins")
        XCTAssertNil(DesktopFrameSaver.folder(setting: "", environment: [:]), "both empty means off")
        XCTAssertNil(DesktopFrameSaver.folder(setting: other, environment: [DesktopFrameSaver.variable: "relative/frames"]), "an unusable variable still wins")
        XCTAssertNil(DesktopFrameSaver.folder(setting: "relative/frames", environment: [:]))
        XCTAssertEqual(DesktopFrameSaver.folder(setting: "~/.ironpet/helper-frames", environment: [:])?.path,
                       URL(fileURLWithPath: ("~/.ironpet/helper-frames" as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL.path)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        XCTAssertNil(DesktopFrameSaver.folder(setting: target, environment: [:]), "never inside a git repository")
        XCTAssertNil(DesktopFrameSaver.folder(setting: "", environment: [DesktopFrameSaver.variable: target]))
    }

    /// S435: the config key is empty by default, an old config decodes to it, and it round-trips.
    func testTheSettingIsEmptyByDefaultAndRoundTrips() throws {
        XCTAssertEqual(Config.DesktopControl().saveFramesFolder, "")
        let old = try JSONDecoder().decode(Config.DesktopControl.self, from: Data(#"{"enabled":true}"#.utf8))
        XCTAssertEqual(old.saveFramesFolder, "")
        var control = Config.DesktopControl()
        control.saveFramesFolder = "/Users/Shared/pr1092-frames"
        let back = try JSONDecoder().decode(Config.DesktopControl.self, from: JSONEncoder().encode(control))
        XCTAssertEqual(back.saveFramesFolder, "/Users/Shared/pr1092-frames")
    }

    /// S437: at most 500 frames (the oldest go first) and none older than 7 days, counted from the injected clock; other files stay.
    func testTheFolderKeepsAtMost500FramesAndNothingOlderThanSevenDays() throws {
        let folder = try makeTemporaryFolder()
        let fm = FileManager.default
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        func frame(_ name: String, daysOld: Double, minutesOld: Double = 0) throws {
            for ext in ["png", "json"] {
                let url = folder.appendingPathComponent(name + "." + ext)
                try Data([1]).write(to: url)
                try fm.setAttributes([.modificationDate: now.addingTimeInterval(-daysOld * 86_400 - minutesOld * 60)], ofItemAtPath: url.path)
            }
        }
        try frame("20261201-000000-001-stream", daysOld: 8)
        try frame("20261218-000000-001-stream", daysOld: 6.9)
        try Data([1]).write(to: folder.appendingPathComponent("notes.txt"))
        for index in 0..<4 { try frame(String(format: "20261219-000000-%03d-stream", index), daysOld: 0, minutesOld: Double(100 - index)) }
        _ = DesktopFrameSaver(folder: folder, png: { _ in nil }, now: { now }, maxFrames: 3)
        var names = Set(try fm.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".png") }.map { $0.replacingOccurrences(of: ".png", with: "") })
        XCTAssertFalse(names.contains("20261201-000000-001-stream"), "older than 7 days")
        XCTAssertEqual(names.count, 3, "at most three kept")
        XCTAssertTrue(names.contains("20261219-000000-003-stream"), "the newest stays")
        XCTAssertFalse(names.contains("20261218-000000-001-stream"), "the oldest of the rest goes first")
        XCTAssertTrue(fm.fileExists(atPath: folder.appendingPathComponent("notes.txt").path), "a file the saver did not name is never touched")
        XCTAssertFalse(fm.fileExists(atPath: folder.appendingPathComponent("20261201-000000-001-stream.json").path), "the JSON goes with its frame")
        names.removeAll()
    }

    func testAnEmptyFolderIsCreatedPrivate() throws {
        let folder = try makeTemporaryFolder().appendingPathComponent("new")
        let saver = DesktopFrameSaver(folder: folder, png: { _ in Data([0x89]) })
        XCTAssertNotNil(saver.save(picture: DesktopPicture(data: Data([1]), mediaType: "image/jpeg"), facts: nil, screenBlock: "", task: "20261219-000000", step: 1))
        let mode = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o700)
    }

    func testASavedFrameIsAPNGWithAJSONOfItsFacts() throws {
        let folder = try makeTemporaryFolder().appendingPathComponent("out")
        let saver = DesktopFrameSaver(folder: folder, png: { _ in Data([0x89, 0x50, 0x4E, 0x47]) })
        let brightness = DesktopFrameBrightness(mean: 0.43, region: .init(mean: 0.31, spread: 90), paintedShare: 0.1)
        var facts = DesktopFrameFacts(app: "Calendar", origin: .oneShotDisplay, brightness: brightness, painted: .privacy, paintedShare: 0.1)
        facts.capturedAt = Date(timeIntervalSince1970: 1_000)
        facts.actionEnd = Date(timeIntervalSince1970: 990)
        facts.blanks = [.init(x: 10, y: 20, width: 30, height: 40, reason: "password field")]
        let name = saver.save(picture: DesktopPicture(data: Data([0xFF, 0xD8]), mediaType: "image/jpeg", width: 1280, height: 800), facts: facts,
                              screenBlock: "Screen:\nCalendar", task: "20261219-001500", step: 2)
        XCTAssertEqual(name, "20261219-001500-002-one-shot-display")
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("20261219-001500-002-one-shot-display.png")), Data([0x89, 0x50, 0x4E, 0x47]))
        let json = try Data(contentsOf: folder.appendingPathComponent("20261219-001500-002-one-shot-display.json"))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let record = try decoder.decode(DesktopFrameRecord.self, from: json)
        XCTAssertEqual(record.source, "one-shot-display")
        XCTAssertEqual(record.windowMean ?? 0, 0.31, accuracy: 0.001)
        XCTAssertEqual(record.painted, "privacy")
        XCTAssertEqual(record.blanks.first?.reason, "password field")
        XCTAssertEqual(record.screenBlock, "Screen:\nCalendar")
        XCTAssertEqual(record.capturedAt, Date(timeIntervalSince1970: 1_000))
    }

    func testNothingIsWrittenWhenThePictureCannotBeDecoded() throws {
        let folder = try makeTemporaryFolder().appendingPathComponent("none")
        let saver = DesktopFrameSaver(folder: folder, png: { _ in nil })
        XCTAssertNil(saver.save(picture: DesktopPicture(data: Data([1]), mediaType: "image/jpeg"), facts: nil, screenBlock: "", task: "t", step: 1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }
}
