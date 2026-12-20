import XCTest
@testable import IronPetCore

/// S403, S435: the frames the model receives are saved in any build when the setting or variable is on, and the Helper log line names the file.
@MainActor
final class DesktopFrameSavingAgentTests: XCTestCase {
    func testEveryPictureTheModelGetsIsSavedAndTheFrameLineNamesTheFile() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agent-frames-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let screen = FakeScreen()
        let facts = DesktopFrameFacts(app: "Calendar", origin: .stream, brightness: DesktopFrameBrightness(mean: 0.4, region: .init(mean: 0.3, spread: 60), paintedShare: 0),
                                      painted: .no, paintedShare: 0)
        screen.screenBlockHook = {
            DesktopScreenBlock(text: "Screen:\nCalendar", picture: DesktopPicture(data: Data([0xFF, 0xD8]), mediaType: "image/jpeg", width: 1280, height: 800),
                               log: [facts.logLine], frame: facts)
        }
        let agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
        let provider = FakeProvider([[DesktopToolCall(name: "done", args: ["summary": "ok", "check": "The Calendar window lists Gym.", "outcome": "done"])]])
        agent.makeProvider = { provider }
        agent.frameSaver = DesktopFrameSaver(folder: folder, png: { _ in Data([0x89, 0x50]) })
        var lines: [String] = []
        agent.writeLog = { lines.append($0) }
        _ = await agent.run(transcript: "when is my next gym appointment", timing: DesktopTiming(), gate: nil)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        XCTAssertEqual(files.count, 2, "\(files)")
        XCTAssertTrue(files[0].hasSuffix("-001-stream.json"), files[0])
        XCTAssertTrue(files[1].hasSuffix("-001-stream.png"), files[1])
        let line = try XCTUnwrap(lines.first { $0.hasPrefix("Frame:") })
        XCTAssertTrue(line.hasSuffix(" [file \(files[1].dropLast(4))]"), line)
        XCTAssertFalse(line.contains("Gym"), "no window text in the log")
    }

    /// S435: the saver is asked for at every picture, so the setting can be turned on or off while the helper runs.
    func testTheSettingIsReadAtEveryPictureAndOffMeansNothingIsWritten() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agent-frames-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let screen = FakeScreen()
        screen.screenBlockHook = {
            DesktopScreenBlock(text: "Screen:\nCalendar", picture: DesktopPicture(data: Data([0xFF, 0xD8]), mediaType: "image/jpeg", width: 1280, height: 800), log: [], frame: nil)
        }
        let agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
        agent.makeProvider = { FakeProvider([[DesktopToolCall(name: "done", args: ["summary": "ok", "check": "The Calendar window lists Gym.", "outcome": "done"])]]) }
        var on = false
        agent.frameSaverProvider = { on ? DesktopFrameSaver(folder: folder, png: { _ in Data([0x89]) }) : nil }
        _ = await agent.run(transcript: "first", timing: DesktopTiming(), gate: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "off: nothing is written")
        on = true
        _ = await agent.run(transcript: "second", timing: DesktopTiming(), gate: nil)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty, "on: the next picture is saved")
    }

    /// S580, S581: the working region's picture is saved next to its frame, its fields are in the JSON, and a page that is not storable
    /// saves neither.
    func testTheRegionPictureIsSavedNextToTheFrameWithItsFieldsAndSkippedForANotStorablePage() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agent-frames-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let region = DesktopRegionFacts(x: 2210, y: 600, width: 269, height: 564, sourceScale: 1, outputScale: 1, pixelWidth: 269, pixelHeight: 564)
        func block(storable: Bool) -> DesktopScreenBlock {
            var facts = DesktopFrameFacts(app: "Chrome", origin: .stream, brightness: nil, painted: .no, paintedShare: 0)
            facts.pageNotStorable = !storable
            return DesktopScreenBlock(text: "Screen:\nChrome", picture: DesktopPicture(data: Data([0xFF, 0xD8]), mediaType: "image/jpeg", width: 1280, height: 536),
                                      region: DesktopPicture(data: Data([0xFF, 0xD8, 1]), mediaType: "image/jpeg", width: 269, height: 564), regionFacts: region,
                                      log: [facts.logLine], frame: facts)
        }
        for storable in [true, false] {
            try? FileManager.default.removeItem(at: folder)
            let screen = FakeScreen()
            screen.screenBlockHook = { block(storable: storable) }
            let agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
            let provider = FakeProvider([[DesktopToolCall(name: "done", args: ["summary": "ok", "check": "The board shows it.", "outcome": "done"])]])
            agent.makeProvider = { provider }
            agent.frameSaver = DesktopFrameSaver(folder: folder, png: { _ in Data([0x89, 0x50]) })
            _ = await agent.run(transcript: "play", timing: DesktopTiming(), gate: nil)
            let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()) ?? []
            if storable {
                XCTAssertEqual(files.count, 3, "\(files)")
                XCTAssertTrue(files.contains { $0.hasSuffix("-001-stream-region.png") }, "\(files)")
                let json = try XCTUnwrap(files.first { $0.hasSuffix(".json") })
                let text = try String(contentsOf: folder.appendingPathComponent(json))
                for key in ["\"region\"", "\"sourceScale\"", "\"outputScale\"", "\"pixelWidth\"", "\"pixelHeight\""] { XCTAssertTrue(text.contains(key), key) }
            } else {
                XCTAssertTrue(files.isEmpty, "a page that is not storable saves neither: \(files)")
            }
        }
    }

    /// S598, S599: in tiles mode every tile is written next to the whole picture, the JSON has the picture's fields, and a page that is not
    /// storable saves none of them.
    func testEachTileIsSavedNextToTheWholePictureAndNoneForANotStorablePage() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agent-frames-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let display = DesktopRect(x: 0, y: 0, width: 6016, height: 3384)
        let plan = DesktopImageLimits.plan(display: display, limit: DesktopImageLimits.claudeHigh)
        func block(storable: Bool) -> DesktopScreenBlock {
            var facts = DesktopFrameFacts(app: "Chrome", origin: .stream, brightness: nil, painted: .no, paintedShare: 0)
            facts.pageNotStorable = !storable
            facts.picture = DesktopPictureFacts(display: display, plan: plan)
            var block = DesktopScreenBlock(text: "Screen:\nChrome", picture: DesktopPicture(data: Data([0xFF, 0xD8]), mediaType: "image/jpeg", width: plan.width, height: plan.height),
                                           log: [facts.logLine], frame: facts)
            block.tiles = plan.tiles.map { DesktopPicture(data: Data([0xFF, 0xD8, UInt8($0.x % 100)]), mediaType: "image/jpeg", width: $0.width, height: $0.height) }
            return block
        }
        for storable in [true, false] {
            try? FileManager.default.removeItem(at: folder)
            let screen = FakeScreen()
            screen.screenBlockHook = { block(storable: storable) }
            let agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
            let provider = FakeProvider([[DesktopToolCall(name: "done", args: ["summary": "ok", "check": "The board shows it.", "outcome": "done"])]])
            agent.makeProvider = { provider }
            agent.frameSaver = DesktopFrameSaver(folder: folder, png: { _ in Data([0x89, 0x50]) })
            _ = await agent.run(transcript: "play", timing: DesktopTiming(), gate: nil)
            let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()) ?? []
            if storable {
                XCTAssertEqual(files.count, 4, "\(files)")
                XCTAssertTrue(files.contains { $0.hasSuffix("-001-stream-tile1.png") }, "\(files)")
                XCTAssertTrue(files.contains { $0.hasSuffix("-001-stream-tile2.png") }, "\(files)")
                let json = try XCTUnwrap(files.first { $0.hasSuffix(".json") })
                let text = try String(contentsOf: folder.appendingPathComponent(json))
                for key in ["\"picture\"", "\"mode\"", "\"tiles\"", "\"pointsPerPixel\"", "\"limit\""] { XCTAssertTrue(text.contains(key), key) }
            } else {
                XCTAssertTrue(files.isEmpty, "a page that is not storable saves no tile either: \(files)")
            }
        }
    }

    func testWithoutASaverNothingIsWritten() async throws {
        let screen = FakeScreen()
        let agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
        let provider = FakeProvider([[DesktopToolCall(name: "done", args: ["summary": "ok", "check": "The window shows it.", "outcome": "done"])]])
        agent.makeProvider = { provider }
        var lines: [String] = []
        agent.writeLog = { lines.append($0) }
        _ = await agent.run(transcript: "hello", timing: DesktopTiming(), gate: nil)
        XCTAssertFalse(lines.contains { $0.contains("[file") })
    }
}
