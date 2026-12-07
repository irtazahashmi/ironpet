import IronPetKit
import XCTest

/// A reply that streams on the Mac grows on the phone in many steps, not once at the end.
class ChatStreamingUITests: XCTestCase {
    var server: MockIronPetServer!
    var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        server = MockIronPetServer()
        try server.start()
        app = XCUIApplication()
    }

    override func tearDown() { server.stop() }

    private static let words = (1...30).map { "w\($0) " }.joined()

    /// The chat the steps run on. A subclass sets `.phone`, whose agent the launch arguments script.
    var surface: ChatSurface { .mac }

    private func openChat() {
        // The phone's own agent streams the 30 words, 300 ms apart, once a message is sent.
        if surface == .phone {
            app.launchPhoneSession(items: server.chat.items, extra: ["--preview-phone-reply", Self.words, "--preview-phone-word-delay", "300"])
            return
        }
        app.launchArguments = ["--reset-credentials"]
        app.launch()
        app.enterPairingLink(server.pairingLink)
        app.buttons["pair-button"].tap()
        let tab = app.tabBars.buttons["Chat"]
        XCTAssertTrue(tab.appears(timeout: 20))
        tab.tap()
        XCTAssertTrue(app.textViews["chat-input"].appears(timeout: 20))
    }

    /// Streams 30 words over 3 s and returns the distinct texts the bubble showed, sampled while it streams.
    private func streamedTexts() -> (seen: [String], final: String) {
        if surface == .phone { return streamedPhoneTexts() }
        var seen: [String] = []
        var full = ""
        let bubble = app.staticTexts.matching(identifier: "bubble-reply").firstMatch
        for n in 1...30 {
            let word = "w\(n) "
            full += word
            server.streamChunk(item: "reply", word)
            Thread.sleep(forTimeInterval: 0.1)
            if bubble.exists, !bubble.label.isEmpty, seen.last != bubble.label { seen.append(bubble.label) }
        }
        return (seen, full.trimmingCharacters(in: .whitespaces))
    }

    /// The same measure on a phone session: sends a message, then samples the reply bubble while the agent streams it.
    private func streamedPhoneTexts() -> (seen: [String], final: String) {
        let input = app.textViews["chat-input"]
        input.tap()
        input.typeText("Tell me a story")
        app.buttons["send-button"].tap()
        let bubble = app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH 'bubble-' AND label BEGINSWITH 'w1'")).firstMatch
        var seen: [String] = []
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            if bubble.exists, !bubble.label.isEmpty, seen.last != bubble.label { seen.append(bubble.label) }
            if seen.last?.contains("w30") == true { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return (seen, Self.words.trimmingCharacters(in: .whitespaces))
    }

    // S1
    func testAStreamedReplyGrowsInManySteps() {
        server.chat.items = [RemoteChatItem(id: "m-1", kind: "user", date: Date(), text: "Tell me a story")]
        openChat()
        let result = streamedTexts()
        if surface == .mac { server.finishTurn() }
        // How many texts a poll sees depends on how fast the runner answers accessibility queries, so the count is not fixed. A reply that
        // streams shows at least two texts shorter than the final one, and each text extends the one before it.
        let finalText = result.final
        let partial = result.seen.filter { $0.trimmingCharacters(in: .whitespaces) != finalText }
        XCTAssertGreaterThanOrEqual(partial.count, 2, "texts before the final one: \(partial.count) of \(result.seen.count)")
        for (earlier, later) in zip(result.seen, result.seen.dropFirst()) {
            XCTAssertTrue(later.hasPrefix(earlier), "the reply grew from '\(earlier)' to '\(later)'")
        }
        if surface == .mac { XCTAssertEqual(server.messageReads, 0, "the events carried the text") }
        let bubble = surface == .phone ? app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH 'bubble-' AND label BEGINSWITH 'w1'")).firstMatch
                                       : app.staticTexts.matching(identifier: "bubble-reply").firstMatch
        XCTAssertTrue(bubble.appears(timeout: 5))
        XCTAssertEqual(bubble.label.trimmingCharacters(in: .whitespaces), result.final)
    }
}
