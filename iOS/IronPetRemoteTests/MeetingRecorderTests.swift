import IronPetKit
import XCTest
@testable import IronPetRemote

/// A microphone the test feeds by hand.
private final class ScriptedMic: MicSource {
    var onFailure: (@Sendable (String) -> Void)?
    var onInterrupted: (@Sendable (String) -> Void)?
    private var continuation: AsyncStream<Data>.Continuation?
    private(set) var stopped = false

    func start() async throws -> AsyncStream<Data> {
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        self.continuation = continuation
        return stream
    }
    func feed(seconds: Double) { continuation?.yield(Data(repeating: 3, count: Int(seconds * 32_000))) }
    func feed(_ pcm: Data) { continuation?.yield(pcm) }
    func stop() { stopped = true; continuation?.finish() }
}

private final class DeniedMic: MicSource {
    var onFailure: (@Sendable (String) -> Void)?
    var onInterrupted: (@Sendable (String) -> Void)?
    func start() async throws -> AsyncStream<Data> { throw MicError.denied }
    func stop() {}
}

@MainActor
private final class FakeActivity: RecordingActivityControlling {
    private(set) var started: [Date] = []
    private(set) var ended = 0
    func start(startedAt: Date) -> LiveActivityStart { started.append(startedAt); return .shown }
    private(set) var updates: [MeetingRecordingAttributes.ContentState] = []
    private(set) var last: MeetingRecordingAttributes.ContentState?
    func update(_ content: MeetingRecordingAttributes.ContentState) { updates.append(content) }
    func end(_ content: MeetingRecordingAttributes.ContentState) { ended += 1; last = content }
}

/// A Mac that keeps chunks by index, and is away until told otherwise.
private final class RecordingMac: MeetingRecordingTransport, MeetingUploadTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var reachable = false
    private(set) var chunks: [Int: Data] = [:]
    private(set) var completions: [Int] = []

    func setReachable(_ value: Bool) { lock.withLock { reachable = value } }
    private func check() throws { if !reachable { throw ClientError.transport("offline") } }

    func sendRecordingChunk(id: String, index: Int, data: Data) async throws { try lock.withLock { try check(); chunks[index] = chunks[index] ?? data } }
    func completeRecording(id: String, count: Int, startedAt: Date) async throws {
        try lock.withLock {
            try check()
            guard (0..<count).allSatisfy({ chunks[$0] != nil }) else { throw ClientError.api(status: 409, code: "conflict", message: "missing") }
            completions.append(count)
        }
    }
    func beginUpload(_ start: RemoteUploadStart) async throws -> RemoteUploadStatus { throw ClientError.transport("unused") }
    func uploadStatus(id: String) async throws -> RemoteUploadStatus { throw ClientError.transport("unused") }
    func sendUploadPart(id: String, offset: Int64, data: Data) async throws -> RemoteUploadStatus { throw ClientError.transport("unused") }
    func completeUpload(id: String) async throws {}
}

/// A Mac that refuses every recording for good.
private struct RefusingTransport: MeetingRecordingTransport {
    func sendRecordingChunk(id: String, index: Int, data: Data) async throws { throw ClientError.api(status: 400, code: "invalid", message: "Too long") }
    func completeRecording(id: String, count: Int, startedAt: Date) async throws { throw ClientError.api(status: 400, code: "invalid", message: "Too long") }
}

