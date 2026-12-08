import XCTest
@testable import IronPetKit

/// Photos on a user turn: how each provider's request carries them, how the loop limits them, and how the store keeps them.
final class AgentImageTests: XCTestCase {
    private let photo = AgentImage(mediaType: "image/jpeg", data: Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01, 0x02]))

    private func body(_ request: AgentHTTPRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
    }

    // MARK: S2, Anthropic

    func testAnAnthropicTurnWithAPhotoCarriesAnImageBlockBeforeTheText() throws {
        let request = try AnthropicAdapter().request(system: "s", turns: [.user("What is this?", images: [photo])], tools: [],
                                                    config: AgentConfig(provider: .anthropic), apiKey: "k")
        let messages = try XCTUnwrap(try body(request)["messages"] as? [[String: Any]])
        let content = try XCTUnwrap(messages.first?["content"] as? [[String: Any]])
        XCTAssertEqual(content.map { $0["type"] as? String }, ["image", "text"])
        let source = try XCTUnwrap(content[0]["source"] as? [String: Any])
        XCTAssertEqual(source["type"] as? String, "base64")
        XCTAssertEqual(source["media_type"] as? String, "image/jpeg")
        XCTAssertEqual(source["data"] as? String, photo.data.base64EncodedString())
        XCTAssertEqual(content[1]["text"] as? String, "What is this?")
    }

    func testAnAnthropicTurnWithoutAPhotoIsOneTextBlockAsBefore() throws {
        let request = try AnthropicAdapter().request(system: "s", turns: [.user("hi")], tools: [], config: AgentConfig(provider: .anthropic), apiKey: "k")
        let content = try XCTUnwrap((try body(request)["messages"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])
        XCTAssertEqual(content.count, 1)
        XCTAssertEqual(content[0]["type"] as? String, "text")
    }

    // MARK: S3, OpenAI

    func testAnOpenAITurnWithAPhotoCarriesAnInputImagePartWithTheText() throws {
        let request = try OpenAIAdapter().request(system: "s", turns: [.user("What is this?", images: [photo])], tools: [],
                                                 config: AgentConfig(provider: .openai), apiKey: "k")
        let input = try XCTUnwrap(try body(request)["input"] as? [[String: Any]])
        let parts = try XCTUnwrap(input.first?["content"] as? [[String: Any]])
        XCTAssertEqual(parts.map { $0["type"] as? String }, ["input_text", "input_image"])
        XCTAssertEqual(parts[0]["text"] as? String, "What is this?")
        XCTAssertEqual(parts[1]["image_url"] as? String, "data:image/jpeg;base64," + photo.data.base64EncodedString())
    }

    func testAnOpenAITurnWithoutAPhotoKeepsItsTextContent() throws {
        let request = try OpenAIAdapter().request(system: "s", turns: [.user("hi")], tools: [], config: AgentConfig(provider: .openai), apiKey: "k")
        let input = try XCTUnwrap(try body(request)["input"] as? [[String: Any]])
        XCTAssertEqual(input.first?["content"] as? String, "hi")
    }

    func testACompatibleEndpointGetsTheImageAsAnImageURLPart() throws {
        let config = AgentConfig(provider: .compatible, model: "m", baseURL: URL(string: "https://example.com/v1"))
        let request = try ChatCompletionsAdapter().request(system: "s", turns: [.user("What is this?", images: [photo])], tools: [], config: config, apiKey: "k")
        let messages = try XCTUnwrap(try body(request)["messages"] as? [[String: Any]])
        let parts = try XCTUnwrap(messages.last?["content"] as? [[String: Any]])
        XCTAssertEqual(parts.map { $0["type"] as? String }, ["text", "image_url"])
        XCTAssertEqual((parts[1]["image_url"] as? [String: Any])?["url"] as? String, photo.dataURL)
    }

    // MARK: S1, the turn the loop sends

    func testTheLoopSendsThePhotoWithTheTextAndReturnsTheTurnWithIt() async throws {
        let transport = ScriptedTransport([AgentFixtures.anthropicText])
        let loop = AgentLoop(transport: transport, keys: FixedKey(key: "sk"), tools: [], system: "s")
        let added = try await loop.run("What is this?", images: [photo], history: [], config: AgentConfig(provider: .anthropic))
        XCTAssertEqual(added.first, .user("What is this?", images: [photo]))
        let content = try XCTUnwrap((try transport.body(0)["messages"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])
        XCTAssertEqual(content.map { $0["type"] as? String }, ["image", "text"])
    }

    func testOnlyTheNewestPhotosAreSentAgainWithALongHistory() {
        let turns: [AgentTurn] = (0..<5).map { .user("t\($0)", images: [photo, photo]) }
        let kept = turns.keepingNewestImages(3)
        XCTAssertEqual(kept.map { turn -> Int in if case .user(_, let images) = turn { return images.count } else { return -1 } }, [0, 0, 0, 1, 2])
        XCTAssertEqual(kept.map { turn -> String in if case .user(let text, _) = turn { return text } else { return "" } }, ["t0", "t1", "t2", "t3", "t4"], "the text stays")
    }

    // MARK: S5, storage

    private func store() -> (LocalChatStore, URL) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("photos-\(UUID().uuidString)")
        return (LocalChatStore(database: StandaloneDatabase(directory: url)), url)
    }

    func testAConversationWithAPhotoLoadsAfterARestartAndItsNextTurnCarriesThePhoto() throws {
        let (first, url) = store()
        defer { try? FileManager.default.removeItem(at: url) }
        let line = StoredChatMessage(role: .user, text: "What is this?", photos: [photo])
        first.save(StoredConversation(messages: [line, .init(role: .assistant, text: "A cat.")]))

        let reopened = LocalChatStore(database: StandaloneDatabase(directory: url))
        let conversation = try XCTUnwrap(reopened.current())
        XCTAssertEqual(conversation.messages.first?.photoCount, 1, "listing the chat does not load the bytes")
        XCTAssertEqual(conversation.messages.first?.photos, [])
        XCTAssertEqual(reopened.photos(of: line.id), [photo])
        XCTAssertEqual(reopened.turns(of: conversation), [.user("What is this?", images: [photo]), .assistant(text: "A cat.", calls: [])])
        XCTAssertEqual(conversation.turns.first, .user("What is this?"), "the plain turns stay text only")
    }

    func testAStoredConversationWithoutPhotosStillLoadsAndSavesAgain() throws {
        let (first, url) = store()
        defer { try? FileManager.default.removeItem(at: url) }
        var conversation = StoredConversation(messages: [.init(role: .user, text: "plain")])
        first.save(conversation)
        let loaded = try XCTUnwrap(LocalChatStore(database: StandaloneDatabase(directory: url)).current())
        XCTAssertEqual(loaded.messages.first?.photoCount, 0)
        conversation.messages.append(.init(role: .assistant, text: "ok"))
        first.save(conversation)
        XCTAssertEqual(first.current()?.messages.count, 2)
    }

    func testSavingALineAgainWithoutItsPhotosKeepsThem() throws {
        let (store, url) = store()
        defer { try? FileManager.default.removeItem(at: url) }
        let line = StoredChatMessage(role: .user, text: "look", photos: [photo])
        store.save(StoredConversation(id: "c1", messages: [line]))
        var reopened = try XCTUnwrap(store.conversation(id: "c1"))
        reopened.messages.append(.init(role: .assistant, text: "seen"))
        store.save(reopened)
        XCTAssertEqual(store.photos(of: line.id), [photo])
    }

    func testDeletingTheConversationDeletesItsPhotos() {
        let (store, url) = store()
        defer { try? FileManager.default.removeItem(at: url) }
        let line = StoredChatMessage(role: .user, text: "look", photos: [photo])
        store.save(StoredConversation(id: "c1", messages: [line]))
        store.delete(id: "c1")
        XCTAssertEqual(store.photos(of: line.id), [])
    }

    func testAStoredLineFromBeforePhotosDecodesWithNoPhotos() throws {
        let json = #"{"id":"a","role":"user","text":"hello"}"#
        let line = try JSONDecoder().decode(StoredChatMessage.self, from: Data(json.utf8))
        XCTAssertEqual(line.photoCount, 0)
        XCTAssertTrue(line.photos.isEmpty)
    }

    func testAnAgentImageSurvivesEncodingAndDecoding() throws {
        let decoded = try JSONDecoder().decode(AgentImage.self, from: JSONEncoder().encode(photo))
        XCTAssertEqual(decoded, photo)
    }
}
