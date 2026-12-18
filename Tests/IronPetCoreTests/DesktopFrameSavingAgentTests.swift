import XCTest
@testable import IronPetCore

/// S403: the frames the model receives are saved by a dev build, and the Helper log line names the file.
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
