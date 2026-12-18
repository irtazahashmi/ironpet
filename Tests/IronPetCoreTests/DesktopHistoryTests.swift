import XCTest
@testable import IronPetCore

/// The history is text only and append-only (S133). The only change to an earlier message is the one cut past the hard limit.
final class DesktopHistoryTests: XCTestCase {
    let system = DesktopAgentPrompt.system
    let tools = DesktopAgentTools.all

    func call(_ id: Int, _ name: String = "press") -> DesktopToolCall {
        DesktopToolCall(id: "call-\(id)", name: name, args: ["id": id])
    }

    func result(_ call: DesktopToolCall, _ text: String = "ok", error: Bool = false) -> DesktopMessage.Result {
        DesktopMessage.Result(call: call, outcome: DesktopToolResult(text: text, isError: error))
    }

    func filled(turns: Int, text: String = "ok", spoken: [Int: String] = [:]) -> DesktopHistory {
        var history = DesktopHistory(head: "Now: today\nRequest: fill the cart")
        for turn in 1...turns {
            let c = call(turn)
            history.add(text: "", calls: [c], results: [result(c, text)],
                        note: spoken[turn].map { "\n\nThe user said while you were working: \"\($0)\"\nContinue, change course, or call done to stop." } ?? "")
        }
        return history
    }

    func describe(_ message: DesktopMessage) -> String {
        switch message {
        case .user(let text): return "u:" + text
        case .assistant(let text, let calls): return "a:" + text + calls.map(\.id).joined()
        case .results(let list, let note): return "r:" + list.map { $0.outcome.text }.joined() + note
        }
    }

    func testAShortHistoryIsNotTouched() async {
        var history = filled(turns: 3)
        let before = history.messages.map(describe)
        XCTAssertFalse(history.trim(system: system, tools: tools))
        XCTAssertEqual(history.messages.map(describe), before)
    }

    // S133: each history starts with the messages of the one before.
    func testTheHistoryOnlyGrows() async {
        var history = DesktopHistory(head: "Request: go")
        var previous: [String] = []
        for turn in 1...12 {
            let c = call(turn)
            history.add(text: "step \(turn)", calls: [c], results: [result(c, "result \(turn)")], note: turn == 5 ? "\nnote" : "")
            history.trim(system: system, tools: tools)
            let now = history.messages.map(describe)
            XCTAssertEqual(Array(now.prefix(previous.count)), previous, "turn \(turn) starts with the messages of turn \(turn - 1)")
            XCTAssertEqual(now.count, 1 + 2 * turn)
            previous = now
        }
        XCTAssertFalse(history.trimmed)
    }

    func testNoMessageHoldsAScreenOrAPicture() async {
        let c = call(1)
        var outcome = DesktopToolResult(text: "shot")
        outcome.image = Data([1])
        var history = DesktopHistory(head: "Request: go")
        history.add(text: "", calls: [c], results: [DesktopMessage.Result(call: c, outcome: outcome)])
        let text = history.messages.map(describe).joined()
        XCTAssertFalse(text.contains("New screen"))
        XCTAssertFalse(text.contains("Screen:"))
    }

    func testAnHundredTwentyStepRequestStaysUnderTheHardLimitWithoutACut() async {
        var history = DesktopHistory(head: "Request: fill the cart")
        for turn in 1...120 {
            let c = call(turn)
            history.add(text: "", calls: [c], results: [result(c, "pressed [\(turn)] and the page changed a little")])
        }
        XCTAssertFalse(history.trim(system: system, tools: tools))
        XCTAssertLessThan(history.estimate(system: system, tools: tools), DesktopHistory.hardLimit)
    }

    func testEveryToolUseKeepsItsToolResultAfterTheCut() async {
        var history = filled(turns: 60, text: String(repeating: "long result text ", count: 400))
        XCTAssertTrue(history.trim(system: system, tools: tools))
        XCTAssertTrue(history.trimmed)
        var uses = Set<String>(), results = Set<String>()
        for message in history.messages {
            switch message {
            case .assistant(_, let calls): calls.forEach { uses.insert($0.id) }
            case .results(let list, _): list.forEach { results.insert($0.call.id) }
            case .user: break
            }
        }
        XCTAssertEqual(uses, results)
        XCTAssertLessThanOrEqual(history.estimate(system: system, tools: tools), DesktopHistory.hardLimit)
        XCTAssertGreaterThanOrEqual(uses.count, DesktopHistory.freshTurns)
    }

    func testWhatTheUserSaidMidTaskSurvivesTheCut() async {
        var history = filled(turns: 60, text: String(repeating: "long result text ", count: 400), spoken: [3: "use the blue one"])
        XCTAssertTrue(history.trim(system: system, tools: tools))
        let first = history.messages.map(describe).first ?? ""
        XCTAssertTrue(first.contains("The user said: \"use the blue one\""), first)
    }

    func testTheStepsAreRepeatedInTheProgressNote() async {
        var history = filled(turns: 60, text: String(repeating: "long result text ", count: 400))
        history.trim(system: system, tools: tools, steps: "1. open the shop\n2. add milk")
        let first = history.messages.map(describe).first ?? ""
        XCTAssertTrue(first.contains("Steps now:\n1. open the shop\n2. add milk"), first)
    }

    func testTheFirstMessageIsTheHead() async {
        let history = DesktopHistory(head: DesktopAgentPrompt.head(request: "open mail", now: Date(timeIntervalSince1970: 0), timeZone: TimeZone(identifier: "UTC")!))
        guard case .user(let text) = history.messages[0] else { return XCTFail("shape") }
        XCTAssertTrue(text.contains("open mail"))
        XCTAssertFalse(text.contains("Screen:"))
    }
}
