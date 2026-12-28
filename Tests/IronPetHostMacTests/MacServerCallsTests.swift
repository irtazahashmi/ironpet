import Foundation
import XCTest
import IronPetKit
@testable import IronPetCore
@testable import IronPetMacServer

/// A call app window in gallery view: the user, one person with a microphone on, and one with it off.
private struct FakeZoom: CallRosterReading {
    var bundleID: String { ZoomRosterParser.bundleID }
    var speaker: String
    func read() -> CallRoster? {
        let frame = CallFrame(x: 0, y: 0, width: 100, height: 100)
        return CallRoster(tiles: [CallTile(name: "Mara Lindqvist", micOn: true, frame: frame), CallTile(name: speaker, micOn: true, frame: frame),
                                  CallTile(name: "Jonas Ekholm", micOn: false, frame: frame)],
                          localName: "Mara Lindqvist", windowFrame: CallFrame(x: 0, y: 0, width: 500, height: 300))
    }
}

/// S3: the call monitor of the Mac server offers to record a call and names the speakers from the call app's window.
@MainActor
final class MacServerCallsTests: XCTestCase {
    private var dir: URL!
    private var config: ConfigStore!
    private var store: BubbleStore!
    private var bubbles: BubblesAPI!
    private var recorded: [String] = []
    private var stopped = 0
    private var busy = false
    private var recording = false
    private var supported = true
    private var time = Date(timeIntervalSince1970: 1000)
    private var clock: TimeInterval = 0

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-calls-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        config = ConfigStore(file: dir.appendingPathComponent("config.json"))
        config.update { $0.meetings.enabled = true }
        store = BubbleStore()
        bubbles = BubblesAPI(store: store)
        recorded = []
        stopped = 0
        busy = false
        recording = false
        supported = true
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    private func make(clients: @escaping @Sendable () -> [MicClient]) -> MacServerCalls {
        let detector = CallDetector(source: { [] }, now: { [unowned self] in time }, debounce: 10, ownPID: 1, ownBundleID: "dev.ironpet")
        let monitor = CallMonitor(detector: detector, slowThreshold: 2, maxBackoff: 60, uptime: { [unowned self] in clock }, query: clients)
        let recorder = MacServerCalls.Recorder(
            canRecord: { [unowned self] in supported }, isBusy: { [unowned self] in busy }, isRecording: { [unowned self] in recording },
            record: { [unowned self] id, name in recorded.append("\(id)|\(name)") }, stop: { [unowned self] in stopped += 1 })
        return MacServerCalls(bubbles: bubbles, config: config, recorder: recorder, appName: { $0 == "us.zoom.xos" ? "Zoom" : $0 }, monitor: monitor)
    }

    private func pollAndWait(_ calls: MacServerCalls) async {
        let done = expectation(description: "polled")
        calls.monitor.onPolled = { done.fulfill() }
        calls.monitor.poll()
        await fulfillment(of: [done], timeout: 5)
    }

    func testACallThatHoldsTheMicrophoneOffersToRecordAndRecordStartsIt() async throws {
        let calls = make { [MicClient(pid: 50, bundleID: "us.zoom.xos")] }
        calls.refresh()
        XCTAssertTrue(calls.monitor.isRunning)
        await pollAndWait(calls)
        time = time.addingTimeInterval(11)
        clock += 100
        await pollAndWait(calls)
        let bubble = try XCTUnwrap(store.bubbles.first { $0.id == MacServerCalls.bubbleID })
        XCTAssertEqual(bubble.title, "Looks like a call in Zoom. Record it?")
        XCTAssertEqual(bubble.actions.map(\.id), ["record", "not-now", "ignore"])

        try bubbles.press(PressBubbleRequest(bubble: MacServerCalls.bubbleID, action: "record"))
        XCTAssertEqual(recorded, ["us.zoom.xos|Zoom"])
        XCTAssertTrue(store.bubbles.isEmpty)
        calls.stop()
    }

    func testIgnoreAddsTheAppToTheListAndNotNowSnoozesTheCall() async throws {
        let calls = make { [] }
        calls.callEvent("us.zoom.xos", started: true)
        try bubbles.press(PressBubbleRequest(bubble: MacServerCalls.bubbleID, action: "not-now"))
        calls.callEvent("us.zoom.xos", started: true)
        XCTAssertTrue(store.bubbles.isEmpty, "a declined call is not offered again")
        calls.callEvent("us.zoom.xos", started: false)
        calls.callEvent("us.zoom.xos", started: true)
        try bubbles.press(PressBubbleRequest(bubble: MacServerCalls.bubbleID, action: "ignore"))
        XCTAssertEqual(config.config.meetings.ignoredMicApps, ["us.zoom.xos"])
    }

    func testAHostWithNoRecorderOffersNothing() async {
        supported = false
        let calls = make { [] }
        calls.refresh()
        calls.callEvent("us.zoom.xos", started: true)
        XCTAssertFalse(calls.monitor.isRunning)
        XCTAssertTrue(store.bubbles.isEmpty)
    }

    func testTheEndOfARecordedCallOffersToStop() async throws {
        let calls = make { [] }
        calls.callEvent("us.zoom.xos", started: true)
        try bubbles.press(PressBubbleRequest(bubble: MacServerCalls.bubbleID, action: "record"))
        recording = true
        calls.callEvent("us.zoom.xos", started: false)
        XCTAssertEqual(store.bubbles.first?.title, "Call ended. Stop recording?")
        try bubbles.press(PressBubbleRequest(bubble: MacServerCalls.bubbleID, action: "stop"))
        XCTAssertEqual(stopped, 1)
    }

    func testTurningTheOfferOffStopsTheMonitor() async {
        let calls = make { [] }
        calls.refresh()
        XCTAssertTrue(calls.monitor.isRunning)
        config.update { $0.meetings.offerToRecordCalls = false }
        calls.refresh()
        XCTAssertFalse(calls.monitor.isRunning)
    }

    func testTheRosterSessionNamesTheSpeakerShownInTheCallWindow() async throws {
        XCTAssertTrue(MacServerCalls.rosterReader(bundleID: ZoomRosterParser.bundleID) is ZoomRosterReader)
        XCTAssertTrue(MacServerCalls.rosterReader(bundleID: TeamsRosterParser.bundleID) is TeamsRosterReader)
        XCTAssertTrue(MacServerCalls.rosterReader(bundleID: MeetRosterParser.bundleID) is MeetRosterReader)
        XCTAssertNil(MacServerCalls.rosterReader(bundleID: "com.example.other"))

        let session = MacServerCalls.RosterSession(reader: FakeZoom(speaker: "Ines Duarte"), since: Date().addingTimeInterval(-5))
        session.begin()
        defer { session.end() }
        for _ in 0..<40 where session.timeline.samples.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(session.timeline.samples.first?.name, "Ines Duarte")
    }
}
