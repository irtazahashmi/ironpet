import XCTest
@testable import IronPetCore

final class DesktopHistoryTests: XCTestCase {
    let system = DesktopAgentPrompt.system
    let tools = DesktopAgentTools.all

    /// A tree of 260 lines, as a page of a shop gives. `n` makes each turn's tree different.
    func tree(_ n: Int) -> String {
        (0..<260).map { "[\($0)] button \"Product \($0) of page \(n) with a long name\" actions: AXPress" }.joined(separator: "\n")
    }

    func call(_ id: Int, _ name: String = "press") -> DesktopToolCall {
        DesktopToolCall(id: "call-\(id)", name: name, args: ["id": id])
    }

    func result(_ call: DesktopToolCall, _ text: String = "ok", image: Data? = nil, error: Bool = false) -> DesktopMessage.Result {
        DesktopMessage.Result(call: call, outcome: DesktopToolResult(text: text, image: image, isError: error))
    }

    func filled(turns: Int, picture: Bool = true, spoken: [Int: String] = [:]) -> DesktopHistory {
        var history = DesktopHistory(head: "Now: today\nRequest: fill the cart", screen: tree(0))
        for turn in 1...turns {
            let c = call(turn)
            history.add(text: "", calls: [c], results: [result(c)], tree: tree(turn), spoken: spoken[turn].map { "\n\nThe user said while you were working: \"\($0)\"\nContinue." } ?? "",
                        image: picture ? Data(repeating: 7, count: 4000) : nil)
        }
        return history
    }

    func pairs(_ messages: [DesktopMessage]) -> (uses: Set<String>, results: Set<String>) {
        var uses = Set<String>(), results = Set<String>()
        for message in messages {
            switch message {
            case .assistant(_, let calls): calls.forEach { uses.insert($0.id) }
            case .results(let list, _, _): list.forEach { results.insert($0.call.id) }
            case .user: break
            }
        }
        return (uses, results)
    }

    func testAShortHistoryIsNotTouched() {
        var history = filled(turns: 3)
        let before = history.messages.count
        XCTAssertFalse(history.trim(system: system, tools: tools))
        XCTAssertEqual(history.messages.count, before)
    }

    func testFortyTurnsStayUnderSixtyThousandEstimatedTokens() {
        var history = DesktopHistory(head: "Now: today\nRequest: fill the cart", screen: tree(0))
        var largest = 0
        for turn in 1...40 {
            history.trim(system: system, tools: tools)
            largest = max(largest, history.estimate(system: system, tools: tools))
            let c = call(turn)
            history.add(text: "", calls: [c], results: [result(c)], tree: tree(turn), image: Data(repeating: 7, count: 4000))
        }
        XCTAssertLessThan(largest, 60_000)
        XCTAssertGreaterThan(largest, 20_000, "the history did grow, so the test means something")
    }

    func testEveryToolUseKeepsItsToolResultAfterATrim() {
        var history = filled(turns: 40)
        XCTAssertTrue(history.trim(system: system, tools: tools))
        let found = pairs(history.messages)
        XCTAssertEqual(found.uses, found.results)
        XCTAssertGreaterThanOrEqual(history.messages.count, 3, "never trimmed below 3 messages, since Codex starts a new thread at 1")
    }

    func testOldTreesAndPicturesGoButTheLastTwoTurnsKeepTheirs() {
        var history = filled(turns: 12)
        history.trim(system: system, tools: tools)
        let messages = history.messages
        guard case .results(_, let lastScreen, let lastImage) = messages[messages.count - 1] else { return XCTFail("shape") }
        XCTAssertTrue(lastScreen.contains("Product 5 of page 12"))
        XCTAssertNotNil(lastImage)
        guard case .results(_, let beforeScreen, let beforeImage) = messages[messages.count - 3] else { return XCTFail("shape") }
        XCTAssertTrue(beforeScreen.contains("page 11"), "the second to last turn keeps its tree")
        XCTAssertNotNil(beforeImage)
        for index in stride(from: 2, to: messages.count - 4, by: 2) {
            guard case .results(_, let screen, let image) = messages[index] else { continue }
            XCTAssertFalse(screen.contains("Product 5 of page"), "an old tree was kept at \(index)")
            XCTAssertNil(image)
        }
        guard case .user(let first) = messages[0] else { return XCTFail("shape") }
        XCTAssertTrue(first.contains("Request: fill the cart"))
        XCTAssertFalse(first.contains("Product 5 of page 0"), "the first message keeps the request and loses its tree")
    }

    func testWhatTheUserSaidMidTaskSurvivesTheTreeGoingAndTheTurnFolding() {
        var history = filled(turns: 30, spoken: [2: "no, skip the butter"])
        history.trim(system: system, tools: tools)
        let text = history.messages.map { message -> String in
            switch message {
            case .user(let text): return text
            case .assistant(let text, _): return text
            case .results(_, let screen, _): return screen
            }
        }.joined(separator: "\n")
        XCTAssertTrue(text.contains("no, skip the butter"), "the sentence is kept")
        var folded = filled(turns: 1_500, picture: false, spoken: [1: "make it the large one"])
        folded.trim(system: system, tools: tools)
        guard case .user(let first) = folded.messages[0] else { return XCTFail("shape") }
        XCTAssertTrue(first.contains("make it the large one"), "a folded turn's sentence moves to the progress note: \(first.suffix(300))")
    }

