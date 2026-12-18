import XCTest
@testable import IronPetCore

/// A test shop: ten products, a cart whose count is in the tree, and a pay button. A press on a product adds it once.
@MainActor
final class ShopScreen: DesktopScreen {
    static let products = ["milk", "butter", "eggs", "flour", "sugar", "salt", "tea", "rice", "oil", "jam"]
    var unavailable: String?
    var cart: [String] = []
    var performed: [DesktopToolCall] = []
    var ticks = 0
    /// The filler lines carry the number of actions so far, so every tree differs. A test of a toggle turns it off.
    var showsTicks = true
    /// Lines added to every tree, so a tree is as large as a real page's.
    var filler = 0
    var picture: Data?
    var onPerform: ((DesktopToolCall) -> Void)?

    func appExists(_ name: String) -> Bool { false }
    func reset() {}
    var tree: String {
        var lines = ["Frontmost app: Shop", "Cart (\(cart.count))"]
        for (index, name) in Self.products.enumerated() { lines.append("[\(index + 1)] button \"Add \(name)\"") }
        lines.append("[20] button \"Pay now\"")
        for line in 0..<filler { lines.append("[\(100 + line)] link \"Product \(line) of page \(showsTicks ? ticks : 0) with a long name\" actions: AXPress") }
        return lines.joined(separator: "\n")
    }
    func readTree() async -> DesktopTree { DesktopTree(text: tree, count: 12) }
    func readLines(app: String?) async -> DesktopLines? { nil }
    func target(of call: DesktopToolCall) async -> DesktopTarget {
        let id = call.elementID ?? 0
        let label = id == 20 ? "Pay now" : (Self.products.indices.contains(id - 1) ? "Add \(Self.products[id - 1])" : "")
        return DesktopTarget(point: DesktopPoint(x: 10, y: 20), label: label)
    }
    func perform(_ call: DesktopToolCall, approved: Bool, ask: @escaping (String) async -> Bool) async -> DesktopToolResult {
        performed.append(call)
        ticks += 1
        onPerform?(call)
        if call.name == "press", let id = call.elementID, Self.products.indices.contains(id - 1), !cart.contains(Self.products[id - 1]) { cart.append(Self.products[id - 1]) }
        if call.name == "screenshot" { return picture.map { DesktopToolResult(text: "shot", image: $0) } ?? DesktopToolResult(text: "no picture", isError: true) }
        return DesktopToolResult(text: "ok", how: "fake")
    }
}

/// A model that plays a script and records the history it was given. A turn may report a cost or tokens, or fail.
final class ScriptedProvider: DesktopModelProvider, @unchecked Sendable {
    struct Step {
        var calls: [DesktopToolCall] = []
        var text = ""
        var cost: Double?
        var usage: DesktopUsage?
        var error: String?
    }
    var name = "Scripted model"
    var turnLimit: Int?
    var script: (Int, [DesktopMessage]) -> Step
    private(set) var histories: [[DesktopMessage]] = []
    private(set) var screens: [DesktopScreenBlock] = []
    /// Called with each history the moment the model gets it.
    var onHistory: (([DesktopMessage]) -> Void)?

    init(_ script: @escaping (Int, [DesktopMessage]) -> Step) { self.script = script }

    func replace(_ script: @escaping (Int, [DesktopMessage]) -> Step) { self.script = script; histories = []; screens = [] }

    func turn(history: [DesktopMessage], screen: DesktopScreenBlock, system: String, tools: [DesktopToolDef],
              run: @escaping @Sendable (DesktopToolCall) async -> DesktopToolResult) async throws -> DesktopTurn {
        let index = histories.count
        histories.append(history)
        screens.append(screen)
        onHistory?(history)
        var step = script(index, history)
        if let error = step.error { throw DesktopProviderError(error) }
        for number in step.calls.indices {
            step.calls[number].id = "t\(index)-\(number)"
            _ = await run(step.calls[number])
        }
        return DesktopTurn(text: step.text, calls: step.calls, stopReason: "end_turn", headers: 0.01, firstCall: 0.02, total: 0.03, usage: step.usage, cost: step.cost)
    }

