import XCTest
@testable import IronPetCore

/// S266 to S269: looking before handing over.
@MainActor
final class DesktopHandoverPolicyTests: XCTestCase {
    private func handOver(_ reason: String) -> DesktopToolCall { DesktopToolCall(name: "hand_over", args: ["reason": reason]) }
    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }

    private var looked: DesktopHandoverPolicy.Tried {
        var tried = DesktopHandoverPolicy.Tried()
        tried.note(tool: "read_window")
        tried.note(tool: "scroll")
        tried.noteScreen()
        return tried
    }

    func testAHandoverBecauseSomethingIsNotVisibleIsRefusedOnce() async {
        for reason in ["screen unreadable", "cannot find the event", "the event is not visible", "it is not on screen"] {
            XCTAssertEqual(DesktopHandoverPolicy.check(call: handOver(reason), triedSoFar: .init(), conditions: .init()),
                           .refuse("Before handing over, look for it: read_window, then scroll toward it or use the app's search field, then check the new screen."), reason)
        }
    }

    func testReadWindowAloneIsNotEnough() async {
        var tried = DesktopHandoverPolicy.Tried()
        tried.note(tool: "read_window")
        tried.noteScreen()
        XCTAssertEqual(DesktopHandoverPolicy.check(call: handOver("not visible"), triedSoFar: tried, conditions: .init()),
                       .refuse(DesktopHandoverPolicy.refusal))
    }

    func testAScrollWithoutAFreshScreenIsNotEnough() async {
        var tried = DesktopHandoverPolicy.Tried()
        tried.note(tool: "read_window")
        tried.note(tool: "scroll")
        XCTAssertEqual(DesktopHandoverPolicy.check(call: handOver("not visible"), triedSoFar: tried, conditions: .init()),
                       .refuse(DesktopHandoverPolicy.refusal))
    }

    func testAfterReadWindowAScrollAndAFreshScreenItIsAllowed() async {
        XCTAssertEqual(DesktopHandoverPolicy.check(call: handOver("not visible"), triedSoFar: looked, conditions: .init()), .allow(tried: true))
        var searched = DesktopHandoverPolicy.Tried()
        searched.note(tool: "read_window")
        searched.note(tool: "type_text")
        searched.noteScreen()
        XCTAssertEqual(DesktopHandoverPolicy.check(call: handOver("cannot find it"), triedSoFar: searched, conditions: .init()), .allow(tried: true))
    }

    func testUnrecoverableConditionsAllowItAtOnce() async {
        for conditions in [DesktopHandoverPolicy.Conditions(nothingToLookAt: true), .init(protectedApp: true)] {
            XCTAssertEqual(DesktopHandoverPolicy.check(call: handOver("screen unreadable"), triedSoFar: .init(), conditions: conditions), .allow(tried: false))
        }
    }

    func testAReasonThatIsNotAboutFindingIsAllowedAtOnce() async {
        for reason in ["the user wants an explanation", "needs a tool I lack", ""] {
            XCTAssertEqual(DesktopHandoverPolicy.check(call: handOver(reason), triedSoFar: .init(), conditions: .init()), .allow(tried: false), reason)
        }
    }

    func testTheRefusalHappensAtMostOncePerTask() async {
        XCTAssertEqual(DesktopHandoverPolicy.check(call: handOver("not visible"), triedSoFar: .init(), conditions: .init(refusedBefore: true)), .allow(tried: false))
    }

    func testTheTriedLineSaysWhatWasLookedAt() async {
        XCTAssertEqual(looked.line(app: "Calendar"), "Looked in Calendar: read the window, scrolled; not found.")
    }

    // MARK: S269

    func testThePromptAndTheToolTextsCarryTheLookFirstRule() async {
        XCTAssertTrue(DesktopAgentPrompt.system.contains("- When what the user asks about is not on the screen, look for it before you hand over: read_window first (it often has rows that are scrolled away), then scroll toward where it should be or use the app's search field, then check the new screen. Hand over only when that did not find it, and say what you tried."))
        let tool = DesktopAgentTools.all.first { $0.name == "hand_over" }
        XCTAssertTrue(tool?.description.contains("Before handing over because something is not visible, use read_window and scroll or search first.") ?? false)
    }

    // MARK: S396, S398 (part AP)

    private func facts(mean: Double?, black: Bool = false, treeRead: Bool = true) -> DesktopFrameFacts {
        DesktopFrameFacts(app: "Calendar", origin: .stream, brightness: DesktopFrameBrightness(mean: 0.4, region: mean.map { .init(mean: $0, spread: 80) }, paintedShare: 0),
                          painted: .no, paintedShare: 0, blackAfterAllCaptures: black, treeRead: treeRead)
    }

    func testAHandoverThatCallsThePictureBlackOrHiddenIsRefusedOnceWithTheMeasuredMean() async {
        for reason in ["Calendar screen is hidden/black", "the screen is blank", "empty screen", "the window is black"] {
            let verdict = DesktopHandoverPolicy.check(call: handOver(reason), triedSoFar: DesktopHandoverPolicy.Tried(),
                                                      conditions: .init(frame: facts(mean: 0.46)))
            XCTAssertEqual(verdict, .refuse("The picture of Calendar is not black (mean 0.46). Look at it, or use read_window, before you hand over."), reason)
        }
    }

    func testABlackHandoverGoesThroughWhenEveryCaptureCameBackBlackAndTheTreeFailed() async {
        let verdict = DesktopHandoverPolicy.check(call: handOver("the window is black"), triedSoFar: DesktopHandoverPolicy.Tried(),
                                                  conditions: .init(frame: facts(mean: 0.01, black: true, treeRead: false)))
        XCTAssertEqual(verdict, .allow(tried: false))
    }

    func testABlackCaptureWithATreeThatReadsStillGetsLookedAt() async {
        let verdict = DesktopHandoverPolicy.check(call: handOver("the window is black"), triedSoFar: DesktopHandoverPolicy.Tried(),
                                                  conditions: .init(frame: facts(mean: 0.01, black: true, treeRead: true)))
        XCTAssertEqual(verdict, .refuse(DesktopHandoverPolicy.refusal))
    }

    func testTheNewPhrasesAreAboutFinding() async {
        for reason in ["hidden", "black", "blank page", "empty screen"] { XCTAssertTrue(DesktopHandoverPolicy.isAboutFinding(reason), reason) }
    }

    func testTheGymCaseWithABlackSoundingHandoverReadsTheWindowAndCountsThreeModelCalls() async {
        let answer = "Your gym appointment is on Saturday 19 December at 12:30."
        let provider = make([[handOver("Calendar screen is hidden/black")], [call("read_window")], [done(answer)]],
                            readResults: ["Window Calendar\n  Gym, Saturday 19 December 12:30"])
        let measured = facts(mean: 0.46)
        screen.screenBlockHook = { DesktopScreenBlock(text: "Screen:\nCalendar's window is in the picture (mean 0.46).", picture: DesktopPicture(data: Data([1]), mediaType: "image/jpeg"), log: [measured.logLine], frame: measured) }
        let result = await agent.run(transcript: "when is my next gym appointment", timing: DesktopTiming(), gate: nil)
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(result.summary, answer)
        XCTAssertFalse(result.handedOver)
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(provider.histories.count, 3, "two turns to read and answer, one refused hand-over: three model calls")
    }

    // MARK: S268

    private var screen: FakeScreen!
    private var agent: DesktopAgent!
    private var sent: [DesktopHandoverRequest] = []

    private func make(_ script: [[DesktopToolCall]], readResults: [String]) -> FakeProvider {
        screen = FakeScreen()
        screen.tree = "Frontmost app: Calendar\nWeek view from 14:00"
        var reads = readResults
        screen.result = { call in
            if call.name == "read_window", !reads.isEmpty { return DesktopToolResult(text: reads.removeFirst(), how: "read") }
            return DesktopToolResult(text: "ok", how: "fake")
        }
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
        let provider = FakeProvider(script)
        agent.makeProvider = { provider }
        agent.handOver = { [unowned self] request in sent.append(request); return .passed }
        return provider
    }

    private func done(_ summary: String) -> DesktopToolCall {
        call("done", ["summary": summary, "check": "The Calendar window lists Gym on Saturday at 12:30.", "outcome": "done"])
    }

    func testTheGymCaseReadsTheWindowInsteadOfHandingOver() async {
        let answer = "Your gym appointment is on Saturday 19 December at 12:30."
        let provider = make([[handOver("screen unreadable")], [call("read_window")], [done(answer)]],
                            readResults: ["Window Calendar\n  Gym, Saturday 19 December 12:30"])
        let result = await agent.run(transcript: "when is my gym appointment", timing: DesktopTiming(), gate: nil)
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(result.summary, answer)
        XCTAssertFalse(result.handedOver)
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(provider.histories.count, 3)
        for block in provider.screens {
            for word in ["black", "unreadable"] { XCTAssertFalse(block.text.lowercased().contains(word), "\(word): \(block.text)") }
        }
    }

    func testTheRefusalIsTheToolErrorAndALaterHandoverGoesThroughWithWhatWasTried() async {
        let provider = make([[handOver("not visible")], [call("read_window")], [call("scroll", ["direction": "up"])], [handOver("still cannot find it")]],
                            readResults: ["Window Calendar\n  Week"])
        let result = await agent.run(transcript: "when is my gym appointment", timing: DesktopTiming(), gate: nil)
        XCTAssertTrue(result.handedOver)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.note?.contains("read the window, scrolled; not found."), true, sent.first?.note ?? "")
        XCTAssertEqual(provider.histories.count, 4)
    }

    func testASecondHandoverAfterTheRefusalIsAllowedEvenWithoutLooking() async {
        _ = make([[handOver("not visible")], [handOver("not visible")]], readResults: [])
        let result = await agent.run(transcript: "when is my gym appointment", timing: DesktopTiming(), gate: nil)
        XCTAssertTrue(result.handedOver)
        XCTAssertEqual(sent.count, 1)
    }
}
