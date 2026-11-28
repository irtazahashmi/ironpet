import AppIntents
import IronPetKit
import XCTest
@testable import IronPetRemote

/// The Action button entry to room recording. What only a real phone can show (the button, the locked screen, the microphone in
/// the background) is checked by hand.
@MainActor
final class StartRecordingIntentTests: XCTestCase {
    override func setUp() async throws { RecordLaunch.shared.handler = nil }
    override func tearDown() async throws {
        RecordLaunch.shared.handler = nil
        RecordLaunch.timeout = .seconds(10)
    }

    // S1
    func testARequestBeforeTheTabsExistWaitsForTheHandlerAndStartsRecording() async {
        var starts = 0
        let request = Task { await RecordLaunch.shared.start() }
        try? await Task.sleep(for: .milliseconds(50))
        RecordLaunch.shared.handler = { starts += 1; return true }
        let started = await request.value
        XCTAssertTrue(started)
        XCTAssertEqual(starts, 1)
    }

    // S2
    func testTheIntentRunTwiceKeepsOneRecording() async throws {
        let activity = NoActivity()
        let recorder = MeetingRecorder(queue: MeetingRecordingQueue(folder: FileManager.default.temporaryDirectory
            .appendingPathComponent("ironpet-intent-\(UUID().uuidString)")), makeSource: { IdleMic() }, activity: activity)
        defer { recorder.stop() }
        RecordLaunch.shared.handler = { await recorder.startAndWait() }
        let first = await RecordLaunch.shared.start()
        let second = await RecordLaunch.shared.start()
        XCTAssertTrue(first)
        XCTAssertTrue(second)
        XCTAssertEqual(recorder.state, .recording, "the second run must not stop the recording")
        XCTAssertEqual(activity.started.count, 1, "one recording, one Live Activity")
    }

    // S3
    @available(iOS 18.0, *)
    func testTheIntentFailsWithAPairingMessageWhenTheTabsNeverCome() async {
        RecordLaunch.timeout = .milliseconds(50)
        do {
            _ = try await StartRecordingIntent().perform()
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(error is RecordIntentError)
            XCTAssertTrue(String(localized: RecordIntentError.notReady.localizedStringResource).contains("pair"))
        }
    }

    // S1
    @available(iOS 18.0, *)
    func testTheIntentRecordsInTheBackgroundWithoutUnlocking() async throws {
        var starts = 0
        RecordLaunch.shared.handler = { starts += 1; return true }
        _ = try await StartRecordingIntent().perform()
        XCTAssertEqual(starts, 1)
        XCTAssertFalse(StartRecordingIntent.openAppWhenRun)
        XCTAssertTrue(StartRecordingIntent() is any AudioRecordingIntent)
    }

    // S4
    @available(iOS 18.0, *)
    func testRecordIsListedNextToVoiceMode() {
        XCTAssertEqual(IronPetShortcuts.appShortcuts.count, 2)
    }

    func testTheIntentMetadataHoldsRecordingAndNamesNoAppleProduct() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "extract", withExtension: "actionsdata", subdirectory: "Metadata.appintents"))
        let metadata = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(metadata.contains("Start recording"))
        for name in ["Mac", "iPhone", "iPad", "Siri", "Apple Watch"] {
            XCTAssertNil(metadata.range(of: "\\b\(name)\\b", options: [.regularExpression, .caseInsensitive]),
                         "the intent metadata names \(name), which App Store Connect rejects")
        }
    }
}

@MainActor private final class NoActivity: RecordingActivityControlling {
    private(set) var started: [Date] = []
    func start(startedAt: Date) { started.append(startedAt) }
    func end() {}
}

private final class IdleMic: MicSource {
    var onFailure: (@Sendable (String) -> Void)?
    var onInterrupted: (@Sendable (String) -> Void)?
    private var continuation: AsyncStream<Data>.Continuation?
    func start() async throws -> AsyncStream<Data> {
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        self.continuation = continuation
        return stream
    }
    func stop() { continuation?.finish() }
}
