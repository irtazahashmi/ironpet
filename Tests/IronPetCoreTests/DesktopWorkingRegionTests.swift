import XCTest
@testable import IronPetCore

/// Part AY addition: a working region at full resolution and a whole move per turn (S575 to S584).
final class DesktopWorkingRegionTests: XCTestCase {
    private let display = DesktopRect(x: 0, y: 0, width: 3440, height: 1440)

    private func region(_ rect: DesktopRect, scale: Double = 1, window: DesktopRect? = nil) -> DesktopWorkingRegion {
        DesktopWorkingRegion(rect: rect, display: display, displayNumber: 2, sourceScale: scale, window: window, mainWidth: 1280, mainHeight: 536)
    }

    // S575
    func testARegionOfTheDisplaysOwnPixelsIsNeitherScaledNorMoved() {
        let board = region(DesktopRect(x: 2210, y: 600, width: 100, height: 210))
        XCTAssertEqual(board.pixelSize.width, 100)
        XCTAssertEqual(board.pixelSize.height, 210)
        XCTAssertEqual(board.outputScale, 1.0, accuracy: 0.0001)
        let main = board.mainPixel(x: 50, y: 105)
        XCTAssertEqual(main.x, (2210 + 50) * 1280.0 / 3440, accuracy: 0.01)
        XCTAssertEqual(main.y, (600 + 105) * 536.0 / 1440, accuracy: 0.01)
    }

    func testARetinaDisplayGivesTwiceThePixelsAtScaleTwo() {
        let board = region(DesktopRect(x: 2210, y: 600, width: 100, height: 210), scale: 2)
        XCTAssertEqual(board.pixelSize.width, 200)
        XCTAssertEqual(board.pixelSize.height, 420)
        XCTAssertEqual(board.outputScale, 2.0, accuracy: 0.0001)
        let main = board.mainPixel(x: 100, y: 210)
        XCTAssertEqual(main.x, (2210 + 50) * 1280.0 / 3440, accuracy: 0.01, "region pixel 100 at scale 2 is 50 points in")
    }

    func testALargeRegionIsScaledDownToTheLongEdgeAndNeverUp() {
        let wide = region(DesktopRect(x: 0, y: 0, width: 2000, height: 1000))
        XCTAssertEqual(wide.pixelSize.width, 1024)
        XCTAssertEqual(wide.pixelSize.height, 512)
        XCTAssertEqual(wide.outputScale, 0.512, accuracy: 0.001)
        XCTAssertEqual(wide.captureLongEdge, 1024)
        let small = region(DesktopRect(x: 0, y: 0, width: 10, height: 10))
        XCTAssertEqual(small.pixelSize.width, 10, "never scaled up")
    }

    func testThePixelBudgetCapsASquareRegionBelowTheLongEdge() {
        let square = region(DesktopRect(x: 0, y: 0, width: 1000, height: 1000), scale: 2)
        XCTAssertLessThanOrEqual(square.pixelSize.width * square.pixelSize.height, 600_000)
        XCTAssertLessThan(square.pixelSize.width, 1024)
        XCTAssertEqual(square.pixelSize.width, square.pixelSize.height)
    }

    // S576
    func testItIsClearedWhenItsWindowMovesResizesOrTheDisplayChanges() {
        let window = DesktopRect(x: 2000, y: 500, width: 800, height: 900)
        let board = region(DesktopRect(x: 2210, y: 600, width: 100, height: 210), window: window)
        XCTAssertTrue(board.stillValid(window: window, display: display, displayNumber: 2))
        XCTAssertTrue(board.stillValid(window: DesktopRect(x: 2001.5, y: 500, width: 800, height: 900), display: display, displayNumber: 2), "within 2 points")
        XCTAssertFalse(board.stillValid(window: DesktopRect(x: 2010, y: 500, width: 800, height: 900), display: display, displayNumber: 2), "moved")
        XCTAssertFalse(board.stillValid(window: DesktopRect(x: 2000, y: 500, width: 820, height: 900), display: display, displayNumber: 2), "resized")
        XCTAssertFalse(board.stillValid(window: nil, display: display, displayNumber: 2), "closed")
        XCTAssertFalse(board.stillValid(window: window, display: DesktopRect(x: 0, y: 0, width: 1920, height: 1080), displayNumber: 2), "another display size")
        XCTAssertFalse(board.stillValid(window: window, display: display, displayNumber: 1), "another display")
    }

    // S577
    func testTheScreenBlockLineNamesTheRegionAndTheWayBackToThePicture() {
        let board = region(DesktopRect(x: 2210, y: 600, width: 100, height: 210))
        XCTAssertTrue(board.line.hasPrefix("Working region: 100×210 points at (2210, 600) on display 2, shown in the next picture at 1× (1 region pixel = 1 point). "), board.line)
        XCTAssertTrue(board.line.contains("click_at, hover and drag still take pixels of the main picture: region pixel (rx, ry) is main-picture pixel (822.326 + rx × 0.372, 223.333 + ry × 0.372)."), board.line)
    }