@MainActor
final class MeetingRecorderTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-recorder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<300 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
    }

    /// #919: what is typed while the phone records is on disk at once, and a relaunch after the app was killed still has it.
    func testNotesTypedWhileRecordingSurviveTheAppBeingKilled() async throws {
        let folder = dir.appendingPathComponent("recordings")
        let queue = MeetingRecordingQueue(folder: folder)
        let mic = ScriptedMic()
        let recorder = MeetingRecorder(queue: queue, makeSource: { mic }, activity: FakeActivity())
        recorder.start()
        try await wait { recorder.currentID != nil }
        let id = try XCTUnwrap(recorder.currentID)
        recorder.notes = "budget is 40k"
        XCTAssertEqual(queue.notes(id), "budget is 40k")
        mic.feed(seconds: 31)
        try await wait { queue.pending.first?.chunkCount == 1 }

        // Nothing is stopped: a new queue and recorder on the same folder are a relaunch.
        let relaunched = MeetingRecordingQueue(folder: folder)
        _ = MeetingRecorder(queue: relaunched, makeSource: { ScriptedMic() }, activity: FakeActivity())
        XCTAssertEqual(relaunched.pending.map(\.stopped), [true])
        XCTAssertEqual(relaunched.notes(id), "budget is 40k")
        recorder.stop()
    }

    // S1
    func testRecordAndStopSendsEveryChunkToTheMacAndCompletesTheRecording() async throws {
        let mac = RecordingMac()
        mac.setReachable(true)
        let queue = MeetingRecordingQueue(folder: dir.appendingPathComponent("recordings"))
        let mic = ScriptedMic()
        let activity = FakeActivity()
        let recorder = MeetingRecorder(queue: queue, makeSource: { mic }, activity: activity, isInBackground: { false })
        let uploads = MeetingUploadsModel(queue: MeetingUploadQueue(folder: dir.appendingPathComponent("uploads")), transport: mac,
                                          recordings: queue, recordingTransport: mac, retryDelay: .milliseconds(20))
        recorder.onChunk = { uploads.kick() }
        var confirmed = 0
        uploads.onConfirmed = { confirmed += 1 }

        recorder.start()
        try await wait { recorder.state == .recording }
        XCTAssertEqual(activity.started.count, 1, "the Live Activity starts with the recording")
        mic.feed(seconds: 70)
        try await wait { mac.chunks.count == 2 }
        XCTAssertEqual(mac.chunks.count, 2, "two full 30 s chunks go out while the recording runs")
        XCTAssertTrue(mac.completions.isEmpty)
        recorder.stop()
        try await wait { !mac.completions.isEmpty }
        XCTAssertEqual(mac.completions, [3], "the last 10 s is the third chunk")
        XCTAssertEqual(mac.chunks.mapValues { MeetingRecordingFormat.wav(pcm: Data(repeating: 3, count: $0.count - 44)) == $0 }.values.filter { !$0 }.count, 0)
        XCTAssertEqual(recorder.state, .idle)
        XCTAssertEqual(activity.ended, 0, "the Live Activity follows the recording to the Mac")
        XCTAssertEqual(activity.updates.last?.phase, .queued)
        try await wait { queue.pending.isEmpty }
        XCTAssertEqual(queue.pending, [])
        XCTAssertGreaterThan(confirmed, 0, "the list of meetings reads again")
    }

    // S4
    func testTheMacBeingAwayForTheWholeRecordingKeepsEveryChunkUntilItIsBack() async throws {
        let mac = RecordingMac()
        let queue = MeetingRecordingQueue(folder: dir.appendingPathComponent("recordings"))
        let mic = ScriptedMic()
        let recorder = MeetingRecorder(queue: queue, makeSource: { mic }, activity: FakeActivity())
        let uploads = MeetingUploadsModel(queue: MeetingUploadQueue(folder: dir.appendingPathComponent("uploads")), transport: mac,
                                          recordings: queue, recordingTransport: mac, retryDelay: .milliseconds(20))
        recorder.onChunk = { uploads.kick() }
        recorder.start()
        try await wait { recorder.state == .recording }
        mic.feed(seconds: 65)
        try await wait { queue.pending.first?.chunkCount == 2 }
        recorder.stop()
        try await wait { recorder.state == .idle }
        let id = try XCTUnwrap(queue.pending.first?.id)
        XCTAssertEqual(queue.unconfirmed(id), [0, 1, 2], "nothing was deleted while the Mac was away")
        XCTAssertTrue(mac.chunks.isEmpty)
        mac.setReachable(true)
        try await wait { queue.pending.isEmpty }
        XCTAssertEqual(mac.chunks.keys.sorted(), [0, 1, 2])
        XCTAssertEqual(mac.completions, [3])
    }

    func testARecordingTheAppWasKilledInIsSentAsAMeetingOnTheNextLaunch() throws {
        let queue = MeetingRecordingQueue(folder: dir.appendingPathComponent("recordings"))
        let recording = try queue.begin()
        try queue.append(recording.id, wav: MeetingRecordingFormat.wav(pcm: Data(count: 640)))
        _ = MeetingRecorder(queue: queue, makeSource: { ScriptedMic() }, activity: FakeActivity())
        XCTAssertEqual(queue.pending.first?.stopped, true)
    }

    // S4: the recorder feeds the throttle, so a burst of audio sends one level when the interval ends, and the activity follows the
    // recording through the queue until the transport that works on it reports the last stage.
    func testTheLiveActivityGetsTheLastLevelOfABurstAndFollowsTheRecordingToTheEnd() async throws {
        let queue = MeetingRecordingQueue(folder: dir.appendingPathComponent("recordings"))
        let mic = ScriptedMic()
        let activity = FakeActivity()
        var time = Date(timeIntervalSince1970: 1_000)
        var timers: [@MainActor () -> Void] = []
        let recorder = MeetingRecorder(queue: queue, makeSource: { mic }, activity: activity, now: { time }, schedule: { _, action in timers.append(action) }, isInBackground: { false })
        recorder.start()
        try await wait { recorder.state == .recording }
        let loud = Data((0..<3_200).flatMap { _ in [UInt8(0x80), 0x3E] })
        mic.feed(seconds: 0.05)
        mic.feed(loud)
        try await wait { !timers.isEmpty }
        XCTAssertTrue(activity.updates.isEmpty, "the burst is held inside the interval")
        time += 1.1
        let due = timers
        timers = []
        for action in due { action() }
        XCTAssertEqual(activity.updates.map(\.level), [VoiceActivityMapping.step(VoiceModel.level(of: loud))], "the newest level goes out when the interval ends")

        let id = try XCTUnwrap(recorder.currentID)
        recorder.stop()
        try await wait { recorder.state == .idle }
        XCTAssertEqual(activity.updates.last?.phase, .queued, "the recording is queued and the activity stays up")
        XCTAssertEqual(activity.ended, 0)
        recorder.processing("another", .saved, final: true)
        XCTAssertEqual(activity.ended, 0, "a report for another recording changes nothing")
        recorder.processing(id, .transcribingOnPhone, final: false)
        XCTAssertEqual(activity.updates.last?.phase, .transcribingOnPhone)
        recorder.processing(id, .saved, final: true)
        XCTAssertEqual(activity.ended, 1)
        XCTAssertEqual(activity.last?.phase, .saved)
        recorder.processing(id, .sentToMac, final: true)
        XCTAssertEqual(activity.ended, 1, "a recording ends its activity once")
    }

    // S4: the Mac gives no signal that it transcribes, so a recording that reached it shows as sent.
    func testARecordingThatReachedTheMacShowsAsSent() async throws {
        let queue = MeetingRecordingQueue(folder: dir.appendingPathComponent("recordings"))
        let mic = ScriptedMic()
        let activity = FakeActivity()
        let recorder = MeetingRecorder(queue: queue, makeSource: { mic }, activity: activity)
        recorder.start()
        try await wait { recorder.state == .recording }
        mic.feed(seconds: 1)
        let id = try XCTUnwrap(recorder.currentID)
        recorder.stop()
        try await wait { recorder.state == .idle }
        recorder.processing(id, .sentToMac, final: true)
        XCTAssertEqual(activity.last?.phase, .sentToMac)
    }

    // S4: a recording with no audio is dropped by the queue and never reported, so its activity ends when the recording does.
    func testARecordingWithNoAudioEndsItsActivityAtOnce() async throws {
        let queue = MeetingRecordingQueue(folder: dir.appendingPathComponent("recordings"))
        let mic = ScriptedMic()
        let activity = FakeActivity()
        let recorder = MeetingRecorder(queue: queue, makeSource: { mic }, activity: activity)
        recorder.start()
        try await wait { recorder.state == .recording }
        recorder.stop()
        try await wait { recorder.state == .idle }
        XCTAssertEqual(activity.ended, 1)
        XCTAssertEqual(activity.last?.phase, .failed)
    }

    // S4: the Mac refuses a recording for good. The queue keeps it with the reason, and the activity ends with that reason.
    func testARecordingTheMacRefusedEndsItsActivityWithTheReason() async throws {
        let queue = MeetingRecordingQueue(folder: dir.appendingPathComponent("recordings"))
        let mic = ScriptedMic()
        let activity = FakeActivity()
        let recorder = MeetingRecorder(queue: queue, makeSource: { mic }, activity: activity, isInBackground: { false })
        recorder.start()
        try await wait { recorder.state == .recording }
        mic.feed(seconds: 1)
        recorder.stop()
        try await wait { recorder.state == .idle }
        let id = try XCTUnwrap(queue.pending.first?.id)
        let refusing = RefusingTransport()
        await queue.drain(using: refusing)
        recorder.drained()
        XCTAssertEqual(queue.pending.first(where: { $0.id == id })?.failure, "Too long")
        XCTAssertEqual(activity.last?.phase, .failed)
        XCTAssertEqual(activity.last?.detail, "Too long")
    }

    func testADeniedMicrophoneShowsItsReasonAndLeavesNothingBehind() async throws {
        let queue = MeetingRecordingQueue(folder: dir.appendingPathComponent("recordings"))
        let activity = FakeActivity()
        let recorder = MeetingRecorder(queue: queue, makeSource: { DeniedMic() }, activity: activity)
        recorder.start()
        try await wait { recorder.message != nil }
        XCTAssertEqual(recorder.message, MicError.denied.errorDescription)
        XCTAssertEqual(recorder.state, .idle)
        // The activity starts before the microphone, as an AudioRecordingIntent needs, and ends again when the start fails.
        XCTAssertEqual(activity.started.count, 1)
        XCTAssertEqual(activity.ended, 1)
        XCTAssertEqual(queue.pending, [])
    }

    // S2: the parts a simulator test can reach. Background audio and the Live Activity itself need a device.
    func testTheAppDeclaresBackgroundAudioAndLiveActivities() throws {
        let info = Bundle(for: MeetingRecorder.self).infoDictionary ?? [:]
        XCTAssertEqual(info["UIBackgroundModes"] as? [String], ["audio"])
        XCTAssertEqual(info["NSSupportsLiveActivities"] as? Bool, true)
        let attributes = MeetingRecordingAttributes(startedAt: Date(timeIntervalSince1970: 1_795_000_000))
        XCTAssertEqual(attributes.startedAt.timeIntervalSince1970, 1_795_000_000)
    }

    func testTheStopIntentReachesTheRecorder() async throws {
        let queue = MeetingRecordingQueue(folder: dir.appendingPathComponent("recordings"))
        let mic = ScriptedMic()
        let recorder = MeetingRecorder(queue: queue, makeSource: { mic }, activity: FakeActivity())
        recorder.start()
        try await wait { recorder.state == .recording }
        _ = try await StopMeetingRecordingIntent().perform()
        try await wait { recorder.state == .idle }
        XCTAssertTrue(mic.stopped)
        XCTAssertEqual(recorder.state, .idle)
    }
}


