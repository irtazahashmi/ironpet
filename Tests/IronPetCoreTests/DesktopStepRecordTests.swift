import XCTest
@testable import IronPetCore

/// Part R, the step log (S151 to S153).
@MainActor
final class DesktopStepRecordTests: XCTestCase {
    private func record(_ step: Int = 3, firstToken: TimeInterval? = 0.58, usage: DesktopUsage? = DesktopUsage(input: 640, output: 85, cacheRead: 7_912, cacheWrite: 702)) -> DesktopStepRecord {
        DesktopStepRecord(step: step, firstToken: firstToken, model: 1.21, actions: 0.31, settle: 0.42, picture: 0.06, usage: usage,
                          firstByte: 0.41, streamTime: 0.80)
    }

    // MARK: S151

    func testAnthropicSetsTheFirstTokenFromTheFirstDeltaAndReadsUsageAsBefore() async {
        let start = Date(timeIntervalSince1970: 1_000)
        var now = start
        var reader = AnthropicStream(start: start, clock: { now })
        _ = try? reader.feed(#"data: {"type":"message_start","message":{"usage":{"input_tokens":812,"cache_read_input_tokens":6104,"cache_creation_input_tokens":830}}}"#)
        XCTAssertNil(reader.firstToken, "message_start is not a token")
        now = start.addingTimeInterval(0.58)
        _ = try? reader.feed(#"data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hi"}}"#)
        now = start.addingTimeInterval(2)
        _ = try? reader.feed(#"data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":" there"}}"#)
        XCTAssertEqual(reader.firstToken ?? -1, 0.58, accuracy: 0.0001, "only the first delta sets it")
        XCTAssertEqual(reader.usage, DesktopUsage(input: 812, output: nil, cacheRead: 6_104, cacheWrite: 830))
    }

    func testAnthropicWithoutAStartLeavesTheFirstTokenNil() async {
        var reader = AnthropicStream()
        _ = try? reader.feed(#"data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hi"}}"#)
        XCTAssertNil(reader.firstToken)
    }

    func testOpenAISetsTheFirstTokenOnTheFirstDelta() async {
        let start = Date(timeIntervalSince1970: 1_000)
        var now = start
        var reader = OpenAIResponsesStream(start: start, clock: { now })
        now = start.addingTimeInterval(0.2)
        _ = try? reader.feed(#"data: {"type":"response.created","response":{}}"#)
        XCTAssertNil(reader.firstToken, "a created event is not a token")
        now = start.addingTimeInterval(0.7)
        _ = try? reader.feed(#"data: {"type":"response.function_call_arguments.delta","item_id":"fc","delta":"{"}"#)
        now = start.addingTimeInterval(1.5)
        _ = try? reader.feed(#"data: {"type":"response.output_text.delta","delta":"x"}"#)
        XCTAssertEqual(reader.firstToken ?? -1, 0.7, accuracy: 0.0001)
    }

    // S209
    func testTheLineLeavesOutATokenFieldTheProviderDoesNotReport() async {
        let line = record(usage: DesktopUsage(input: 1_402, output: 64, cacheRead: 9_216, cacheWrite: nil)).line
        XCTAssertTrue(line.hasSuffix("picture 0.06 s, input 1,402, cache read 9,216, output 64"), line)
        XCTAssertFalse(line.contains("cache write"))
    }

    func testACodexTurnHasNoFirstToken() async {
        let turn = DesktopTurn(text: "", calls: [], stopReason: "end_turn", headers: 0, firstCall: nil, total: 1)
        XCTAssertNil(turn.firstToken)
    }

    // MARK: S152

    func testTheLineNamesEveryNumber() async {
        XCTAssertEqual(record().line,
                       "Step 3: first byte 0.41 s, first token 0.58 s, stream 0.80 s, model 1.21 s, actions 0.31 s, settle 0.42 s, picture 0.06 s, input 640, cache read 7,912, cache write 702, output 85")
    }

    func testTheLineSaysWhatTheProviderDidNotReport() async {
        XCTAssertTrue(record(usage: nil).line.hasSuffix("picture 0.06 s, tokens not reported"))
        XCTAssertTrue(record(firstToken: nil).line.hasPrefix("Step 3: first byte 0.41 s, first token not reported, stream 0.80 s, model 1.21 s"))
    }

    func testTheLineHoldsOnlyNumbers() async {
        let line = record().line
        let allowed = Set("Step first byte token stream model actions settle picture input cache read write output not reported tokens ,.:0123456789s")
        XCTAssertTrue(line.allSatisfy { allowed.contains($0) }, line)
    }

    // MARK: S153

    func testARowCarriesItsStepLinesInOrderAndDesktopActivityTextIsUnchanged() async {
        let activity = DesktopActivity()
        let t0 = Date(timeIntervalSince1970: 5_000)
        activity.start(request: "open Calendar", source: .voice, at: t0)
        activity.action("open_app \"Calendar\"")
        activity.step(record(1))
        let running = DesktopHelperLog.rows(from: activity.entries(at: t0), now: t0)
        XCTAssertEqual(running.first?.steps, [record(1).line], "a running request shows the steps so far")
        activity.step(record(2))
        activity.finish(kind: .done, summary: "Opened.", at: t0)
        let rows = DesktopHelperLog.rows(from: activity.entries(at: t0), now: t0)
        XCTAssertEqual(rows.first?.steps, [record(1).line, record(2).line])
        XCTAssertEqual(rows.first?.actions, ["open_app \"Calendar\""], "the steps are not mixed into the actions")
        XCTAssertEqual(activity.entries(at: t0).first?.actions, ["open_app \"Calendar\""], "desktop_activity reads actions only, so it has no step lines")
    }

    func testAtMost120StepsStay() async {
        let activity = DesktopActivity()
        let t0 = Date(timeIntervalSince1970: 5_000)
        activity.start(request: "long", source: .chat, at: t0)
        for step in 1...130 { activity.step(record(step)) }
        let entry = activity.entries(at: t0).first
        XCTAssertEqual(entry?.steps.count, 120)
        XCTAssertEqual(entry?.steps.first?.step, 11)
        XCTAssertEqual(entry?.steps.last?.step, 130)
    }

    func testAStepOutsideARequestIsIgnored() async {
        let activity = DesktopActivity()
        activity.step(record())
        XCTAssertTrue(activity.entries(at: Date()).isEmpty)
    }
}
