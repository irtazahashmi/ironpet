import XCTest
@testable import IronPetCore

/// #1359: voice stays quiet for a meeting only while its microphone is in use, not while the recording is transcribed and summarised.
final class MeetingVoiceQuietTests: XCTestCase {
    /// S2: a meeting that is finishing or summarising gives no reason, and neither does any other phase after the recording.
    func testNoReasonAfterTheRecordingHasStopped() {
        for phase in [MeetingPhase.finishing, .summarizing, .done, .idle] {
            XCTAssertFalse(phase.holdsMicrophone, "\(phase)")
            XCTAssertNil(MeetingPhase.voiceQuietReason(phase, isStarting: false), "\(phase)")
        }
    }

    /// S4: a running recording, or a start that is opening the microphone, is "a meeting recording".
    func testARunningOrStartingRecordingIsAReason() {
        XCTAssertEqual(MeetingPhase.voiceQuietReason(.recording, isStarting: false), "a meeting recording")
        for phase in [MeetingPhase.idle, .choosing, .done] {
            XCTAssertEqual(MeetingPhase.voiceQuietReason(phase, isStarting: true), "a meeting recording", "\(phase)")
        }
    }

    @MainActor
    func testTheRecorderAsksThePredicate() async {
        let recorder = UnsupportedMeetingRecorder()
        XCTAssertNil(recorder.voiceQuietReason)
    }
}
