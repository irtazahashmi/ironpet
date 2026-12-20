import XCTest
@testable import IronPetCore

/// The tiles and the working region in the request bodies of both providers (part AZ, S593).
final class DesktopTilesProviderTests: XCTestCase {
    private func picture(_ byte: UInt8, _ width: Int = 100, _ height: Int = 100) -> DesktopPicture {
        DesktopPicture(data: Data([byte]), mediaType: "image/jpeg", width: width, height: height)
    }

    private func screen(tiled: Bool) -> DesktopScreenBlock {
        var block = DesktopScreenBlock(text: "Screen:\nA", picture: picture(1, 300, 100))
        if tiled { block.tiles = [picture(2), picture(3)] }
        block.region = picture(4)
        return block
    }

    private func anthropic() -> AnthropicDesktopProvider {
        AnthropicDesktopProvider(model: "claude-sonnet-5-5", key: { "k" }, transport: FakeTransport())
    }

    private func decoded(_ body: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    private func imageBytes(_ block: [String: Any]) -> UInt8? {
        guard let source = block["source"] as? [String: Any], let text = source["data"] as? String, let data = Data(base64Encoded: text) else { return nil }
        return data.first
    }

    func testAnthropicSendsTheTilesInOrderThenTheRegionAndAsksTheServerToRefuseAnOversizedImage() throws {
        let body = try anthropic().body(history: [.user("go")], screen: screen(tiled: true), system: "s", tools: [])
        let messages = try XCTUnwrap(try decoded(body)["messages"] as? [[String: Any]])
        let blocks = try XCTUnwrap(messages[0]["content"] as? [[String: Any]])
        let images = blocks.filter { $0["type"] as? String == "image" }
        XCTAssertEqual(images.compactMap(imageBytes), [2, 3, 4], "the two tiles, then the region; never the whole picture")
        for image in images {
            let transformations = try XCTUnwrap(image["transformations"] as? [String: Any])
            XCTAssertEqual(transformations["oversized_image"] as? String, "error")
        }
    }

    func testAnthropicSendsOnePictureThenTheRegionInSingleMode() throws {
        let body = try anthropic().body(history: [.user("go")], screen: screen(tiled: false), system: "s", tools: [])
        let messages = try XCTUnwrap(try decoded(body)["messages"] as? [[String: Any]])
        let images = try XCTUnwrap(messages[0]["content"] as? [[String: Any]]).filter { $0["type"] as? String == "image" }
        XCTAssertEqual(images.compactMap(imageBytes), [1, 4])
    }

    func testThePrefixUpToTheSecondBreakpointIsTheSameInSingleAndTilesMode() throws {
        let call = DesktopToolCall(id: "a", name: "press", args: ["id": 4])
        let history: [DesktopMessage] = [.user("go"), .assistant(text: "", calls: [call]),
                                         .results([.init(call: call, outcome: DesktopToolResult(text: "ok"))], note: "")]
        func prefix(_ screen: DesktopScreenBlock) throws -> Data {
            let body = try anthropic().body(history: history, screen: screen, system: "s", tools: [])
            var messages = try XCTUnwrap(try decoded(body)["messages"] as? [[String: Any]])
            // Everything before the screen blocks: the stored history and the tool results, with their cache marks.
            var last = messages.removeLast()
            let blocks = try XCTUnwrap(last["content"] as? [[String: Any]])
            last["content"] = blocks.filter { $0["type"] as? String == "tool_result" }
            messages.append(last)
            return try JSONSerialization.data(withJSONObject: messages, options: [.sortedKeys])
        }
        XCTAssertEqual(try prefix(screen(tiled: false)), try prefix(screen(tiled: true)))
    }

    func testOpenAISendsTheTilesInOrderThenTheRegion() throws {
        let provider = OpenAIDesktopProvider(model: "gpt-test", key: { "k" }, transport: FakeTransport())
        let message = OpenAIDesktopProvider.screenMessage(screen(tiled: true))
        let content = try XCTUnwrap(message["content"] as? [[String: Any]])
        let images = content.filter { $0["type"] as? String == "input_image" }
        XCTAssertEqual(images.count, 3)
        let bytes = images.compactMap { image -> UInt8? in
            guard let url = image["image_url"] as? String, let comma = url.firstIndex(of: ","),
                  let data = Data(base64Encoded: String(url[url.index(after: comma)...])) else { return nil }
            return data.first
        }
        XCTAssertEqual(bytes, [2, 3, 4])
        XCTAssertEqual(provider.imageLimit, DesktopImageLimits.openAI)
    }

    func testEachProviderNamesItsOwnTableEntry() {
        XCTAssertEqual(anthropic().imageLimit, DesktopImageLimits.claudeHigh)
        XCTAssertEqual(AnthropicDesktopProvider(model: "claude-haiku-4-5", key: { "k" }, transport: FakeTransport()).imageLimit, DesktopImageLimits.claudeStandard)
        XCTAssertEqual(CodexDesktopProvider.pictures(of: screen(tiled: true)).map(\.data.first), [2, 3, 4])
    }
}
