import XCTest
@testable import IronPetRemote

/// The state-to-content mappings of both Live Activities and the throttle they share. Live Activities do not run in the simulator, so
/// what the lock screen draws is checked by hand on a phone.
final class LiveActivityContentTests: XCTestCase {
    private typealias Voice = VoiceListeningAttributes.ContentState
    private typealias Meeting = MeetingRecordingAttributes.ContentState

    private func voice(_ change: (inout VoiceActivitySnapshot) -> Void) -> Voice {
        var snapshot = VoiceActivitySnapshot(voiceModeOn: true)
        change(&snapshot)
        return VoiceActivityMapping.content(snapshot)
    }

    // S1
    func testEachVoiceStateMapsToItsOwnContent() {
        XCTAssertEqual(voice { $0.recording = true }, Voice(phase: .listening))
        XCTAssertEqual(voice { $0.recording = true; $0.hearing = true; $0.level = 0.5 }.phase, .hearing)
        XCTAssertEqual(voice { $0.recording = true; $0.connecting = true }, Voice(phase: .connecting))
        XCTAssertEqual(voice { $0.recording = true; $0.muted = true }, Voice(phase: .muted))
        XCTAssertEqual(voice { $0.transcribing = true }, Voice(phase: .sending))
        XCTAssertEqual(voice { $0.waitingForReply = true }, Voice(phase: .waiting))
        XCTAssertEqual(voice { $0.speaking = true; $0.replyText = "Hi" }, Voice(phase: .replying, detail: "Hi"))
        XCTAssertEqual(VoiceActivityMapping.content(.init(voiceModeOn: false)), Voice(phase: .stopped))
        XCTAssertEqual(VoiceActivityMapping.content(.init(voiceModeOn: false, reason: "The connection to the Mac closed.")),
                       Voice(phase: .failed, detail: "The connection to the Mac closed."))
        XCTAssertEqual(VoiceActivityMapping.content(.init(voiceModeOn: false, reason: "")), Voice(phase: .stopped))
    }

    // S1
    func testOnlyAnEndedPhaseHidesTheStopButton() {
        let ended: Set<VoicePhase> = [.stopped, .failed]
        for phase in [VoicePhase.listening, .hearing, .muted, .connecting, .sending, .waiting, .replying, .stopped, .failed] {
            XCTAssertEqual(Voice(phase: phase).listening, !ended.contains(phase), "\(phase)")
        }
    }

    // S1
    func testTheUserSpeakingOverAReplyShowsHearing() {
        XCTAssertEqual(voice { $0.recording = true; $0.hearing = true; $0.speaking = true; $0.level = 1 }, Voice(phase: .hearing, level: 5))
    }

    // S3
    func testAReplyShowsReplyingWithAShortPreview() {
        let text = "  First line\n\nsecond   line " + String(repeating: "word ", count: 40)
        let content = voice { $0.speaking = true; $0.replyText = text }
        XCTAssertEqual(content.phase, .replying)
        XCTAssertTrue(content.detail?.hasPrefix("First line second line word") == true)
        XCTAssertEqual(content.detail?.count, VoiceActivityMapping.previewLimit)
        XCTAssertTrue(content.detail?.hasSuffix("…") == true)
        XCTAssertNil(voice { $0.speaking = true; $0.replyText = "  \n" }.detail, "no text yet, no preview")
        XCTAssertNil(voice { $0.speaking = true }.detail)
    }

    func testTheLevelIsCutIntoFiveSteps() {
        XCTAssertEqual([0, 0.09, 0.1, 0.5, 0.95, 1, 3, -1].map { VoiceActivityMapping.step(Float($0)) }, [0, 0, 1, 3, 5, 5, 5, 0])
    }

    /// A throttle with a clock and a scheduler the test runs by hand, so no test sleeps.
    @MainActor
    private final class Rig<Content: LevelledContent> {
        var time = Date(timeIntervalSince1970: 1_000)
        var sent: [Content] = []
        var timers: [(delay: TimeInterval, action: @MainActor () -> Void)] = []
        lazy var throttle = ActivityThrottle<Content>(interval: 1, now: { [unowned self] in time },
                                                      schedule: { [unowned self] in timers.append(($0, $1)) }, send: { [unowned self] in sent.append($0) })
        /// Moves the clock and runs the timers that are due.
        func advance(_ seconds: TimeInterval) {
            time += seconds
            let due = timers
            timers = []
            for timer in due { timer.action() }
        }
    }

    // S2
    @MainActor
    func testTheThrottleSendsAStateChangeAtOnceAndALevelChangeAtMostOncePerInterval() {
        let rig = Rig<Voice>()
        rig.throttle.submit(Voice(phase: .listening))
        rig.throttle.submit(Voice(phase: .hearing, level: 1))
        XCTAssertEqual(rig.sent.map(\.phase), [.listening, .hearing], "the first content and a new state go out at once")
        rig.advance(0.1)
        rig.throttle.submit(Voice(phase: .hearing, level: 3))
        rig.advance(0.4)
        rig.throttle.submit(Voice(phase: .hearing, level: 4))
        XCTAssertEqual(rig.sent.count, 2, "level changes inside the interval wait")
        rig.advance(10)
        rig.throttle.submit(Voice(phase: .hearing, level: 4))
        XCTAssertEqual(rig.sent.count, 3, "after the interval the changed level goes out")
        rig.throttle.submit(Voice(phase: .hearing, level: 4))
        XCTAssertEqual(rig.sent.count, 3, "no change, nothing to send")
        rig.advance(0.01)
        rig.throttle.submit(Voice(phase: .replying, detail: "Hi"))
        XCTAssertEqual(rig.sent.last?.phase, .replying, "a state change ignores the interval")
    }

