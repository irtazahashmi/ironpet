import IronPetKit
import UIKit
import XCTest

/// Find in chat on the phone: a search field that counts the matches, highlights them and steps through them.
class ChatFindUITests: XCTestCase {
    var server: MockIronPetServer!
    var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        server = MockIronPetServer()
        try server.start()
        app = XCUIApplication()
    }

    override func tearDown() { server.stop() }

    /// The chat the steps run on. A subclass sets `.phone`.
    var surface: ChatSurface { .mac }
    func bubbleID(_ id: String) -> String { surface == .phone ? PhoneChatFixture.uuid(id) : id }

    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func openChat() {
        if surface == .phone { app.launchPhoneSession(items: server.chat.items); return }
        app.launchArguments = ["--reset-credentials"]
        app.launch()
        app.enterPairingLink(server.pairingLink)
        app.tapPairAndCloseSummary()
        let tab = app.tabBars.buttons["Chat"]
        XCTAssertTrue(tab.appears(timeout: 20))
        tab.tap()
        XCTAssertTrue(app.textViews["chat-input"].appears(timeout: 20))
    }

    /// "refresh" appears in four messages and five places, with filler between them so the first and the last are not on one screen.
    private func fixture() {
        let now = Date()
        var items = [RemoteChatItem(id: "m-1", kind: "user", date: now, text: "How does the login refresh work?")]
        items.append(RemoteChatItem(id: "m-2", kind: "assistant", date: now, text: "The session stores a token, and **refresh** runs 60 s before it expires.\n\n- retry the refresh twice"))
        for n in 3...14 { items.append(RemoteChatItem(id: "m-\(n)", kind: n % 2 == 0 ? "assistant" : "user", date: now, text: "Filler message number \(n) about something else.")) }
        items.append(RemoteChatItem(id: "m-15", kind: "user", date: now, text: "And a Refresh failure?"))
        for n in 16...27 { items.append(RemoteChatItem(id: "m-\(n)", kind: n % 2 == 0 ? "assistant" : "user", date: now, text: "More filler message number \(n).")) }
        items.append(RemoteChatItem(id: "m-28", kind: "assistant", date: now, text: "It calls `refreshToken()` again."))
        server.chat.items = items
        server.chat.state = "done"
    }

    func testSearchingAWordInSeveralMessagesShowsTheCountAndStepsThroughThem() {
        fixture()
        openChat()
        XCTAssertTrue(app.staticTexts["bubble-\(bubbleID("m-28"))"].appears(timeout: 20) || app.otherElements["bubble-\(bubbleID("m-28"))"].appears(timeout: 5))
        attach("find-1-chat")

        XCTAssertTrue(app.buttons["chat-more-button"].appears(timeout: 20))
        app.buttons["chat-more-button"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        app.buttons["chat-find-button"].tap()
        let field = app.textFields["find-field"]
        XCTAssertTrue(field.appears(timeout: 10))
        field.typeText("refresh")
        let label = app.staticTexts["find-label"]
        XCTAssertTrue(label.appears(timeout: 10))
        // Five matches, case ignored: m-1, m-2 twice (the bold word and the list item), m-15 and `refreshToken` in m-28.
        expectLabel(label, "1 of 5")
        attach("find-2-first-match")

        app.buttons["find-next"].tap()
        expectLabel(label, "2 of 5")
        app.buttons["find-next"].tap()
        expectLabel(label, "3 of 5")
        attach("find-3-third-match")

        app.buttons["find-previous"].tap()
        expectLabel(label, "2 of 5")
        // Stepping back past the first wraps to the last, which sits at the end of the chat.
        for _ in 0..<2 { app.buttons["find-previous"].tap() }
        expectLabel(label, "5 of 5")
        XCTAssertTrue(app.otherElements["bubble-\(bubbleID("m-28"))"].appears(timeout: 5) || app.staticTexts["bubble-\(bubbleID("m-28"))"].exists, "the last match is on screen")
        attach("find-4-wrapped-to-last")

        field.clearAndType("zzzz")
        expectLabel(label, "No results")
        XCTAssertFalse(app.buttons["find-next"].isEnabled)
        attach("find-5-no-results")

        app.buttons["find-done"].tap()
        XCTAssertFalse(app.textFields["find-field"].exists)
    }

    /// 120 messages of which the chat reads the newest 50 first. "zebra" is only in m-30, which comes with the second page, about
    /// 40 rows above the end of the first one. Its row is not built when the search starts.
    func testAMatchFarAboveTheBuiltRowsIsScrolledToAndHighlighted() {
        let now = Date()
        server.chat.items = (1...120).map { n in
            RemoteChatItem(id: "m-\(n)", kind: n % 2 == 0 ? "assistant" : "user", date: now, text: n == 30 ? "The zebra crossed the road" : "Message \(n) of a long chat")
        }
        server.chat.state = "done"
        openChat()
        XCTAssertTrue(app.descendants(matching: .any)["bubble-\(bubbleID("m-120"))"].appears(timeout: 20))
        // Read the older page: drag down until its last message shows.
        let last = app.descendants(matching: .any)["bubble-\(bubbleID("m-70"))"]
        var drags = 0
        while !last.exists, drags < 40 {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75)), withVelocity: .slow, thenHoldForDuration: 0.4)
            drags += 1
        }
        XCTAssertTrue(last.appears(timeout: 10), "the older page is loaded")
        // The table lists the rows it has not built to the accessibility tree too, with an empty frame. A row that is built has a frame.
        let unbuilt = app.descendants(matching: .any)["bubble-\(bubbleID("m-30"))"]
        XCTAssertTrue(!unbuilt.exists || unbuilt.frame.isEmpty || !unbuilt.isHittable, "the row of m-30 is not built yet, at \(unbuilt.frame)")

        app.buttons["chat-more-button"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        app.buttons["chat-find-button"].tap()
        let field = app.textFields["find-field"]
        XCTAssertTrue(field.appears(timeout: 10))
        field.typeText("zebra")
        expectLabel(app.staticTexts["find-label"], "1 of 1")
        let match = app.descendants(matching: .any)["bubble-\(bubbleID("m-30"))"]
        XCTAssertTrue(match.becomesHittable(timeout: 10), "the list scrolled to the row of the match")
        XCTAssertTrue(app.windows.firstMatch.frame.contains(CGPoint(x: match.frame.midX, y: match.frame.midY)), "the match is on screen, at \(match.frame)")
        attach("find-far-match")
        // The current match has an orange background, which no other text in the chat has.
        let orange = orangePixels(in: app.screenshot().image, frame: match.frame)
        XCTAssertGreaterThan(orange, 200, "the current match is highlighted (orange pixels: \(orange))")
    }

    /// 120 messages of which the phone holds the newest 50. "zebra" is only in m-30, which the phone never read. The Mac counts it from
    /// its store, and stepping to it loads the page around it, scrolls the list to it and highlights it.
    func testAMatchInAMessageThePhoneNeverLoadedIsCountedFromTheMacAndScrolledTo() {
        let now = Date()
        server.chat.items = (1...120).map { n in
            RemoteChatItem(id: "m-\(n)", kind: n % 2 == 0 ? "assistant" : "user", date: now, text: n == 30 ? "The zebra crossed the road" : "Message \(n) of a long chat")
        }
        server.chat.state = "done"
        openChat()
        XCTAssertTrue(app.descendants(matching: .any)["bubble-\(bubbleID("m-120"))"].appears(timeout: 20))
        XCTAssertFalse(app.descendants(matching: .any)["bubble-\(bubbleID("m-30"))"].exists, "the phone holds only the newest page")

        app.buttons["chat-more-button"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        app.buttons["chat-find-button"].tap()
        let field = app.textFields["find-field"]
        XCTAssertTrue(field.appears(timeout: 10))
        field.typeText("zebra")
        // The count comes from the Mac's store, since the loaded messages hold no match.
        expectLabel(app.staticTexts["find-label"], "1 of 1")
        XCTAssertGreaterThanOrEqual(server.findReads, 1, "the Mac was asked to count")
        XCTAssertTrue(server.requests.contains { $0.path == "/v1/chat/around" }, "the page around the match was read")
        let match = app.descendants(matching: .any)["bubble-\(bubbleID("m-30"))"]
        XCTAssertTrue(match.appears(timeout: 15), "the list scrolled to the row of the match")
        XCTAssertTrue(app.windows.firstMatch.frame.contains(CGPoint(x: match.frame.midX, y: match.frame.midY)), "the match is on screen, at \(match.frame)")
        attach("find-unloaded-match")
        let orange = orangePixels(in: app.screenshot().image, frame: match.frame)
        XCTAssertGreaterThan(orange, 200, "the current match is highlighted (orange pixels: \(orange))")
    }

    /// How many pixels of the frame are the orange of the current match.
    private func orangePixels(in image: UIImage, frame: CGRect) -> Int {
        guard let cg = image.cgImage else { return 0 }
        let scale = CGFloat(cg.width) / app.windows.firstMatch.frame.width
        let rect = CGRect(x: frame.minX * scale, y: frame.minY * scale, width: frame.width * scale, height: frame.height * scale).integral.intersection(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        guard !rect.isEmpty, let cropped = cg.cropping(to: rect) else { return 0 }
        let width = cropped.width, height = cropped.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 0 }
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: width, height: height))
        var count = 0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let r = Int(pixels[index]), g = Int(pixels[index + 1]), b = Int(pixels[index + 2])
            if r > 220, (110...190).contains(g), b < 70 { count += 1 }
        }
        return count
    }

    private func expectLabel(_ label: XCUIElement, _ text: String, file: StaticString = #filePath, line: UInt = #line) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", text), object: label)
        XCTAssertEqual(XCTWaiter().wait(for: [expectation], timeout: 10), .completed, "label was \(label.label)", file: file, line: line)
    }
}

private extension XCUIElement {
    func clearAndType(_ text: String) {
        tap()
        let current = (value as? String) ?? ""
        typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count) + text)
    }
}
