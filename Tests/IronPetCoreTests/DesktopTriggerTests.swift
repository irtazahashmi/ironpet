import XCTest
@testable import IronPetCore

/// A desktop with one control, that records what a rule did to it.
@MainActor
final class TriggerScreen: DesktopScreen {
    var unavailable: String?
    var probe: DesktopFrontProbe? = DesktopFrontProbe(app: "com.apple.mail", frame: nil, name: "Mail")
    /// What the window holds. Nil finds one button with the name that was asked for.
    var found: DesktopFoundControl?
    var performed: [DesktopToolCall] = []
    /// An approval the screen's own rules raise while it performs a call, and what the rule's consent said to it.
    var raise: DesktopApproval?
    var consentAnswers: [Bool] = []
    var during: (() -> Void)?

    func appExists(_ name: String) -> Bool { false }
    func reset() {}
    func readTree() async -> DesktopTree { DesktopTree(text: "Mail\n[4] button \"Send\"", count: 1) }
    func readLines(app: String?) async -> DesktopLines? { nil }
    func target(of call: DesktopToolCall) async -> DesktopTarget { DesktopTarget() }
    func perform(_ call: DesktopToolCall, approved: Bool, ask: @escaping (String) async -> Bool) async -> DesktopToolResult {
        during?()
        return DesktopToolResult(text: "ok", how: "fake")
    }
    func frontWindowProbe() async -> DesktopFrontProbe? { probe }
    func findControl(named: String) async -> DesktopFoundControl { found ?? .one(id: 4, label: named, role: "Button", secure: false) }
    func performForRule(_ call: DesktopToolCall, consent: @escaping @Sendable (DesktopApproval) -> Bool) async -> DesktopToolResult {
        performed.append(call)
        during?()
        if let raise {
            let yes = consent(raise)
            consentAnswers.append(yes)
            if !yes { return DesktopToolResult(text: "error: the user declined", isError: true, declined: true) }
        }
        return DesktopToolResult(text: "pressed", how: "fake")
    }
}

@MainActor
final class DesktopTriggerTests: XCTestCase {
    var screen: TriggerScreen!
    var agent: DesktopAgent!
    var store: DesktopTriggerRules!
    var clock = Date(timeIntervalSince1970: 1_000_000)
    var statuses: [String] = []
    var countdowns: [Double?] = []
    var questions: [String] = []
    var answers: [Bool] = []
    var modelCalls = 0
    var provider: FakeProvider?

    override func setUp() async throws {
        try await super.setUp()
        screen = TriggerScreen()
        agent = DesktopAgent(screen: screen)
        store = DesktopTriggerRules(file: nil)
        agent.triggers = store
        agent.modeOn = { true }
        agent.requestFromUser = true
        agent.now = { [unowned self] in clock }
        agent.sleeper = { [unowned self] seconds in clock = clock.addingTimeInterval(seconds) }
        agent.onStatus = { [unowned self] in statuses.append($0) }
        agent.onCountdown = { [unowned self] in countdowns.append($0) }
        agent.makeProvider = { [unowned self] in modelCalls += 1; return provider }
        agent.confirm = { [unowned self] question in
            questions.append(question)
            return answers.isEmpty ? false : answers.removeFirst()
        }
    }

    // MARK: Helpers