    // S2
    @MainActor
    func testTheLastLevelOfABurstGoesOutWhenTheIntervalEnds() {
        let rig = Rig<Voice>()
        rig.throttle.submit(Voice(phase: .hearing, level: 1))
        for level in [2, 5, 3, 4] {
            rig.advance(0.1)
            rig.throttle.submit(Voice(phase: .hearing, level: level))
        }
        XCTAssertEqual(rig.sent.map(\.level), [1], "the burst is held")
        XCTAssertEqual(rig.timers.count, 1, "one timer waits for the end of the interval")
        rig.advance(0.7)
        XCTAssertEqual(rig.sent.map(\.level), [1, 4], "the newest level goes out, not the loudest or the first")
        rig.advance(5)
        XCTAssertEqual(rig.sent.count, 2, "nothing more is held")
    }

    // S2
    @MainActor
    func testAHeldLevelIsDroppedWhenTheStateChangesFirst() {
        let rig = Rig<Voice>()
        rig.throttle.submit(Voice(phase: .hearing, level: 1))
        rig.advance(0.1)
        rig.throttle.submit(Voice(phase: .hearing, level: 4))
        rig.throttle.submit(Voice(phase: .waiting))
        rig.advance(2)
        XCTAssertEqual(rig.sent.map(\.phase), [.hearing, .waiting], "the stale level does not follow the new state")
    }

    // S1
    func testOnlyTheRecordingPhaseHasTheRecordingLook() {
        let phases: [MeetingPhase] = [.recording, .interrupted, .saving, .queued, .transcribingOnPhone, .sentToMac, .saved, .failed]
        XCTAssertEqual(phases.filter { $0.tone == .recording }, [.recording])
        XCTAssertEqual(phases.filter { $0.symbol == "record.circle" }, [.recording])
        XCTAssertEqual(phases.filter { $0.tone == .problem }, [.interrupted, .failed])
        XCTAssertEqual(MeetingPhase.saved.tone, .done)
        XCTAssertEqual(MeetingPhase.queued.symbol, "clock")
    }

    // S4
    func testEachMeetingStateMapsToItsOwnContent() {
        func content(_ change: (inout MeetingActivitySnapshot) -> Void) -> Meeting {
            var snapshot = MeetingActivitySnapshot()
            change(&snapshot)
            return MeetingActivityMapping.content(snapshot)
        }
        XCTAssertEqual(content { $0.level = 0.5 }, Meeting(phase: .recording, level: 3))
        XCTAssertEqual(content { $0.interruption = "A call took the microphone." }, Meeting(phase: .interrupted, detail: "A call took the microphone."))
        XCTAssertEqual(content { $0.stage = .saving }, Meeting(phase: .saving))
        XCTAssertEqual(content { $0.stage = .queued }, Meeting(phase: .queued))
        XCTAssertEqual(content { $0.stage = .transcribingOnPhone }, Meeting(phase: .transcribingOnPhone))
        XCTAssertEqual(content { $0.stage = .sentToMac }, Meeting(phase: .sentToMac))
        XCTAssertEqual(content { $0.stage = .saved }, Meeting(phase: .saved))
        XCTAssertTrue(Meeting(phase: .recording).recording)
        XCTAssertFalse(Meeting(phase: .saving).recording)
    }

    // S4
    @MainActor
    func testTheMeetingLevelUsesTheSameThrottle() {
        let rig = Rig<Meeting>()
        rig.throttle.submit(Meeting(phase: .recording))
        rig.advance(0.2)
        rig.throttle.submit(Meeting(phase: .recording, level: 4))
        XCTAssertEqual(rig.sent.count, 1)
        rig.throttle.submit(Meeting(phase: .interrupted, level: 0, detail: "A call"))
        XCTAssertEqual(rig.sent.last?.phase, .interrupted, "a state change goes out at once")
        rig.advance(0.1)
        rig.throttle.submit(Meeting(phase: .interrupted, level: 2, detail: "A call"))
        rig.advance(1)
        XCTAssertEqual(rig.sent.last?.level, 2, "the held level follows")
    }

    // S4
    func testProcessEndsTheActivityOnlyWhenNoRunFollows() {
        typealias Model = StandaloneMeetingsModel
        XCTAssertEqual(Model.gate(draining: true, ready: true), .busy, "a run in progress is never cut short")
        XCTAssertEqual(Model.gate(draining: true, ready: false), .busy)
        XCTAssertEqual(Model.gate(draining: false, ready: false), .waitingForModel, "no model: the activity ends as queued")
        XCTAssertEqual(Model.gate(draining: false, ready: true), .run)
        XCTAssertTrue(Model.followUpRuns(ready: true, pending: true, isRecording: false), "a follow-up run keeps the activity up")
        XCTAssertFalse(Model.followUpRuns(ready: true, pending: false, isRecording: false))
        XCTAssertFalse(Model.followUpRuns(ready: true, pending: true, isRecording: true))
        XCTAssertFalse(Model.followUpRuns(ready: false, pending: true, isRecording: false))
    }
}