    func testBothProvidersPutTheRegionPictureAfterTheMainPicture() throws {
        let main = DesktopPicture(data: Data([1]), mediaType: "image/jpeg", width: 1280, height: 536)
        let part = DesktopPicture(data: Data([2]), mediaType: "image/jpeg", width: 100, height: 210)
        let block = DesktopScreenBlock(text: "Screen", picture: main, region: part)
        var messages: [[String: Any]] = [["role": "user", "content": "go"]]
        AnthropicDesktopProvider.append(block, to: &messages)
        let blocks = try XCTUnwrap(messages.last?["content"] as? [[String: Any]])
        let images = blocks.enumerated().filter { $0.element["type"] as? String == "image" }
        XCTAssertEqual(images.count, 2)
        XCTAssertEqual(((images[0].element["source"] as? [String: Any])?["data"]) as? String, Data([1]).base64EncodedString())
        XCTAssertEqual(((images[1].element["source"] as? [String: Any])?["data"]) as? String, Data([2]).base64EncodedString(), "the region after the main picture")
        XCTAssertEqual(images[1].offset, blocks.count - 1)
        let openAI = OpenAIDesktopProvider.screenMessage(block)
        let content = try XCTUnwrap(openAI["content"] as? [[String: Any]])
        let urls = content.compactMap { $0["image_url"] as? String }
        XCTAssertEqual(urls.count, 2)
        XCTAssertTrue(urls[0].hasSuffix(Data([1]).base64EncodedString()))
        XCTAssertTrue(urls[1].hasSuffix(Data([2]).base64EncodedString()))
        XCTAssertEqual(content.last?["detail"] as? String, "original")
        XCTAssertEqual(CodexDesktopProvider.pictures(of: block).map(\.data), [Data([1]), Data([2])])
    }

    func testTheCachedPrefixDoesNotChangeWhenARegionIsAdded() throws {
        let main = DesktopPicture(data: Data([1]), mediaType: "image/jpeg", width: 1280, height: 536)
        let part = DesktopPicture(data: Data([2]), mediaType: "image/jpeg", width: 100, height: 210)
        let history: [DesktopMessage] = [.user("go")]
        let transport = FakeTransport()
        let provider = AnthropicDesktopProvider(model: "claude-sonnet-5-5", key: { "k" }, transport: transport)
        let plain = try provider.body(history: history, screen: DesktopScreenBlock(text: "Screen", picture: main), system: "s", tools: DesktopAgentTools.all)
        let withRegion = try provider.body(history: history, screen: DesktopScreenBlock(text: "Screen", picture: main, region: part), system: "s", tools: DesktopAgentTools.all)
        let a = try XCTUnwrap(JSONSerialization.jsonObject(with: plain) as? [String: Any])
        let b = try XCTUnwrap(JSONSerialization.jsonObject(with: withRegion) as? [String: Any])
        XCTAssertEqual(try JSONSerialization.data(withJSONObject: a["tools"] ?? [], options: [.sortedKeys]), try JSONSerialization.data(withJSONObject: b["tools"] ?? [], options: [.sortedKeys]))
        XCTAssertEqual(try JSONSerialization.data(withJSONObject: a["system"] ?? [], options: [.sortedKeys]), try JSONSerialization.data(withJSONObject: b["system"] ?? [], options: [.sortedKeys]))
        let first = try XCTUnwrap((a["messages"] as? [[String: Any]])?.last?["content"] as? [[String: Any]])
        let second = try XCTUnwrap((b["messages"] as? [[String: Any]])?.last?["content"] as? [[String: Any]])
        XCTAssertEqual(second.count, first.count + 1, "one more block, at the end")
    }

    // S578, the checks that need no Mac
    func testAKeySequenceIsReadWithItsDefaults() throws {
        let call = DesktopToolCall(name: "key", args: ["sequence": ["up", "left", "left", "space"]])
        let parsed = try DesktopKeyList.parse(call.args).get()
        XCTAssertEqual(parsed.combos, ["up", "left", "left", "space"])
        XCTAssertEqual(parsed.gapMs, 30)
        XCTAssertEqual(try DesktopKeyList.parse(["sequence": ["a"], "gap_ms": 500]).get().gapMs, 500)
        XCTAssertEqual(try DesktopKeyList.parse(["combo": "cmd+t"]).get().combos, ["cmd+t"], "a plain combo is a sequence of one")
    }