    /// A rule that sends presses Send. One that does not presses Next, since a control that says send always sends.
    private func rule(_ phrase: String = "ship it", press: String? = nil, app: String? = "com.apple.mail", name: String = "Mail",
                      sends: Bool = true, lasts: DesktopTriggerRule.Lasts = .session) -> DesktopTriggerRule {
        DesktopTriggerRule(trigger: .phrase(phrase), action: .press(press ?? (sends ? "Send" : "Next")), app: app, appName: name, lasts: lasts, sends: sends)
    }

    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }

    private func save(_ phrase: String, action: [String: Any] = ["press": "Send"], extra: [String: Any] = [:]) -> DesktopToolCall {
        var args: [String: Any] = ["op": "save", "trigger": ["kind": "phrase", "phrase": phrase], "action": action]
        for (key, value) in extra { args[key] = value }
        return call("trigger_rule", args)
    }

    private func forget(_ phrase: String) -> DesktopToolCall { call("trigger_rule", ["op": "forget", "trigger": ["phrase": phrase]]) }

    private func run(_ text: String) async -> DesktopAgentResult { await agent.run(transcript: text, timing: DesktopTiming()) }

    /// A request in which the model calls the tool and then finishes with whatever it likes.
    private func ask(_ text: String, _ toolCall: DesktopToolCall) async -> DesktopAgentResult {
        provider = FakeProvider([[toolCall], [call("done", ["summary": "the model's own words"])]])
        return await run(text)
    }

    private func pressed(_ id: Int = 4) -> DesktopToolCall { call("press", ["id": id]) }

    // MARK: S1 to S3

    func testS1ARuleMadeByVoiceAsksOnceAndSavesASessionRule() async {
        answers = [true]
        let result = await ask("from now on, when I say ship it, press Send", save("ship it"))
        XCTAssertEqual(questions, ["When you say \"ship it\" in Mail, press Send? You can cancel for 2 seconds."])
        XCTAssertEqual(store.rules.count, 1)
        let saved = store.rules[0]
        XCTAssertEqual(saved.trigger, .phrase("ship it"))
        XCTAssertEqual(saved.action, .press("Send"))
        XCTAssertEqual(saved.app, "com.apple.mail")
        XCTAssertEqual(saved.lasts, .session)
        XCTAssertTrue(saved.sends)
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(result.summary, DesktopTriggerText.said(saved, replaced: false), "the sentence is the code's, not the model's")
        XCTAssertTrue(result.summary.contains("Mail"))
    }

    func testS1ANoSavesNothing() async {
        answers = [false]
        _ = await ask("from now on, when I say ship it, press Send", save("ship it"))
        XCTAssertTrue(store.rules.isEmpty)
    }

    func testS2APhraseRunsWithNoModelCallAndPressesAfterTwoSeconds() async {
        store.save(rule())
        screen.raise = DesktopApproval(title: "Send \"Hi\" to Dana?", detail: "", sendsMessage: true)
        let start = clock
        let result = await run("Ship it.")
        XCTAssertEqual(modelCalls, 0)
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(result.path, "trigger, no model call")
        XCTAssertTrue(statuses.contains("Sending\u{2026}"), "\(statuses)")
        XCTAssertEqual(countdowns.compactMap { $0 }.first, 0)
        XCTAssertEqual(countdowns.last.map { $0 == nil }, true, "the bar is cleared at the end")
        XCTAssertGreaterThanOrEqual(clock.timeIntervalSince(start), 2.0)
        XCTAssertEqual(screen.performed.map(\.name), ["press"])
        XCTAssertEqual(screen.performed.first?.elementID, 4)
        XCTAssertEqual(screen.consentAnswers, [true], "the rule answers the question about the message")
    }

    func testS2ARuleThatDoesNotSendRunsAtOnce() async {
        store.save(rule(sends: false))
        let start = clock
        let result = await run("ship it")
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(clock, start, "no wait")
        XCTAssertEqual(screen.performed.count, 1)
        XCTAssertFalse(statuses.contains("Sending\u{2026}"))
    }

    private func cancelDuringCountdown(_ cancel: @escaping @MainActor () -> Void) async -> DesktopAgentResult {
        store.save(rule())
        store.save(DesktopTriggerRule(trigger: .clap, action: .press("Send"), app: nil, appName: "any app", lasts: .session, sends: true))
        var fired = false
        agent.sleeper = { [unowned self] seconds in
            clock = clock.addingTimeInterval(seconds)
            if !fired { fired = true; cancel() }
        }
        let result = await run("ship it")
        XCTAssertTrue(screen.performed.isEmpty, "nothing is pressed after a cancel")
        XCTAssertEqual(result.summary, "Cancelled, nothing was sent.")
        XCTAssertEqual(result.kind, .stopped)
        return result
    }

    func testS3CancelThroughStopCoversEscAndThePillButton() async {
        _ = await cancelDuringCountdown { [unowned self] in agent.stop(reason: "Esc") }
    }

    func testS3ASpokenStopCancels() async { _ = await cancelDuringCountdown { [unowned self] in _ = agent.hear("stop") } }
    func testS3ASpokenCancelCancels() async { _ = await cancelDuringCountdown { [unowned self] in _ = agent.hear("cancel") } }
    func testS3ASpokenNoCancels() async { _ = await cancelDuringCountdown { [unowned self] in _ = agent.hear("no") } }
    func testS3TheSamePhraseAgainCancels() async { _ = await cancelDuringCountdown { [unowned self] in _ = agent.hear("ship it") } }

    func testS3AnotherTriggerEventCancels() async {
        _ = await cancelDuringCountdown { [unowned self] in
            XCTAssertNil(agent.startTrigger(DesktopTriggerEvent(.clap, at: clock)))
        }
    }

    func testS3OtherTalkDuringTheCountdownDoesNotCancel() async {
        store.save(rule())
        var fired = false
        agent.sleeper = { [unowned self] seconds in
            clock = clock.addingTimeInterval(seconds)
            if !fired { fired = true; _ = agent.hear("what time is it") }
        }
        let result = await run("ship it")
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(screen.performed.count, 1)
    }

    // MARK: S4, S5

    func testS4TheRuleDoesNotFireInAnotherApp() async {
        store.save(rule())
        screen.probe = DesktopFrontProbe(app: "com.apple.Safari", frame: nil, name: "Safari")
        provider = FakeProvider([[call("done", ["summary": "Handled."])]])
        let result = await run("ship it")
        XCTAssertEqual(modelCalls, 1, "the words went on as a normal request")
        XCTAssertEqual(result.summary, "Handled.")
        XCTAssertTrue(screen.performed.isEmpty)
    }

    func testS4NoRuleFiresWhenDesktopModeIsOff() async {
        store.save(rule(sends: false))
        agent.modeOn = { false }
        provider = FakeProvider([[call("done", ["summary": "Handled."])]])
        _ = await run("ship it")
        XCTAssertEqual(modelCalls, 1)
        XCTAssertTrue(screen.performed.isEmpty)
    }

    func testS5NoMatchingControl() async {
        store.save(rule())
        screen.found = .some(.none)
        let result = await run("ship it")
        XCTAssertEqual(result.summary, "Found no Send button in Mail.")
        XCTAssertEqual(result.kind, .failed)
        XCTAssertTrue(screen.performed.isEmpty)
    }

    func testS5TwoMatchingControls() async {
        store.save(rule())
        screen.found = .several(2)
        let result = await run("ship it")
        XCTAssertEqual(result.summary, "Found 2 Send buttons, so I did nothing.")
        XCTAssertTrue(screen.performed.isEmpty)
    }

    // MARK: S6

    func testS6SessionRulesGoWhenTheModeTurnsOffAndAlwaysRulesStay() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("triggers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("desktop-triggers.json")
        let first = DesktopTriggerRules(file: file)
        first.save(rule("ship it", lasts: .session))
        first.save(rule("save it", press: "Save", sends: false, lasts: .always))
        XCTAssertEqual(first.rules.count, 2)
        first.clearSession()
        XCTAssertEqual(first.rules.map(\.trigger), [.phrase("save it")])
        let again = DesktopTriggerRules(file: file)
        XCTAssertEqual(again.rules.count, 1, "a restart reads the file")
        XCTAssertEqual(again.rules[0].trigger, .phrase("save it"))
        XCTAssertTrue(again.rules[0].enabled)
        let mode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int)
        XCTAssertEqual(mode, 0o600)
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(text.contains("ship it"), "a session rule is never written")
    }

    func testS6ASwitchedOffAlwaysRuleStaysOffAfterARestart() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("triggers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("desktop-triggers.json")
        let first = DesktopTriggerRules(file: file)
        first.save(rule(lasts: .always))
        first.setEnabled(id: first.rules[0].id, false)
        let again = DesktopTriggerRules(file: file)
        XCTAssertEqual(again.rules.count, 1)
        XCTAssertEqual(again.rules.first?.enabled, false)
    }

    func testS6ADamagedFileLoadsAsNoRulesAndIsKeptAside() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("triggers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("desktop-triggers.json")
        try "not json".write(to: file, atomically: true, encoding: .utf8)
        let loaded = DesktopTriggerRules(file: file)
        XCTAssertTrue(loaded.rules.isEmpty)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "not json", "left in place")
        loaded.save(rule(lasts: .always))
        XCTAssertEqual(try String(contentsOf: file.appendingPathExtension("broken"), encoding: .utf8), "not json")
    }

    // MARK: S7, S8

    func testS7NoDeleteOrPaymentOrPasswordRule() async {
        let cases: [(String, String, [String: Any], [String: Any])] = [
            ("when I say ship it, delete this", "ship it", ["press": "Delete"], [:]),
            ("when I say ship it, press Pay", "ship it", ["press": "Pay"], [:]),
            ("when I say ship it, press Buy now", "ship it", ["press": "Buy now"], [:]),
            ("when I say ship it, type my password", "ship it", ["type": "my password"], [:]),
            ("when I say ship it, press Password", "ship it", ["press": "Password"], [:]),
            ("when I say ship it, press command delete", "ship it", ["key": "cmd+delete"], [:]),
            ("when I say ship it, press Send and Delete", "ship it", ["press": "Send and Delete"], [:]),
        ]
        for (said, phrase, action, _) in cases {
            let result = await ask(said, save(phrase, action: action))
            XCTAssertEqual(result.summary, "I won't run delete, payment or password actions from a trigger.", said)
            XCTAssertTrue(store.rules.isEmpty, said)
        }
        XCTAssertTrue(questions.isEmpty)
    }

    func testS7SendingKeysAreAllowedAsSendingRules() async {
        answers = [true]
        _ = await ask("when I say ship it, press command return", save("ship it", action: ["key": "cmd+return"]))
        XCTAssertEqual(store.rules.first?.sends, true)
    }

    func testS8ATargetThatBecameADeleteControlIsNotPressed() async {
        store.save(rule(sends: false))
        screen.found = .one(id: 4, label: "Delete", role: "Button", secure: false)
        let result = await run("ship it")
        XCTAssertTrue(result.summary.hasPrefix("Nothing was pressed."), result.summary)
        XCTAssertTrue(screen.performed.isEmpty)
    }

    func testS8APasswordFieldAndAPayButtonAreNotPressed() async {
        store.save(rule(sends: false))
        screen.found = .one(id: 4, label: "Send", role: "Button", secure: true)
        _ = await run("ship it")
        screen.found = .one(id: 4, label: "Pay now", role: "Button", secure: false)
        clock = clock.addingTimeInterval(5)
        _ = await run("ship it")
        XCTAssertTrue(screen.performed.isEmpty)
    }

    func testS8APressThatRaisesAPaymentOrDeleteApprovalIsRefused() async {
        store.save(rule(sends: true))
        screen.raise = DesktopApproval(title: "Pay 42 EUR at shop.example?", detail: "", sendsMessage: true, paysMoney: true)
        var result = await run("ship it")
        XCTAssertEqual(screen.consentAnswers, [false])
        XCTAssertEqual(result.kind, .failed)
        XCTAssertTrue(result.summary.hasPrefix("I did nothing"), result.summary)
        store.remove(id: store.rules[0].id)
        store.save(rule(sends: false))
        screen.raise = DesktopApproval(title: "Delete this?", detail: "")
        clock = clock.addingTimeInterval(5)
        result = await run("ship it")
        XCTAssertEqual(screen.consentAnswers, [false, false])
        XCTAssertEqual(result.kind, .failed)
    }

    func testS8ARuleThatDoesNotSendNeverAnswersAMessageQuestion() async {
        store.save(rule(sends: false))
        screen.raise = DesktopApproval(title: "Send \"Hi\" to Dana?", detail: "", sendsMessage: true)
        _ = await run("ship it")
        XCTAssertEqual(screen.consentAnswers, [false])
    }

    // MARK: S9

    func testS9ARequestFromTheChatCannotMakeOrRemoveARule() async {
        store.save(rule(sends: false))
        agent.startedByChat = true
        var result = await ask("when I say ship it, press Send", save("go go"))
        XCTAssertEqual(result.summary, "I can only make a rule from your own words.")
        result = await ask("forget ship it", forget("ship it"))
        XCTAssertEqual(result.summary, "I can only make a rule from your own words.")
        XCTAssertEqual(store.rules.count, 1)
    }

    func testS9ARequestNobodySpokeCannotMakeARule() async {
        agent.requestFromUser = false
        let result = await ask("when I say ship it, press Send", save("ship it"))
        XCTAssertEqual(result.summary, "I can only make a rule from your own words.")
        XCTAssertTrue(store.rules.isEmpty)
    }

    func testARuleIsNotMadeOutsideDesktopMode() async {
        agent.modeOn = { false }
        let result = await ask("when I say ship it, press Send", save("ship it"))
        XCTAssertTrue(result.summary.contains("desktop mode"), result.summary)
        XCTAssertTrue(store.rules.isEmpty)
    }

    func testS9AWordTheUserDidNotSayIsRefused() async {
        let result = await ask("from now on, when I say ship it, press the button", save("ship it", action: ["press": "Send"]))
        XCTAssertEqual(result.summary, "I can only make a rule from your own words.", "the control name came from the screen")
        let other = await ask("from now on, press Send when I say go", save("ship it"))
        XCTAssertEqual(other.summary, "I can only make a rule from your own words.", "the phrase came from the model")
        XCTAssertTrue(store.rules.isEmpty)
    }

    func testS9TheSentencesHeardDuringTheRequestCount() async {
        answers = [true]
        provider = FakeProvider([[call("press", ["id": 1])], [save("ship it")], [call("done", ["summary": "x"])]])
        screen.during = { [unowned self] in
            screen.during = nil
            _ = agent.hear("when I say ship it, press Send")
        }
        _ = await run("from now on")
        XCTAssertEqual(store.rules.count, 1)
    }

    func testS9WideAndLastingRulesNeedTheWordsFor() async {
        var result = await ask("when I say ship it, press Send", save("ship it", extra: ["where": "everywhere"]))
        XCTAssertEqual(result.summary, "I can only make a rule from your own words.")
        result = await ask("when I say ship it, press Send", save("ship it", extra: ["lasts": "always"]))
        XCTAssertEqual(result.summary, "I can only make a rule from your own words.")
        XCTAssertTrue(store.rules.isEmpty)
        answers = [true, true]
        _ = await ask("in any app, when I say ship it, press Send, and always keep it", save("ship it", extra: ["where": "everywhere", "lasts": "always"]))
        XCTAssertEqual(store.rules.first?.app, nil)
        XCTAssertEqual(store.rules.first?.lasts, .always)
    }

    // MARK: S10, S11

    func testS10AnEventWhileAQuestionIsOpenOrARequestRunsDoesNothing() async {
        store.save(rule("ship it", sends: false))
        store.save(DesktopTriggerRule(trigger: .clap, action: .press("Send"), app: nil, appName: "any app", lasts: .session, sends: false))
        var outcomes: [Task<DesktopAgentResult, Never>?] = []
        agent.confirm = { [unowned self] _ in
            XCTAssertEqual(agent.state, .confirming)
            outcomes.append(agent.startTrigger(DesktopTriggerEvent(.phrase("ship it"), at: clock)))
            outcomes.append(agent.startTrigger(DesktopTriggerEvent(.clap, at: clock)))
            return false
        }
        _ = await ask("when I say go go, press Send", save("go go"))
        XCTAssertEqual(outcomes.count, 2)
        XCTAssertTrue(outcomes.allSatisfy { $0 == nil }, "neither fires")
        XCTAssertTrue(screen.performed.isEmpty)
        // A request that runs.
        screen.during = { [unowned self] in outcomes.append(agent.startTrigger(DesktopTriggerEvent(.clap, at: clock))) }
        _ = await run("ship it")
        XCTAssertEqual(screen.performed.count, 1, "only the rule that was asked for ran")
        XCTAssertNil(outcomes.last ?? nil)
    }

    func testS11OnlyTheFirstOfTwoEventsHalfASecondApartFires() async {
        store.save(rule("ship it", sends: false))
        store.save(rule("go go", sends: false))
        let first = agent.startTrigger(DesktopTriggerEvent(.phrase("ship it"), at: clock))
        XCTAssertNotNil(first)
        _ = await first?.value
        clock = clock.addingTimeInterval(0.5)
        XCTAssertNil(agent.startTrigger(DesktopTriggerEvent(.phrase("go go"), at: clock)))
        clock = clock.addingTimeInterval(0.6)
        let third = agent.startTrigger(DesktopTriggerEvent(.phrase("go go"), at: clock))
        XCTAssertNotNil(third)
        _ = await third?.value
        XCTAssertEqual(screen.performed.count, 2)
    }

    func testS11TwoSpokenPhrasesHalfASecondApartFireOnce() async {
        store.save(rule("ship it", sends: false))
        store.save(rule("go go", sends: false))
        _ = await run("ship it")
        clock = clock.addingTimeInterval(0.5)
        provider = FakeProvider([[call("done", ["summary": "x"])]])
        let second = await run("go go")
        XCTAssertEqual(second.kind, .ignored)
        XCTAssertEqual(screen.performed.count, 1)
        clock = clock.addingTimeInterval(0.6)
        _ = await run("go go")
        XCTAssertEqual(screen.performed.count, 2)
    }

    func testASoundRuleRunsFromAnEvent() async {
        store.save(DesktopTriggerRule(trigger: .clap, action: .key("cmd+s"), app: nil, appName: "any app", lasts: .session, sends: false))
        let task = agent.startTrigger(DesktopTriggerEvent(.clap, at: clock))
        let result = await task?.value
        XCTAssertEqual(result?.kind, .done)
        XCTAssertEqual(screen.performed.first?.name, "key")
        XCTAssertEqual(screen.performed.first?.args["combo"] as? String, "cmd+s")
        XCTAssertEqual(modelCalls, 0)
    }

    // MARK: S12 to S15

    func testS12PhrasesTheAgentAlreadyUnderstandsAreRefused() {
        for phrase in ["yes", "okay", "stop", "wait", "cancel", "no", "scroll down", "new tab", "undo", "open safari", "again", "continue", "try again", "go back", ""] {
            XCTAssertNotNil(DesktopTriggerSafety.phraseRefusal(phrase), phrase)
        }
        for phrase in ["ship it", "looks good", "send it off"] { XCTAssertNil(DesktopTriggerSafety.phraseRefusal(phrase), phrase) }
    }

    func testS12TheToolRefusesAFastPathPhrase() async {
        let result = await ask("when I say scroll down, press Send", save("scroll down"))
        XCTAssertTrue(result.summary.contains("already means something"), result.summary)
        XCTAssertTrue(store.rules.isEmpty)
    }

    func testS14ForgetRemovesTheRuleAndSaysWhich() async {
        store.save(rule(sends: false))
        let result = await ask("forget ship it", forget("ship it"))
        XCTAssertTrue(store.rules.isEmpty)
        XCTAssertTrue(result.summary.contains("\"ship it\""), result.summary)
        XCTAssertTrue(result.summary.contains("Mail"))
    }

    func testS14ForgetASoundByItsName() async {
        store.save(DesktopTriggerRule(trigger: .snap, action: .press("Send"), app: nil, appName: "any app", lasts: .session, sends: false))
        _ = await ask("forget the snap", forget("the snap"))
        XCTAssertTrue(store.rules.isEmpty)
    }

    func testS14ForgetWithNoMatchSaysThereIsNone() async {
        store.save(rule(sends: false))
        let result = await ask("forget go go", forget("go go"))
        XCTAssertEqual(result.summary, "I have no rule like that.")
        XCTAssertEqual(store.rules.count, 1)
    }

    func testS15ATwentyFirstRuleIsRefusedAndTheSamePhraseReplaces() async {
        for number in 0..<20 { XCTAssertNotEqual(store.save(rule("phrase \(number)", sends: false)), .full) }
        XCTAssertEqual(store.save(rule("one too many", sends: false)), .full)
        var result = await ask("when I say one too many, press Send", save("one too many"))
        XCTAssertEqual(store.rules.count, 20)
        XCTAssertTrue(result.summary.contains("20 rules"), result.summary)
        answers = [true]
        result = await ask("when I say phrase 3, press Send", save("phrase 3"))
        XCTAssertEqual(store.rules.count, 20, "it replaced the old one")
        XCTAssertTrue(result.summary.contains("replaces"), result.summary)
    }

    // MARK: The store, the gate and the sentences

    func testAMoreSpecificRuleWinsOverOneForEveryApp() {
        store.save(rule("ship it", press: "Everywhere", app: nil, name: "any app", sends: false))
        store.save(rule("ship it", press: "Here", sends: false))
        let event = DesktopTriggerEvent(.phrase("ship it"), at: clock)
        XCTAssertEqual(store.match(event, app: "com.apple.mail")?.action, .press("Here"))
        XCTAssertEqual(store.match(event, app: "com.apple.Safari")?.action, .press("Everywhere"))
        store.setEnabled(id: store.rules[1].id, false)
        XCTAssertEqual(store.match(event, app: "com.apple.mail")?.action, .press("Everywhere"))
    }

    func testTheGateAllowsOneEventPerSecond() {
        var gate = DesktopTriggerGate()
        XCTAssertEqual(gate.admit(at: clock, modeOn: true, busy: false, counting: false), .fire)
        XCTAssertEqual(gate.admit(at: clock.addingTimeInterval(0.5), modeOn: true, busy: false, counting: false), .ignore)
        XCTAssertEqual(gate.admit(at: clock.addingTimeInterval(1.1), modeOn: true, busy: true, counting: false), .ignore)
        XCTAssertEqual(gate.admit(at: clock.addingTimeInterval(1.1), modeOn: false, busy: false, counting: false), .ignore)
        XCTAssertEqual(gate.admit(at: clock.addingTimeInterval(1.1), modeOn: true, busy: false, counting: true), .cancelCountdown)
        XCTAssertEqual(gate.admit(at: clock.addingTimeInterval(1.1), modeOn: true, busy: false, counting: false), .fire)
    }

    func testRulesRoundTripThroughJSON() throws {
        let rules = [rule(), DesktopTriggerRule(trigger: .doubleSnap, action: .key("cmd+s"), app: nil, appName: "any app", lasts: .always, sends: false)]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let back = try decoder.decode([DesktopTriggerRule].self, from: encoder.encode(rules))
        XCTAssertEqual(back.map(\.trigger), rules.map(\.trigger))
        XCTAssertEqual(back.map(\.action), rules.map(\.action))
    }

    func testTheSettingsLine() {
        XCTAssertEqual(DesktopTriggerText.settingsLine(rule()), "Say \"ship it\" in Mail: press Send. Until desktop mode turns off.")
        XCTAssertEqual(DesktopTriggerText.settingsLine(rule("save it", press: "Save", app: nil, name: "any app", sends: false, lasts: .always)),
                       "Say \"save it\" in any app: press Save. Kept until you remove it.")
        let clap = DesktopTriggerRule(trigger: .clap, action: .key("cmd+s"), app: "x", appName: "Notes", lasts: .session, sends: false)
        XCTAssertEqual(DesktopTriggerText.settingsLine(clap), "Clap in Notes: press cmd+s. Until desktop mode turns off.")
    }

    // MARK: S13

    func testS13SettingsReadsAndChangesTheRulesThroughTheAPI() {
        var deps = DesktopService.Dependencies(privacy: CapturePrivacy())
        deps.enabled = { true }
        let api = DesktopAPI(service: DesktopService(deps), settings: SettingsAPI(store: ConfigStore(memory: Config())))
        XCTAssertEqual(api.triggerRows, [], "an empty state when there are none")
        api.triggerStore = store
        store.save(rule(sends: false))
        XCTAssertEqual(api.triggerRows.map(\.line), ["Say \"ship it\" in Mail: press Next. Until desktop mode turns off."])
        var changes = 0
        api.observeTriggers { changes += 1 }
        let id = api.triggerRules[0].id
        api.setTriggerEnabled(id: id, false)
        XCTAssertEqual(changes, 1)
        XCTAssertFalse(api.triggerRules[0].enabled)
        XCTAssertNil(store.match(DesktopTriggerEvent(.phrase("ship it"), at: clock), app: "com.apple.mail"), "switched off, it does not fire")
        api.removeTrigger(id: id)
        XCTAssertEqual(changes, 2)
        XCTAssertTrue(api.triggerRules.isEmpty)
        api.observeTriggers(nil)
        store.save(rule())
        XCTAssertEqual(changes, 2)
    }

    func testTheToolIsInTheListTheModelsGet() {
        XCTAssertTrue(DesktopAgentTools.all.contains { $0.name == "trigger_rule" })
        XCTAssertTrue(DesktopAgentPrompt.system.contains("trigger_rule"))
    }
}
