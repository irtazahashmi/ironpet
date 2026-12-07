import XCTest
@testable import IronPetCore

/// The reply hotkey runs kept in the capture database: what is stored and redacted, the cap of 50, and the privacy gate.
final class ReplyRunTests: XCTestCase {
    private var capture: CaptureStore!
    private let slack = CaptureApp(bundleId: "com.tinyspeck.slackmacgap", name: "Slack")
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        super.setUp()
        capture = CaptureFixtures.store()
    }

    private func run(_ n: Int = 0, outcome: ReplyRunOutcome = .written) -> ReplyRun {
        ReplyRun(app: slack, title: "Ana (DM)", prompt: "prompt \(n)", answer: "answer \(n)", draft: outcome == .written ? "draft \(n)" : nil, outcome: outcome)
    }

    func testARunKeepsPromptAnswerOutcomeAppAndTime() {
        capture.recordReplyRun(run(1), now: t0)
        let kept = capture.replyRuns()
        XCTAssertEqual(kept.count, 1, "S1")
        XCTAssertEqual(kept.first?.prompt, "prompt 1", "S1")
        XCTAssertEqual(kept.first?.answer, "answer 1", "S1")
        XCTAssertEqual(kept.first?.draft, "draft 1", "S1")
        XCTAssertEqual(kept.first?.outcome, .written, "S1")
        XCTAssertEqual(kept.first?.appName, "Slack", "S1")
        XCTAssertEqual(kept.first?.at, t0, "S1")
    }

    func testRunsAreRedactedAsCaptureRedacts() {
        let secret = "mail me at ana.private@example.com"
        capture.recordReplyRun(ReplyRun(app: slack, title: "t", prompt: secret, answer: secret, draft: secret, outcome: .written), now: t0)
        let kept = capture.replyRuns().first
        XCTAssertEqual(kept?.prompt, CaptureRedactor.redact(secret).text, "S1")
        XCTAssertEqual(kept?.answer, CaptureRedactor.redact(secret).text, "S1")
        XCTAssertEqual(kept?.draft, CaptureRedactor.redact(secret).text, "S1")
    }

    func testNothingIsKeptWithScreenCaptureOff() {
        XCTAssertFalse(capture.keepReplyRun(run(), captureEnabled: false, privacy: CapturePrivacy(), now: t0), "S2")
        XCTAssertTrue(capture.replyRuns().isEmpty, "S2")
        XCTAssertTrue(capture.keepReplyRun(run(), captureEnabled: true, privacy: CapturePrivacy(), now: t0))
        XCTAssertEqual(capture.replyRuns().count, 1)
    }

    func testAnExcludedAppIsNotKept() {
        var privacy = CapturePrivacy()
        privacy.setExcluded([slack.bundleId])
        XCTAssertFalse(capture.keepReplyRun(run(), captureEnabled: true, privacy: privacy, now: t0))
        XCTAssertTrue(capture.replyRuns().isEmpty)
    }

    func testADeniedAddressIsNotKept() {
        let chrome = CaptureApp(bundleId: "com.google.Chrome", name: "Chrome")
        var denied = run(0)
        denied.app = chrome
        denied.url = "https://vault.bitwarden.com/vault"
        XCTAssertFalse(capture.keepReplyRun(denied, captureEnabled: true, privacy: CapturePrivacy(), now: t0))
        var noAddress = run(0)
        noAddress.app = chrome
        XCTAssertFalse(capture.keepReplyRun(noAddress, captureEnabled: true, privacy: CapturePrivacy(), now: t0), "a browser run with no address fails closed")
        var fine = run(0)
        fine.app = chrome
        fine.url = "https://example.com/chat"
        XCTAssertTrue(capture.keepReplyRun(fine, captureEnabled: true, privacy: CapturePrivacy(), now: t0))
    }

    func testOnlyTheLatest50RunsRemain() {
        for n in 1...51 { capture.recordReplyRun(run(n), now: t0.addingTimeInterval(Double(n))) }
        let kept = capture.replyRuns()
        XCTAssertEqual(kept.count, 50, "S3")
        XCTAssertEqual(kept.first?.prompt, "prompt 51", "S3: newest first")
        XCTAssertEqual(kept.last?.prompt, "prompt 2", "S3: the oldest run went")
    }

    func testRetentionDeletesOldRunsAndKeepsNewOnes() {
        capture.recordReplyRun(run(1), now: t0)
        capture.recordReplyRun(run(2), now: t0.addingTimeInterval(40 * 86_400))
        capture.prune(olderThanDays: 30, now: t0.addingTimeInterval(41 * 86_400))
        XCTAssertEqual(capture.replyRuns().map(\.prompt), ["prompt 2"], "S4")
    }

    func testDeleteAllRemovesEveryRun() {
        capture.recordReplyRun(run(1), now: t0)
        capture.recordReplyRun(run(2, outcome: .noReply), now: t0)
        capture.clear()
        XCTAssertTrue(capture.replyRuns().isEmpty, "S4")
    }

    func testARunDoesNotDisturbTheDraftPairing() {
        capture.recordReplyDraft(WrittenReplyDraft(app: slack, title: "Ana (DM)", url: nil, text: "Sounds good, see you at ten."), now: t0)
        capture.recordReplyRun(run(1), now: t0)
        XCTAssertEqual(capture.replyRuns().count, 1)
        capture.prune(olderThanDays: 30, now: t0)
        XCTAssertEqual(capture.replyRuns().count, 1, "the pairing table and the run table are separate")
    }
}