    func testASequenceOverTwentyOrAGapOutsideTwentyToFiveHundredIsAnError() {
        XCTAssertEqual(DesktopKeyList.parse(["sequence": Array(repeating: "a", count: 21)]).failure, "sequence takes at most 20 keys.")
        XCTAssertNotNil(DesktopKeyList.parse(["sequence": Array(repeating: "a", count: 20)]).value)
        XCTAssertEqual(DesktopKeyList.parse(["sequence": ["a"], "gap_ms": 19]).failure, "gap_ms is between 20 and 500.")
        XCTAssertEqual(DesktopKeyList.parse(["sequence": ["a"], "gap_ms": 501]).failure, "gap_ms is between 20 and 500.")
        XCTAssertEqual(DesktopKeyList.parse(["sequence": []]).failure, "sequence needs at least one key.")
        XCTAssertEqual(DesktopKeyList.parse([:]).failure, "key needs a combo or a sequence.")
    }

    // S579
    func testASequenceIsNotAToggleAndIsNotRefusedAsARepeat() {
        var toggle = DesktopToggleGuard()
        var repeats = DesktopRepeatGuard()
        let call = DesktopToolCall(name: "key", args: ["sequence": ["p", "p", "p"]])
        XCTAssertNil(toggle.check(call, label: "", at: Date()))
        toggle.noteRan(call, label: "", at: Date())
        XCTAssertNil(toggle.check(call, label: "", at: Date()))
        XCTAssertNil(repeats.check(call))
        repeats.noteNoEffect(call)
        XCTAssertNil(repeats.check(call))
    }

    func testARiskyComboInsideASequenceStillAsksFirst() {
        let call = DesktopToolCall(name: "key", args: ["sequence": ["left", "cmd+return"]])
        XCTAssertNotNil(DesktopConfirmation.reason(for: call, label: "", secure: false))
        XCTAssertNil(DesktopConfirmation.reason(for: DesktopToolCall(name: "key", args: ["sequence": ["left", "space"]]), label: "", secure: false))
    }

    // S580
    func testTheFrameFactsHaveTheRegionFields() throws {
        let board = region(DesktopRect(x: 2210, y: 600, width: 100, height: 210), scale: 2)
        let facts = board.facts
        XCTAssertEqual(facts, DesktopRegionFacts(x: 2210, y: 600, width: 100, height: 210, sourceScale: 2, outputScale: 2, pixelWidth: 200, pixelHeight: 420))
        let json = String(decoding: try JSONEncoder().encode(facts), as: UTF8.self)
        for key in ["\"x\"", "\"y\"", "\"width\"", "\"height\"", "\"sourceScale\"", "\"outputScale\"", "\"pixelWidth\"", "\"pixelHeight\""] { XCTAssertTrue(json.contains(key), key) }
        XCTAssertEqual(board.logLine, "Working region 100×210 points at (2210, 600), native 2.0×")
        XCTAssertEqual(region(DesktopRect(x: 2210, y: 600, width: 269, height: 564)).logLine, "Working region 269×564 points at (2210, 600), native 1.0×")
    }

    // S582, S583
    func testThePromptAndTheToolsCarryTheRegionAndSequenceLines() throws {
        let prompt = DesktopAgentPrompt.system
        XCTAssertTrue(prompt.contains("- When what you act on is small in the picture (a game board, a canvas, small text), call screenshot with region and keep true once, and work from that region's picture; clear it with region null when you move on."))
        XCTAssertTrue(prompt.contains("- For a game: read the piece and the stack from the region picture, then send every key for that piece in one key call with sequence. If the game has a pause key you can see, you may pause while you think; un-pause before you act and before done."))
        let key = try XCTUnwrap(DesktopAgentTools.all.first { $0.name == "key" })
        let keyProps = try XCTUnwrap(key.schema["properties"] as? [String: Any])
        XCTAssertNotNil(keyProps["sequence"])
        XCTAssertNotNil(keyProps["gap_ms"])
        let shot = try XCTUnwrap(DesktopAgentTools.all.first { $0.name == "screenshot" })
        XCTAssertNotNil((shot.schema["properties"] as? [String: Any])?["keep"])
        let skill = BundledSkills.all.first { $0.name == "ironpet-desktop" }?.content ?? ""
        XCTAssertTrue(skill.contains("When what you act on is small in the picture, call screenshot with region and keep true"), skill)
        XCTAssertTrue(skill.contains("send every key for one piece in one key call with sequence"), skill)
    }

    // S584
    func testARegionStepAddsAtMostAboutEightHundredTokens() {
        let biggest = region(DesktopRect(x: 0, y: 0, width: 2000, height: 1000))
        let tokens = biggest.pixelSize.width * biggest.pixelSize.height / 750
        XCTAssertLessThanOrEqual(tokens, 800)
        XCTAssertEqual(DesktopWorkingRegion.estimatedTokens(width: 1024, height: 585), 585 * 1024 / 750)
    }
}

private extension Result where Failure == DesktopKeyList.Problem {
    var value: Success? { if case .success(let v) = self { return v }; return nil }
    var failure: String? { if case .failure(let p) = self { return p.message }; return nil }
}
