import IronPetKit
import XCTest
@testable import IronPetRemote

/// What the wrapper around the recording transport tells the recorder's Live Activity.
final class MeetingProcessingReportTests: XCTestCase {
    private struct Step: Equatable {
        var id: String
        var stage: MeetingActivitySnapshot.Stage
        var final: Bool
    }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var steps: [Step] = []
        func add(_ step: Step) { lock.withLock { steps.append(step) } }
        var all: [Step] { lock.withLock { steps } }
    }

    private struct Transport: MeetingRecordingTransport {
        var fails = false
        func sendRecordingChunk(id: String, index: Int, data: Data) async throws { if fails { throw URLError(.notConnectedToInternet) } }
        func completeRecording(id: String, count: Int, startedAt: Date) async throws { if fails { throw URLError(.notConnectedToInternet) } }
    }

    private func wrap(_ place: MeetingProcessingReport.Place, fails: Bool = false) -> (MeetingProcessingReport, Log) {
        let log = Log()
        return (MeetingProcessingReport(transport: Transport(fails: fails), place: place) { log.add(Step(id: $0, stage: $1, final: $2)) }, log)
    }

    // S4
    func testThePhoneReportsTranscribingWhileItWorksAndSavedWhenItIsDone() async throws {
        let (transport, log) = wrap(.phone)
        try await transport.sendRecordingChunk(id: "r", index: 0, data: Data())
        try await transport.completeRecording(id: "r", count: 1, startedAt: Date())
        XCTAssertEqual(log.all, [Step(id: "r", stage: .transcribingOnPhone, final: false), Step(id: "r", stage: .transcribingOnPhone, final: false),
                                 Step(id: "r", stage: .saved, final: true)])
    }

    // S4
    func testTheMacReportsNothingUntilItHoldsTheWholeRecording() async throws {
        let (transport, log) = wrap(.mac)
        try await transport.sendRecordingChunk(id: "r", index: 0, data: Data())
        XCTAssertEqual(log.all, [])
        try await transport.completeRecording(id: "r", count: 1, startedAt: Date())
        XCTAssertEqual(log.all, [Step(id: "r", stage: .sentToMac, final: true)])
    }

    // S4
    func testAFailureReportsQueuedAndStillThrowsSoTheQueueTriesAgain() async {
        let (transport, log) = wrap(.mac, fails: true)
        do { try await transport.completeRecording(id: "r", count: 1, startedAt: Date()); XCTFail("it must throw") } catch {}
        XCTAssertEqual(log.all, [Step(id: "r", stage: .queued, final: false)])
    }
}
