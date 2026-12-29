import XCTest
@testable import IronPetMacServer

final class GraphicsFootprintLogTests: XCTestCase {
    private let mb: Int64 = 1_048_576

    func testALineHasTheActionAndTheNumbersOnly() {
        let line = GraphicsFootprint.line(action: "speech.transcribe", before: 12 * mb, after: 14 * mb, active: ["capture.display"])
        XCTAssertEqual(line, "speech.transcribe graphics 12 MB -> 14 MB (+2 MB)")
    }

    func testAShrinkShowsAMinus() {
        XCTAssertEqual(GraphicsFootprint.line(action: "ocr.recognize", before: 20 * mb, after: 5 * mb, active: []), "ocr.recognize graphics 20 MB -> 5 MB (-15 MB)")
    }

    func testGrowthOverTheThresholdNamesTheActionsRunningAtTheSameTime() {
        let line = GraphicsFootprint.line(action: "meeting.diarize", before: 10 * mb, after: 700 * mb, active: ["capture.display", "speech.transcribe"])
        XCTAssertEqual(line, "meeting.diarize graphics 10 MB -> 700 MB (+690 MB) grew more than 500 MB, also running: capture.display, speech.transcribe")
        XCTAssertTrue(GraphicsFootprint.line(action: "a", before: 0, after: 600 * mb, active: []).hasSuffix("also running: nothing else"))
    }

    func testTrackReturnsTheResultAndRethrows() async throws {
        let value = try await GraphicsFootprint.track("test.ok") { 7 }
        XCTAssertEqual(value, 7)
        struct Boom: Error {}
        do {
            _ = try await GraphicsFootprint.track("test.fail") { () async throws -> Int in throw Boom() }
            XCTFail("should throw")
        } catch is Boom {}
        XCTAssertEqual(try GraphicsFootprint.trackSync("test.sync") { 3 }, 3)
    }

    func testTheSystemReportsAFootprint() {
        XCTAssertNotNil(GraphicsFootprint.current())
    }
}

final class GraphicsFootprintHookTests: XCTestCase {
    /// `start` returns the call that ends the run, so Core code can wrap a run it cannot name this file for.
    func testStartReturnsAnEndThatCanRunOnce() {
        let end = GraphicsFootprint.start("test.hook")
        end()
        GraphicsFootprint.mark("test.mark")
    }
}
