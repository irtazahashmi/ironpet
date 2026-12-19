import XCTest
@testable import IronPetCore

@MainActor
final class DesktopActivityTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 10_000)

    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }

    private func api(enabled: Bool = true, activity: DesktopActivity, now: Date) -> DesktopAPI {
        var deps = DesktopService.Dependencies(privacy: CapturePrivacy())
        deps.enabled = { enabled }
        var config = Config()
        config.desktopControl.enabled = enabled
        let api = DesktopAPI(service: DesktopService(deps), settings: SettingsAPI(store: ConfigStore(memory: config)))
        api.activity = activity
        api.now = { now }
        return api
    }

    private func text(_ result: Result<DesktopOutput, DesktopService.Failure>) -> String {
        switch result {
        case .success(.value(let value)): return String(describing: value)
        case .success: XCTFail("not text"); return ""
        case .failure(let error): XCTFail(error.message); return ""
        }
    }

    // S1
    func testBothRequestsComeBackNewestFirstWithSourceActionsOutcomeAndAnswer() async throws {
        let activity = DesktopActivity()
        activity.start(request: "open Calendar", source: .voice, at: start)
        activity.action("open_app \"Calendar\"")
        activity.finish(kind: .done, summary: "Opened.", at: start)
        activity.start(request: "click Merge in the open PR", source: .chat, at: start.addingTimeInterval(60))
        activity.action("press \"Merge\"")
        activity.finish(kind: .failed, summary: "No Merge button.", at: start.addingTimeInterval(65))
        let entries = activity.entries(at: start.addingTimeInterval(120))
        XCTAssertEqual(entries.map(\.request), ["click Merge in the open PR", "open Calendar"])
        XCTAssertEqual(entries.map(\.source), [.chat, .voice])
        XCTAssertEqual(entries.map(\.outcome), [.failed, .done])
        XCTAssertEqual(entries[0].actions, ["press \"Merge\""])
        XCTAssertEqual(entries[0].summary, "No Merge button.")

        let result = await api(activity: activity, now: start.addingTimeInterval(120)).callTool("desktop_activity", [:])
        let output = text(result)
        XCTAssertTrue(output.contains("chat, failed\nrequest: click Merge in the open PR\nactions: press \"Merge\"\nanswer: No Merge button."), output)
        XCTAssertTrue(output.contains("voice, done\nrequest: open Calendar"), output)
        XCTAssertLessThan(try XCTUnwrap(output.range(of: "Merge in")).lowerBound, try XCTUnwrap(output.range(of: "open Calendar")).lowerBound)
    }

    // S45
    func testAHandedOverRequestRemembersTheName() async {
        let activity = DesktopActivity()
        activity.handedOver(to: "Bunny")
        XCTAssertTrue(activity.entries(at: start).isEmpty, "nothing runs, so nothing changes")
        activity.start(request: "why did the build fail", source: .voice, at: start)
        activity.handedOver(to: "Bunny")
        activity.finish(kind: .done, summary: "Passed to Bunny", at: start)
        activity.start(request: "open Calendar", source: .voice, at: start.addingTimeInterval(10))
        activity.finish(kind: .done, summary: "Opened.", at: start.addingTimeInterval(10))
        XCTAssertEqual(activity.entries(at: start.addingTimeInterval(20)).map(\.handedTo), [nil, "Bunny"])
    }

    // S47
    func testTheActivityTextSaysHandedOverInPlaceOfDone() async {
        let activity = DesktopActivity()
        activity.start(request: "open Calendar", source: .voice, at: start)
        activity.finish(kind: .done, summary: "Opened.", at: start)
        activity.start(request: "why did the build fail", source: .voice, at: start.addingTimeInterval(30))
        activity.handedOver(to: "Bunny")
        activity.finish(kind: .done, summary: "Passed to Bunny", at: start.addingTimeInterval(30))
        let output = text(await api(activity: activity, now: start.addingTimeInterval(60)).callTool("desktop_activity", [:]))
        XCTAssertTrue(output.contains("voice, handed over to Bunny\nrequest: why did the build fail"), output)
        XCTAssertTrue(output.contains("voice, done\nrequest: open Calendar"), output)
        XCTAssertFalse(output.contains("voice, done\nrequest: why"), output)
    }

    // S48
    // S70
    func testTheHelperLogAddsTheGateLogsDroppedSentences() async {
        let activity = DesktopActivity()
        activity.start(request: "open Calendar", source: .voice, at: start)
        activity.finish(kind: .done, summary: "Opened.", at: start)
        let log = VoiceGateLog()
        log.record(VoiceGateDecision(at: start.addingTimeInterval(30), source: .helper, text: "Mm-hmm.",
                                     verdict: VoiceGateVerdict(basis: .model, label: .noise, confidence: 0.97), outcome: .dropped))
        let withLog = api(activity: activity, now: start.addingTimeInterval(120))
        XCTAssertEqual(withLog.helperLog().map(\.words), ["open Calendar"], "without a gate log there are no dropped rows")
        withLog.gateLog = log
        XCTAssertEqual(withLog.helperLog().map(\.words), ["Mm-hmm.", "open Calendar"])
        XCTAssertEqual(withLog.helperLog().first?.ending, "Dropped by the voice gate (noise 0.97)")
    }

    func testTheHelperLogReadsTheSameActivityAlsoWhenDesktopControlIsOff() async {
        let activity = DesktopActivity()
        activity.start(request: "open Calendar", source: .voice, at: start)
        activity.finish(kind: .done, summary: "Opened.", at: start)
        let off = api(enabled: false, activity: activity, now: start.addingTimeInterval(120))
        XCTAssertEqual(off.helperLog().map(\.words), ["open Calendar"])
        XCTAssertEqual(off.helperLog().first?.ago, "2 min ago")
        let none = api(activity: activity, now: start)
        none.activity = nil
        XCTAssertEqual(none.helperLog(), [])
    }

    func testStoppedDeclinedAndIgnored() async {
        let activity = DesktopActivity()
        for (kind, name) in [(DesktopAgentResult.Kind.stopped, "a"), (.declined, "b"), (.ignored, "c")] {
            activity.start(request: name, source: .voice, at: start)
            activity.finish(kind: kind, summary: "s", at: start)
        }
        XCTAssertEqual(activity.entries(at: start).map(\.outcome), [.declined, .stopped])
    }

    // S2
    func testARunningRequestIsFirstWithItsActionsSoFar() async {
        let activity = DesktopActivity()
        activity.start(request: "old", source: .voice, at: start)
        activity.finish(kind: .done, summary: "ok", at: start)
        activity.start(request: "now", source: .chat, at: start.addingTimeInterval(5))
        activity.action("press \"A\"")
        activity.action("press \"B\"")
        let first = activity.entries(at: start.addingTimeInterval(6))[0]
        XCTAssertEqual(first.outcome, .running)
        XCTAssertEqual(first.actions, ["press \"A\"", "press \"B\""])
    }

    // S3
    func testTypedTextQueriesAndPasswordFieldNamesAreAbsent() async throws {
        let activity = DesktopActivity()
        activity.start(request: "sign in", source: .voice, at: start)
        activity.action(DesktopConversation.describe(call("type_text", ["text": "hunter2"]), label: "Search"))
        activity.action(DesktopConversation.describe(call("open_url", ["url": "https://example.com/a?q=secret"])))
        activity.action(DesktopConversation.describe(call("set_value", ["text": "hunter2"]), label: "Bank password", secure: true))
        activity.finish(kind: .done, summary: "Done.", at: start)
        let result = await api(activity: activity, now: start).callTool("desktop_activity", [:])
        let output = text(result)
        XCTAssertFalse(output.contains("hunter2"), output)
        XCTAssertFalse(output.contains("secret"), output)
        XCTAssertFalse(output.contains("Bank password"), output)
        XCTAssertTrue(output.contains("open_url \"https://example.com/a\""), output)
        XCTAssertTrue(output.contains("set_value"), output)
    }

    // S4
    func testOffReturnsTheSameErrorAsDesktopDo() async {
        let off = api(enabled: false, activity: DesktopActivity(), now: start)
        let activityResult = await off.callTool("desktop_activity", [:])
        let doResult = await off.callTool("desktop_do", ["task": "x"])
        guard case .failure(let a) = activityResult, case .failure(let d) = doResult else { return XCTFail("expected errors") }
        XCTAssertEqual(a.message, d.message)
        XCTAssertTrue(a.message.hasPrefix("Desktop control is off"))
    }

    // S5
    func testTheLimitTheCountAndTheHour() async {
        let activity = DesktopActivity()
        for n in 0..<25 {
            activity.start(request: "r\(n)", source: .voice, at: start.addingTimeInterval(Double(n)))
            activity.finish(kind: .done, summary: "ok", at: start.addingTimeInterval(Double(n)))
        }
        let now = start.addingTimeInterval(100)
        XCTAssertEqual(activity.entries(at: now).count, 10, "default 10")
        XCTAssertEqual(activity.entries(limit: 50, at: now).count, 20, "at most 20")
        XCTAssertEqual(activity.entries(limit: 0, at: now).count, 1, "at least 1")
        XCTAssertEqual(activity.entries(limit: 3, at: now).map(\.request), ["r24", "r23", "r22"])
        // Entries r0 to r4 fell out of the 20 kept. At 3600 s after r10, r0 to r10 are gone by age.
        let later = start.addingTimeInterval(3600 + 10.5)
        XCTAssertEqual(activity.entries(limit: 20, at: later).map(\.request).first, "r24")
        XCTAssertEqual(activity.entries(limit: 20, at: later).count, 14)
        XCTAssertTrue(activity.entries(at: start.addingTimeInterval(7200)).isEmpty)
    }

    func testStartingANewConversationDoesNotClearIt() async {
        let agent = DesktopAgent(screen: FakeScreen())
        agent.activity.start(request: "x", source: .voice, at: start)
        agent.activity.finish(kind: .done, summary: "ok", at: start)
        agent.newConversation()
        XCTAssertEqual(agent.activity.entries(at: start).count, 1)
    }

    // S6
    func testTheToolIsListedAsReadOnlyWithWhenToUseIt() async {
        // Not `throws`: a throwing MainActor test cannot be discovered by XCTest on Linux.
        guard let tool = DesktopMCP.tools.first(where: { $0["name"] as? String == "desktop_activity" }),
              let description = tool["description"] as? String else { return XCTFail("desktop_activity is not listed") }
        XCTAssertTrue(description.hasPrefix("Read-only."))
        XCTAssertTrue(description.contains("before you give the helper a step, or when the user asks what it did"))
        XCTAssertTrue(DesktopMCP.names.contains("desktop_activity"))
        XCTAssertTrue(ApprovalRules.isOwnTaskTool(server: "ironpet", tool: "desktop_activity"))
        XCTAssertTrue(ApprovalRules.isOwnTaskTool(server: "ironpet", tool: "desktop_helper_stop"))
    }
}