    /// Every text of a history message, for a test that looks for a phrase.
    static func text(_ message: DesktopMessage) -> String {
        switch message {
        case .user(let text): return text
        case .assistant(let text, let calls): return text + calls.map(\.name).joined(separator: ",")
        case .results(let results, let note): return results.map(\.outcome.text).joined(separator: "\n") + "\n" + note
        }
    }
}

@MainActor
final class DesktopLongTaskTests: XCTestCase {
    var shop: ShopScreen!
    var agent: DesktopAgent!
    var provider: ScriptedProvider!
    var questions: [String] = []
    var answers: [Bool] = []
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    let eight = ["milk", "butter", "eggs", "flour", "sugar", "salt", "tea", "rice"]

    override func setUp() async throws {
        shop = ShopScreen()
        agent = DesktopAgent(screen: shop)
        provider = ScriptedProvider { _, _ in .init() }
        agent.makeProvider = { [unowned self] in provider }
        agent.now = { [unowned self] in clock }
        agent.confirm = { [unowned self] question in
            questions.append(question)
            return answers.isEmpty ? false : answers.removeFirst()
        }
    }

    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }
    private func press(_ id: Int) -> DesktopToolCall { call("press", ["id": id]) }
    private func done(_ summary: String) -> DesktopToolCall { call("done", ["summary": summary]) }
    private func steps(_ args: [String: Any]) -> DesktopToolCall { call("steps", args) }
    private func run(_ text: String) async -> DesktopAgentResult { await agent.run(transcript: text, timing: DesktopTiming()) }

    /// Turn 0 lists the steps and adds the first product. Turn k (k >= 1) marks 1...k done and adds product k + 1. After `items` turns it reports.
    private func shopping(items: [String], then: @escaping (Int) -> ScriptedProvider.Step = { _ in .init(calls: []) }) -> (Int, [DesktopMessage]) -> ScriptedProvider.Step {
        return { index, _ in
            if index == 0 { return .init(calls: [self.steps(["items": items]), self.press(1)]) }
            if index < items.count { return .init(calls: [self.steps(["done": Array(1...index), "current": index + 1]), self.press(index + 1)]) }
            return then(index)
        }
    }

    // MARK: S1, a request with many parts

    func testEightItemsAreAllInTheCart() async {
        provider.replace(shopping(items: eight) { _ in .init(calls: [self.steps(["done": [8]]), self.done("All eight are in the cart.")]) })
        let result = await run("put these eight in the cart")
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(shop.cart, eight)
        XCTAssertEqual(agent.steps.doneCount, 8)
        XCTAssertEqual(result.summary, "All eight are in the cart.")
    }

    func testTwoNotFoundAreNamedByTheCodeWhenTheSummaryLeavesThemOut() async {
        let list = Array(eight.prefix(6)) + ["caviar", "saffron"]
        provider.replace { index, _ in
            if index == 0 { return .init(calls: [self.steps(["items": list]), self.press(1), self.press(2), self.press(3)]) }
            if index == 1 { return .init(calls: [self.steps(["done": [1, 2, 3]]), self.press(4), self.press(5), self.press(6)]) }
            return .init(calls: [self.steps(["done": [4, 5, 6], "not_found": [7, 8], "reason": "no such product"]), self.done("Added milk, butter, eggs, flour, sugar and salt.")])
        }
        let result = await run("put these eight in the cart")
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(shop.cart.count, 6)
        XCTAssertEqual(result.summary, "Added milk, butter, eggs, flour, sugar and salt. Not found: caviar, saffron.")
    }

    func testDoneWithOpenStepsGetsOneReminderThenEndsAndNamesWhatIsLeft() async {
        provider.replace { index, _ in
            switch index {
            case 0: return .init(calls: [self.steps(["items": ["milk", "butter", "eggs"]]), self.press(1), self.done("Done.")])
            default: return .init(calls: [self.done("Done.")])
            }
        }
        let result = await run("put milk, butter and eggs in the cart")
        XCTAssertEqual(provider.histories.count, 2, "one more turn after the reminder, then the request ends")
        let reminder = ScriptedProvider.text(provider.histories[1].last!)
        XCTAssertTrue(reminder.contains("still open") && reminder.contains("milk") && reminder.contains("butter"), reminder)
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(result.summary, "Done. Not done: milk, butter, eggs.")
    }

    func testAStepsCallIsNotAnActionAndLeavesNoMarkerOrLogEntry() async {
        provider.replace { index, _ in index == 0 ? .init(calls: [self.steps(["items": ["a", "b", "c"]])]) : .init(calls: [self.done("ok")]) }
        let result = await run("do three things")
        XCTAssertTrue(shop.performed.isEmpty)
        XCTAssertEqual(result.actions, [])
    }

    // MARK: S2, no progress

    private func stuckScript(_ calls: @escaping (Int) -> [DesktopToolCall]) -> (Int, [DesktopMessage]) -> ScriptedProvider.Step {
        { index, _ in .init(calls: index == 0 ? [self.steps(["items": ["a", "b", "c"]])] + calls(index) : calls(index)) }
    }

    func testTheSameActionStopsWithinFiveTurnsAndTheMessageNamesTheStepAndTheLastAction() async {
        provider.replace(stuckScript { _ in [self.press(11)] })
        let result = await run("press the thing")
        XCTAssertEqual(provider.histories.count, 4, "the first turn also wrote the steps, so its calls differ from the next ones")
        XCTAssertEqual(result.kind, .failed)
        XCTAssertTrue(result.summary.contains("1 of 3: a"), result.summary)
        XCTAssertTrue(result.summary.contains("The last action was: Pressing"), result.summary)
        XCTAssertEqual(result.headline, "Stuck at 1 of 3: a")
        XCTAssertTrue(result.resumable)
    }

    func testFiveDifferentActionsOnAPageThatDoesNotReactStopAtFive() async {
        provider.replace(stuckScript { [self] index in [call("scroll", ["direction": "down", "amount": Double(index + 1)])] })
        shop.onPerform = nil
        let result = await run("scroll around")
        XCTAssertEqual(provider.histories.count, 5)
        XCTAssertEqual(result.kind, .failed)
    }

    func testAPressThatTogglesBetweenTheSameTwoScreensIsStopped() async {
        var flip = false
        let toggling = ShopScreen()
        toggling.showsTicks = false
        toggling.onPerform = { _ in flip.toggle(); toggling.filler = flip ? 3 : 0 }
        agent = DesktopAgent(screen: toggling)
        agent.makeProvider = { [unowned self] in provider }
        provider.replace(stuckScript { [self] index in [call("scroll", ["direction": "down", "amount": Double(index + 1)])] })
        let result = await run("toggle")
        XCTAssertEqual(result.kind, .failed)
        XCTAssertLessThanOrEqual(provider.histories.count, 6, "the first move to the other screen is new, then five turns only revisit")
    }

    func testTwelveScrollsWithAChangingTreeAndACartThatCountsUpDoNotStop() async {
        provider.replace { index, _ in
            if index < 12 { return .init(calls: [self.call("scroll", ["direction": "down", "amount": Double(index + 1)])]) }
            if index < 18 { return .init(calls: [self.press(index - 11)]) }
            return .init(calls: [self.done("Done.")])
        }
        shop.filler = 2
        let result = await run("scroll and add")
        XCTAssertEqual(result.kind, .done, result.summary)
        XCTAssertEqual(provider.histories.count, 19)
    }

    func testFiveReadOnlyTurnsDoNotStop() async {
        provider.replace { index, _ in index < 5 ? .init(calls: [self.call("read_window", ["window": "w\(index + 1)"])]) : .init(calls: [self.done("Read.")]) }
        let result = await run("read five windows")
        XCTAssertEqual(result.kind, .done)
    }

    // MARK: S3, continue

    private enum Way: CaseIterable { case escTwice, said, stuck, cost, turnLimit, providerError }

    /// Runs the shopping request until it ends at step 4 of 8 in the given way.
    private func stopAtStepFour(_ way: Way) async -> DesktopAgentResult {
        provider.replace { [self] index, history in
            var step = shopping(items: eight)(index, history)
            if index >= eight.count || index >= 4 {
                switch way {
                case .stuck: step = .init(calls: [press(1)])
                case .providerError: step = .init(error: "The connection dropped")
                default: step = .init(calls: [call("scroll", ["direction": "down", "amount": Double(index)])])
                }
            }
            if way == .cost { step.cost = 0.3 }
            return step
        }
        switch way {
        case .escTwice: shop.onPerform = { [self] _ in if shop.performed.count == 4 { agent.receive(.key(code: 53)); agent.receive(.key(code: 53)) } }
        case .said: shop.onPerform = { [self] _ in if shop.performed.count == 4 { agent.stop(reason: "you said stop") } }
        case .cost: answers = [false]
        case .turnLimit: agent.maxTurns = 4
        case .stuck, .providerError: break
        }
        return await run("put these in the cart")
    }

    func testContinueGoesOnFromStepFourAfterEachWayOfStopping() async {
        for way in Way.allCases {
            setUpAgain()
            let first = await stopAtStepFour(way)
            XCTAssertTrue(first.resumable, "\(way): \(first.summary)")
            XCTAssertEqual(agent.steps.doneCount, 3, "\(way)")
            XCTAssertEqual(shop.cart.count, 4, "\(way)")
            shop.onPerform = nil
            provider.replace { _, _ in .init(calls: [self.done("Carried on.")]) }
            let second = await run("continue")
            XCTAssertEqual(second.kind, .done, "\(way)")
            guard case .user(let firstMessage)? = provider.histories.first?.first else { return XCTFail("\(way): no first message") }
            XCTAssertTrue(firstMessage.contains("Request: put these in the cart"), "\(way): the original request")
            XCTAssertFalse(firstMessage.contains("Request: continue"), "\(way)")
            XCTAssertTrue(firstMessage.contains("1. milk (done)") && firstMessage.contains("3. eggs (done)"), "\(way): done steps\n\(firstMessage)")
            XCTAssertTrue(firstMessage.contains("4. flour (open)") || firstMessage.contains("4. flour"), "\(way)")
            XCTAssertTrue(firstMessage.contains("press \"Add butter\""), "\(way): the actions that ran")
            XCTAssertTrue(provider.screens.first?.text.contains("Cart (4)") == true, "\(way): the current screen")
            XCTAssertTrue(firstMessage.contains("Look at the screen"), "\(way): check before repeating")
            XCTAssertFalse(firstMessage.contains("Earlier in this conversation"), "\(way): the stopped request is not listed as handled")
        }
    }

    private func setUpAgain() {
        shop = ShopScreen()
        agent = DesktopAgent(screen: shop)
        provider = ScriptedProvider { _, _ in .init() }
        agent.makeProvider = { [unowned self] in provider }
        agent.now = { [unowned self] in clock }
        agent.confirm = { [unowned self] question in questions.append(question); return answers.isEmpty ? false : answers.removeFirst() }
        questions = []
        answers = []
    }

    private func continueIsAPlainRequest(after prepare: () async -> Void, _ what: String) async {
        setUpAgain()
        _ = await stopAtStepFour(.said)
        await prepare()
        shop.onPerform = nil
        provider.replace { _, _ in .init(calls: [self.done("ok")]) }
        _ = await run("continue")
        guard case .user(let firstMessage)? = provider.histories.first?.first else { return XCTFail("\(what): no first message") }
        XCTAssertTrue(firstMessage.contains("Request: continue"), "\(what): \(firstMessage.prefix(200))")
        XCTAssertFalse(firstMessage.contains("Steps so far"), what)
    }

    func testContinueDoesNotResumeAfterANewConversation() async {
        await continueIsAPlainRequest(after: { self.agent.newConversation() }, "newConversation")
    }

    func testContinueDoesNotResumeAfterTenMinutes() async {
        await continueIsAPlainRequest(after: { self.clock = self.clock.addingTimeInterval(601) }, "10 minutes")
    }

    func testContinueDoesNotResumeAfterAnotherModelRequest() async {
        await continueIsAPlainRequest(after: {
            self.provider.replace { _, _ in .init(calls: [self.done("Something else.")]) }
            _ = await self.run("what is on the page")
        }, "another request")
    }

    func testTryAgainResumesLikeContinueWhenTheLastResultIsResumable() async {
        _ = await stopAtStepFour(.said)
        shop.onPerform = nil
        provider.replace { _, _ in .init(calls: [self.done("Carried on.")]) }
        let second = await run("try again")
        XCTAssertEqual(second.kind, .done)
        guard case .user(let first)? = provider.histories.first?.first else { return XCTFail("no first message") }
        XCTAssertTrue(first.contains("Request: put these in the cart") && first.contains("1. milk (done)"), first)
    }

    func testARequestEndedByANoToARiskyActionCannotBeContinued() async {
        provider.replace { index, _ in index == 0 ? .init(calls: [self.press(20)]) : .init(calls: [self.done("x")]) }
        answers = [false]
        let result = await run("buy it")
        XCTAssertEqual(result.kind, .declined)
        XCTAssertFalse(result.resumable)
        XCTAssertFalse(agent.canContinue)
    }

    // MARK: S4, a long task stays small

    /// The estimated tokens of a request body: its bytes without the pictures' base64, over 3.5, plus 2,100 for each picture.
    static func tokens(of body: Data) throws -> (tokens: Int, pictures: Int) {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: body))
        var base64 = 0, pictures = 0
        func walk(_ value: Any) {
            if let dict = value as? [String: Any] {
                if dict["type"] as? String == "image", let source = dict["source"] as? [String: Any], let data = source["data"] as? String { base64 += data.utf8.count; pictures += 1 }
                if dict["type"] as? String == "image_url", let url = (dict["image_url"] as? [String: Any])?["url"] as? String { base64 += url.utf8.count; pictures += 1 }
                dict.values.forEach(walk)
            } else if let list = value as? [Any] { list.forEach(walk) }
        }
        walk(root)
        return (Int((Double(body.count - base64) / 3.5).rounded(.up)) + pictures * 2_100, pictures)
    }

    /// The tool_use ids and tool_result ids of a body from either provider.
    static func pairs(of body: Data) throws -> (uses: [String], results: [String]) {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        var uses: [String] = [], results: [String] = []
        for message in root["messages"] as? [[String: Any]] ?? [] {
            for block in message["content"] as? [[String: Any]] ?? [] {
                if block["type"] as? String == "tool_use", let id = block["id"] as? String { uses.append(id) }
                if block["type"] as? String == "tool_result", let id = block["tool_use_id"] as? String { results.append(id) }
            }
            for call in message["tool_calls"] as? [[String: Any]] ?? [] { if let id = call["id"] as? String { uses.append(id) } }
            if message["role"] as? String == "tool", let id = message["tool_call_id"] as? String { results.append(id) }
        }
        return (uses, results)
    }

    func testFortyTurnsOfBigTreesAndAPictureEveryTurnStayUnderSixtyThousandTokens() async throws {
        shop.filler = 260
        shop.picture = Data(repeating: 9, count: 6_000)
        let anthropic = AnthropicDesktopProvider(key: { "k" }, transport: FakeTransport())
        let openAI = OpenAIDesktopProvider(key: { "k" }, transport: FakeTransport())
        var largest = (anthropic: 0, openAI: 0)
        var failures: [String] = []
        provider.onHistory = { history in
            do {
                let a = try anthropic.body(history: history, screen: DesktopScreenBlock(text: ""), system: DesktopAgentPrompt.system, tools: DesktopAgentTools.all)
                let o = try openAI.body(history: history, screen: DesktopScreenBlock(text: ""), system: DesktopAgentPrompt.system, tools: DesktopAgentTools.all)
                let (at, _) = try Self.tokens(of: a), (ot, _) = try Self.tokens(of: o)
                largest = (max(largest.anthropic, at), max(largest.openAI, ot))
                for body in [a, o] {
                    let found = try Self.pairs(of: body)
                    if Set(found.uses) != Set(found.results) { failures.append("tool_use and tool_result differ in a body of \(history.count) messages") }
                }
            } catch { failures.append("\(error)") }
        }
        provider.replace { index, _ in index < 40 ? .init(calls: [self.call("click_at", ["x": 5, "y": index])]) : .init(calls: [self.done("Done.")]) }
        let result = await run("click forty times")
        XCTAssertEqual(result.kind, .done, result.summary)
        XCTAssertEqual(provider.histories.count, 41)
        XCTAssertEqual(failures, [])
        XCTAssertLessThan(largest.anthropic, 60_000)
        XCTAssertLessThan(largest.openAI, 60_000)
    }

    // MARK: S6, spending

    func testTheAgentAsksAtOneDollarThenAtTwoAndAYesGoesOn() async {
        provider.replace { index, _ in index < 12 ? .init(calls: [self.press(index % 10 + 1), self.steps(["items": ["a", "b", "c", "d", "e", "f", "g", "h"], "done": [1, 2, 3, 4, 5]])], cost: 0.3)
            : .init(calls: [self.done("Finished.")], cost: 0.3) }
        answers = [true, true, true]
        let result = await run("add everything")
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(questions.first, "This has cost about $1.20 in 4 steps, 5 of 8 done. Keep going?")
        XCTAssertEqual(questions.count, 3, "at $1, $2 and $3: \(questions)")
        XCTAssertTrue(questions[1].hasPrefix("This has cost about $2.1"), questions[1])
    }

    func testANoEndsWithWhatIsDoneAndContinueWorks() async {
        provider.replace(shopping(items: eight)  { _ in .init(calls: [self.call("scroll", ["direction": "down"])]) })
        let original = provider.script
        provider.script = { index, history in var step = original(index, history); step.cost = 0.5; return step }
        answers = [false]
        let result = await run("put these in the cart")
        XCTAssertEqual(result.kind, .failed)
        XCTAssertTrue(result.resumable)
        XCTAssertEqual(questions.count, 1)
        XCTAssertTrue(result.summary.contains("did not want to spend more"), result.summary)
        XCTAssertTrue(result.summary.contains("of 8 done"), result.summary)
        XCTAssertEqual(provider.histories.count, 2, "no model turn ran after the no")
        provider.replace { _, _ in .init(calls: [self.done("Carried on.")]) }
        let second = await run("continue")
        XCTAssertEqual(second.kind, .done)
    }

    func testNoAnswerCountsAsNo() async {
        provider.replace { index, _ in .init(calls: [self.call("scroll", ["direction": "down", "amount": Double(index + 1)])], cost: 0.6) }
        answers = []
        let result = await run("scroll a lot")
        XCTAssertEqual(result.kind, .failed)
        XCTAssertEqual(questions.count, 1)
    }

    func testTokensWithNoPriceAskAtTheTokenStep() async {
        XCTAssertEqual(agent.tokenStep, 1_500_000)
        agent.tokenStep = 10_000
        provider.replace { index, _ in index < 5 ? .init(calls: [self.call("scroll", ["direction": "down", "amount": Double(index + 1)])], usage: DesktopUsage(input: 4_000, output: 50))
            : .init(calls: [self.done("ok")], usage: DesktopUsage(input: 4_000, output: 50)) }
        answers = [true, true]
        _ = await run("scroll")
        XCTAssertEqual(questions.first, "This has used about 12 thousand tokens in 3 steps. Keep going?")
    }

    func testNoTokensAtAllAskAfterTheTurnStep() async {
        XCTAssertEqual(agent.turnStep, 60)
        agent.turnStep = 5
        shop.filler = 2
        provider.replace { index, _ in index < 7 ? .init(calls: [self.call("scroll", ["direction": "down", "amount": Double(index + 1)])]) : .init(calls: [self.done("ok")]) }
        answers = [true]
        let result = await run("scroll")
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(questions, ["This has taken 5 steps. Keep going?"])
    }

    func testAShortRequestIsNeverAsked() async {
        provider.replace { index, _ in index == 0 ? .init(calls: [self.press(1)], cost: 0.004) : .init(calls: [self.done("Done.")], cost: 0.003) }
        let result = await run("add milk")
        XCTAssertEqual(result.kind, .done)
        XCTAssertTrue(questions.isEmpty)
        XCTAssertEqual(provider.histories.count, 2)
    }

    // MARK: S8, the pay question

    func testAPayButtonAsksWithTheTotalAndTheShopAndAYesNeverCoversTheNext() async {
        let fake = FakeScreen()
        fake.labels = [1: "Pay now", 2: "Pay now"]
        fake.payments = [1: DesktopPayment(total: "€42.10", shop: "shop.example"), 2: DesktopPayment(total: "€57.00", shop: "shop.example")]
        agent = DesktopAgent(screen: fake)
        agent.makeProvider = { [unowned self] in provider }
        agent.confirm = { [unowned self] question in questions.append(question); return answers.isEmpty ? false : answers.removeFirst() }
        provider.replace { index, _ in index == 0 ? .init(calls: [self.press(1), self.press(2)]) : .init(calls: [self.done("x")]) }
        answers = [true, false]
        let result = await run("pay for it")
        XCTAssertEqual(questions, ["Pay €42.10 at shop.example?", "Pay €57.00 at shop.example?"], "each press asks, an earlier yes covers nothing")
        XCTAssertEqual(fake.performed.count, 1, "the second press was refused")
        XCTAssertEqual(result.kind, .declined)
    }

    func testAPayButtonWithNoReadableTotalSaysSo() async {
        let fake = FakeScreen()
        fake.labels = [1: "Pay now"]
        fake.payments = [1: DesktopPayment(total: nil, shop: "shop.example")]
        agent = DesktopAgent(screen: fake)
        agent.makeProvider = { [unowned self] in provider }
        agent.confirm = { [unowned self] question in questions.append(question); return false }
        provider.replace { index, _ in index == 0 ? .init(calls: [self.press(1)]) : .init(calls: [self.done("x")]) }
        _ = await run("pay for it")
        XCTAssertEqual(questions.count, 1)
        XCTAssertTrue(questions[0].contains("could not read the total"), questions[0])
        XCTAssertTrue(fake.performed.isEmpty)
    }

    func testTheCapsuleShowsTheStepWhileTheAgentWorks() async {
        var lines: [String?] = []
        agent.onSteps = { lines.append($0) }
        provider.replace(shopping(items: eight) { _ in .init(calls: [self.done("x")]) })
        _ = await run("put these in the cart")
        XCTAssertTrue(lines.contains("1 of 8: milk"))
        XCTAssertTrue(lines.contains("4 of 8: flour"))
        XCTAssertNil(lines.last ?? "x", "the line is cleared when the request ends")
    }
}