    func testASentenceWithALineBreakIsKeptWhole() {
        var history = DesktopHistory(head: "Request: fill the cart", screen: tree(0))
        for turn in 1...1_500 {
            let c = call(turn)
            let said = turn == 1 ? "\n\nThe user said while you were working: \"skip the butter\nand the eggs\"\nThese actions already ran and stay done: x.\nContinue, change course, or call done to stop." : ""
            history.add(text: "", calls: [c], results: [result(c)], tree: tree(turn), spoken: said)
        }
        history.trim(system: system, tools: tools)
        guard case .user(let first) = history.messages[0] else { return XCTFail("shape") }
        XCTAssertTrue(first.contains("skip the butter\nand the eggs"), String(first.suffix(400)))
    }

    func testAPictureTheModelAskedForIsDroppedFromOldTurns() {
        var history = DesktopHistory(head: "Request: look", screen: tree(0))
        for turn in 1...12 {
            let c = call(turn, "screenshot")
            history.add(text: "", calls: [c], results: [result(c, "shot", image: Data(repeating: 1, count: 4000))], tree: tree(turn))
        }
        history.trim(system: system, tools: tools)
        var pictures = 0
        for case .results(let list, _, _) in history.messages { pictures += list.filter { $0.outcome.image != nil }.count }
        XCTAssertEqual(pictures, 2, "only the last two turns keep a picture")
    }

    func testTreeResultsAreDroppedButAnswersKeepUpToAThousandCharacters() {
        var history = DesktopHistory(head: "Request: ask", screen: tree(0))
        let answer = String(repeating: "a", count: 1500)
        let tools3: [(String, String)] = [("read_window", tree(1)), ("ask_main_agent", answer), ("wait_for_reply", answer), ("press", String(repeating: "p", count: 900))]
        for (index, (name, text)) in tools3.enumerated() {
            let c = call(index + 1, name)
            history.add(text: "", calls: [c], results: [result(c, text)], tree: tree(index))
        }
        for turn in 5...14 { let c = call(turn); history.add(text: "", calls: [c], results: [result(c)], tree: tree(turn)) }
        history.trim(system: system, tools: tools)
        var seen: [String: Int] = [:]
        for case .results(let list, _, _) in history.messages { for r in list { seen[r.call.name] = max(seen[r.call.name] ?? 0, r.outcome.text.count) } }
        XCTAssertLessThan(seen["read_window"] ?? 0, 100, "a whole tree as a result is dropped")
        XCTAssertGreaterThan(seen["ask_main_agent"] ?? 0, 900)
        XCTAssertLessThan(seen["ask_main_agent"] ?? 0, 1_100)
        XCTAssertGreaterThan(seen["wait_for_reply"] ?? 0, 900)
        XCTAssertLessThan(seen["press"] ?? 0, 400)
    }

    func testOldTurnsFoldIntoOneProgressNoteWhenTheRestIsStillLarge() {
        var history = filled(turns: 1_500, picture: false)
        history.trim(system: system, tools: tools)
        XCTAssertLessThanOrEqual(history.estimate(system: system, tools: tools), DesktopHistory.trimTo + 5_000)
        guard case .user(let first) = history.messages[0] else { return XCTFail("shape") }
        XCTAssertTrue(first.contains("Progress so far"))
        XCTAssertLessThan(history.turnCount, 1_500)
        XCTAssertGreaterThanOrEqual(history.turnCount, DesktopHistory.freshTurns)
        let found = pairs(history.messages)
        XCTAssertEqual(found.uses, found.results)
    }

    func testTheStepsAreRepeatedInTheProgressNote() {
        var history = filled(turns: 60, picture: false)
        history.trim(system: system, tools: tools, steps: "1. milk (done)\n2. butter (open)")
        guard case .user(let first) = history.messages[0] else { return XCTFail("shape") }
        XCTAssertTrue(first.contains("2. butter (open)"))
    }

    func testATrimLeavesTheHistoryAloneUntilItGrowsPastTheLimitAgain() {
        var history = filled(turns: 14)
        XCTAssertTrue(history.trim(system: system, tools: tools))
        let after = history.messages
        // One more turn does not pass the limit again, so the old messages stay exactly as they are (the prompt cache keeps working).
        let c = call(15)
        history.add(text: "", calls: [c], results: [result(c)], tree: tree(15), image: Data(repeating: 7, count: 4000))
        XCTAssertFalse(history.trim(system: system, tools: tools))
        XCTAssertEqual(history.messages.count, after.count + 2)
        for index in 0..<(after.count - 2) { XCTAssertEqual(describe(history.messages[index]), describe(after[index]), "message \(index) changed") }
    }

    func describe(_ message: DesktopMessage) -> String {
        switch message {
        case .user(let text): return "u:" + text
        case .assistant(let text, let calls): return "a:" + text + calls.map(\.id).joined()
        case .results(let list, let screen, let image): return "r:" + list.map { $0.outcome.text }.joined() + screen + String(image?.count ?? 0)
        }
    }

    func testTheFirstMessageIsTheSameAsTheOldFirstMessageBeforeAnyTrim() {
        let history = DesktopHistory(head: DesktopAgentPrompt.head(request: "open mail", now: Date(timeIntervalSince1970: 0), timeZone: TimeZone(identifier: "UTC")!), screen: "tree")
        guard case .user(let text) = history.messages[0] else { return XCTFail("shape") }
        XCTAssertEqual(text, DesktopAgentPrompt.firstMessage(request: "open mail", screen: "tree", now: Date(timeIntervalSince1970: 0), timeZone: TimeZone(identifier: "UTC")!))
    }
}