// Live Activity phases after Stop (#1097).
@MainActor
final class MeetingRecorderActivityTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-recorder-activity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<300 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
    }

    private struct Rig {
        let recorder: MeetingRecorder
        let queue: MeetingRecordingQueue
        let mic: ScriptedMic
        let activity: FakeActivity
        var background: Box
    }

    final class Box { var value = false }

    private func rig() -> Rig {
        let queue = MeetingRecordingQueue(folder: dir.appendingPathComponent("recordings"))
        let mic = ScriptedMic()
        let activity = FakeActivity()
        let box = Box()
        // The timers never run, so a held update would show as a missing one.
        let recorder = MeetingRecorder(queue: queue, makeSource: { mic }, activity: activity, schedule: { _, _ in }, isInBackground: { box.value })
        return Rig(recorder: recorder, queue: queue, mic: mic, activity: activity, background: box)
    }

    private func recordAndStop(_ rig: Rig, seconds: Double = 1) async throws {
        rig.recorder.start()
        try await wait { rig.recorder.state == .recording }
        if seconds > 0 { rig.mic.feed(seconds: seconds) }
        rig.recorder.stop()
        try await wait { rig.recorder.state == .idle }
    }

    // S1
    func testStopSendsANonRecordingPhaseAtOnce() async throws {
        let rig = rig()
        try await recordAndStop(rig)
        XCTAssertNotNil(rig.activity.updates.last)
        XCTAssertNotEqual(rig.activity.updates.last?.phase, .recording)
        XCTAssertEqual(rig.activity.updates.last?.phase, .queued)
    }

    // S2
    func testTheLiveActivityStopStopsWithANonRecordingPhase() async throws {
        let rig = rig()
        rig.recorder.start()
        try await wait { rig.recorder.state == .recording }
        rig.mic.feed(seconds: 1)
        NotificationCenter.default.post(name: .stopMeetingRecording, object: nil)
        try await wait { rig.recorder.state == .idle }
        XCTAssertEqual(rig.activity.updates.last?.phase, .queued)
    }

    // S3
    func testStoppingInTheBackgroundEndsTheActivityAsQueued() async throws {
        let rig = rig()
        rig.background.value = true
        try await recordAndStop(rig)
        XCTAssertEqual(rig.activity.ended, 1)
        XCTAssertEqual(rig.activity.last?.phase, .queued)
        rig.recorder.processing(rig.queue.pending.first?.id ?? "", .saved, final: true)
        XCTAssertEqual(rig.activity.ended, 1, "a late report does nothing")
    }

    // S3
    func testGoingToTheBackgroundEndsALingeringActivityOnce() async throws {
        let rig = rig()
        try await recordAndStop(rig)
        XCTAssertEqual(rig.activity.ended, 0)
        rig.recorder.enteredBackground()
        XCTAssertEqual(rig.activity.ended, 1)
        XCTAssertEqual(rig.activity.last?.phase, .queued)
        rig.recorder.enteredBackground()
        XCTAssertEqual(rig.activity.ended, 1)
    }

    // S3
    func testGoingToTheBackgroundDuringARecordingEndsNothing() async throws {
        let rig = rig()
        rig.recorder.start()
        try await wait { rig.recorder.state == .recording }
        rig.recorder.enteredBackground()
        XCTAssertEqual(rig.activity.ended, 0)
        rig.recorder.stop()
    }

    // S3
    func testARecordingWithNoAudioInTheBackgroundEndsFailed() async throws {
        let rig = rig()
        rig.background.value = true
        try await recordAndStop(rig, seconds: 0)
        XCTAssertEqual(rig.activity.ended, 1)
        XCTAssertEqual(rig.activity.last?.phase, .failed)
        XCTAssertEqual(rig.activity.last?.detail, "No audio was recorded.")
    }

    // S4
    func testAQueuedRecordingEndsQueuedWhenAFinishedDrainLeavesIt() async throws {
        let rig = rig()
        try await recordAndStop(rig)
        rig.recorder.processing(try XCTUnwrap(rig.queue.pending.first?.id), .transcribingOnPhone, final: false)
        XCTAssertEqual(rig.activity.ended, 0)
        rig.recorder.drained()
        XCTAssertEqual(rig.activity.ended, 1)
        XCTAssertEqual(rig.activity.last?.phase, .queued)
    }

    // S4
    func testADrainWhileRecordingEndsNothing() async throws {
        let rig = rig()
        rig.recorder.start()
        try await wait { rig.recorder.state == .recording }
        rig.recorder.drained()
        XCTAssertEqual(rig.activity.ended, 0)
        rig.recorder.stop()
    }
}
