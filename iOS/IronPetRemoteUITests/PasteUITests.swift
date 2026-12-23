import IronPetKit
import UIKit
import XCTest

/// Pasting images into the chat and a Mac screenshot shown as a thumbnail, against the mock server. What the paste does to the draft and
/// the attachments, and the composer's buttons, are unit tests (`PasteTests`, `ComposerActionTests`).
final class PasteUITests: XCTestCase {
    var server: MockIronPetServer!
    var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        server = MockIronPetServer()
        try server.start()
        app = XCUIApplication()
        // The system asks before an app reads a clipboard another app wrote. Allow it if it shows.
        addUIInterruptionMonitor(withDescription: "Allow Paste") { alert in
            for label in ["Allow Paste", "Allow"] where alert.buttons[label].exists { alert.buttons[label].tap(); return true }
            return false
        }
    }

    override func tearDown() {
        UIPasteboard.general.items = []
        server.stop()
    }

    private func pair() {
        app.launchArguments = ["--reset-credentials"]
        app.launch()
        app.enterPairingLink(server.pairingLink)
        app.tapPairAndCloseSummary()
    }

    private func openChat() {
        let tab = app.tabBars.buttons["Chat"]
        XCTAssertTrue(tab.appears(timeout: 20))
        tab.tap()
        XCTAssertTrue(input.appears(timeout: 20))
    }

    private var input: XCUIElement { app.textViews["chat-input"] }
    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id] }

    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func copyImage(width: Int = 600, height: Int = 400) {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }())
        UIPasteboard.general.image = renderer.image { context in
            UIColor.systemTeal.setFill(); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            UIColor.systemOrange.setFill(); context.fill(CGRect(x: 40, y: 40, width: width / 2, height: height / 2))
        }
    }

    /// Long-press the field and tap Paste in the menu that follows.
    private func pasteFromMenu() {
        input.tap()
        input.press(forDuration: 1.2)
        let candidates = [app.menuItems["Paste"], app.buttons["Paste"]]
        let paste = candidates.first { $0.appears(timeout: 3) } ?? candidates[0]
        XCTAssertTrue(paste.appears(timeout: 5), "the Paste menu item shows when the clipboard holds an image")
        paste.tap()
        // The permission alert is not in the app's hierarchy, so a tap on the app lets the monitor see it.
        app.tap()
    }

    // S1
    func testLongPressPasteAddsAThumbnailAndKeepsTheDraft() {
        pair()
        openChat()
        input.tap()
        input.typeText("keep me")
        copyImage()
        pasteFromMenu()
        XCTAssertTrue(any("attachment-thumbnail-0").appears(timeout: 10))
        XCTAssertEqual(input.value as? String, "keep me")
        attach("pasted-thumbnail")
    }

    // S2
    func testKeyboardPasteAddsTheSameThumbnail() {
        pair()
        openChat()
        input.tap()
        // The simulator shares its clipboard with the Mac, so another app's copy can replace the picture between the copy and the
        // paste. Copy and paste again, up to three times, until the thumbnail shows.
        let thumbnail = any("attachment-thumbnail-0")
        var attempts = 0
        repeat {
            copyImage()
            input.typeKey("v", modifierFlags: .command)
            app.tap()
            attempts += 1
        } while !thumbnail.appears(timeout: 4) && attempts < 3
        XCTAssertTrue(thumbnail.exists, "the keyboard paste adds the thumbnail")
    }

    // S6, S12
    func testSendingAPastedImageUploadsItAndTheTranscriptShowsIt() {
        pair()
        openChat()
        copyImage()
        pasteFromMenu()
        XCTAssertTrue(any("attachment-thumbnail-0").appears(timeout: 10))
        input.tap()
        input.typeText("what is this")
        app.buttons["send-button"].tap()
        XCTAssertTrue(any("attachment-thumbnail-0").vanishes(timeout: 10), "the thumbnail leaves the composer on send")
        let sent = NSPredicate { _, _ in self.server.requests.contains { $0.path == "/v1/chat/current/messages" && ($0.json["upload_ids"] as? [String])?.count == 1 } }
        wait(for: [XCTNSPredicateExpectation(predicate: sent, object: nil)], timeout: 10)
        let upload = server.requests.first { $0.path == "/v1/uploads" }
        XCTAssertEqual(upload?.headers["content-type"], "image/jpeg")
        XCTAssertTrue(((upload?.headers["x-file-name"] ?? "").removingPercentEncoding ?? "").hasSuffix(".jpg"))
        let photo = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'photo-'")).firstMatch
        XCTAssertTrue(photo.appears(timeout: 10), "the transcript shows the image")
        XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'chip-'")).firstMatch.exists)
        attach("sent-image")
    }

    // Step 4 of #190: a Mac screenshot in the chat is a thumbnail on the phone, and a tap opens it full size.
    func testAMacScreenshotShowsAsAThumbnailAndOpensFullSize() {
        let name = "ab12cd34-Screen Shot.png"
        let size = CGSize(width: 1200, height: 800)
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        server.setChatImage(UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            UIColor.systemTeal.setFill(); context.fill(CGRect(origin: .zero, size: size))
        }, for: "shot-1")
        var snapshot = server.chat
        snapshot.items.append(RemoteChatItem(id: "shot-1", kind: "screenshot", fileName: name, isImage: true))
        server.chat = snapshot
        pair()
        openChat()
        let photo = any("photo-\(name)")
        XCTAssertTrue(photo.appears(timeout: 20), "the Mac's screenshot shows as a thumbnail")
        XCTAssertFalse(any("chip-\(name)").exists, "the chip is gone")
        attach("mac-screenshot-thumbnail")
        photo.tap()
        XCTAssertTrue(any("image-viewer-picture").appears(timeout: 10), "a tap opens the full image")
        attach("mac-screenshot-full")
        app.buttons["image-viewer-done"].firstMatch.tap()
        XCTAssertTrue(any("image-viewer-picture").vanishes(timeout: 10))
        XCTAssertEqual(server.count("GET /v1/chat/messages/shot-1/file"), 1, "one download serves the thumbnail and the full picture")
    }

}

/// The chat settings sheet lists the modes the agent advertises, as the Mac's picker does.
final class ChatModeUITests: XCTestCase {
    var server: MockIronPetServer!
    var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        server = MockIronPetServer()
        try server.start()
        app = XCUIApplication()
    }

    override func tearDown() { server.stop() }

    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testTheSettingsSheetListsTheAgentsModesAndPickingOneReachesTheMac() {
        server.chat.options.modes = [.init(id: "default", name: "Default", detail: "Asks before edits and commands"), .init(id: "acceptEdits", name: "Accept edits"),
                                     .init(id: "plan", name: "Plan"), .init(id: "bypassPermissions", name: "Bypass permissions")]
        server.chat.options.mode = "default"
        app.launchArguments = ["--reset-credentials"]
        app.launch()
        app.enterPairingLink(server.pairingLink)
        app.tapPairAndCloseSummary()
        let tab = app.tabBars.buttons["Chat"]
        XCTAssertTrue(tab.appears(timeout: 20))
        tab.tap()
        let more = app.buttons["chat-more-button"]
        XCTAssertTrue(more.appears(timeout: 20))
        more.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let settings = app.buttons["chat-settings-button"]
        XCTAssertTrue(settings.appears(timeout: 10))
        settings.tap()
        XCTAssertFalse(app.switches["settings-auto"].exists, "no invented auto toggle")
        // Four modes do not fit the half-height sheet, so open it to full height.
        let grabber = app.buttons["Sheet Grabber"]
        if grabber.appears(timeout: 5) { grabber.swipeUp() }
        let accept = app.buttons["settings-mode-acceptEdits"]
        XCTAssertTrue(accept.appears(timeout: 10), "the agent's own list")
        XCTAssertTrue(app.buttons["settings-mode-bypassPermissions"].exists)
        // SwiftUI repeats the identifier on the selected row, so find it by its label.
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Default'")).firstMatch.isSelected, "the mode in force is selected")
        attach("settings-modes")
        app.buttons["settings-mode-plan"].tap()
        let picked = NSPredicate { _, _ in self.server.requests.contains { $0.line == "PATCH /v1/chat/options" && $0.json["mode"] as? String == "plan" } }
        wait(for: [XCTNSPredicateExpectation(predicate: picked, object: nil)], timeout: 10)
        attach("settings-mode-plan")
    }
}

/// Attaching a photo from the library with the attach button, against the mock server. Needs a photo in the simulator's library. A failed
/// upload and what the retry sends are also a unit test (`PickedPhotoTests`).
final class AttachPhotoUITests: XCTestCase {
    var server: MockIronPetServer!
    var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        server = MockIronPetServer()
        try server.start()
        app = XCUIApplication()
        app.launchArguments = ["--reset-credentials"]
        app.launch()
        app.enterPairingLink(server.pairingLink)
        app.tapPairAndCloseSummary()
        let tab = app.tabBars.buttons["Chat"]
        XCTAssertTrue(tab.appears(timeout: 20))
        tab.tap()
        XCTAssertTrue(app.textViews["chat-input"].appears(timeout: 20))
    }

    override func tearDown() { server.stop() }

    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id] }

    /// Opens the picker from the attach menu, picks the first photo and confirms. Skips when the simulator's library is empty, as
    /// it is on a fresh CI runner; the unit tests cover the conversion and upload without the system picker.
    private func pickFirstPhoto() throws {
        // A tap at the button's centre. A plain `tap()` scrolls to the element first, which fails on some simulators.
        app.buttons["attach-button"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let photo = app.buttons["Photo"]
        XCTAssertTrue(photo.appears(timeout: 5), "the menu offers Photo")
        photo.tap()
        // The grid's cells are labelled "Photo, <date>". The first image in the sheet is the privacy banner's icon.
        let image = app.scrollViews.images.matching(NSPredicate(format: "label BEGINSWITH 'Photo'")).firstMatch
        guard image.appears(timeout: 15) else { throw XCTSkip("the simulator's photo library is empty") }
        // The cell exists as soon as the sheet starts to slide in. The picker runs out of process, so `isHittable` is never true and a
        // plain `tap()` fails on it. Wait for the cell's frame to stop moving, then tap its centre.
        var frame = image.frame
        for _ in 0..<20 {
            Thread.sleep(forTimeInterval: 0.25)
            let next = image.frame
            if next == frame { break }
            frame = next
        }
        image.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        // Stage 1, confirm. Depending on the picker's mode, the photo is added at once or after a tap on Add or Done. The button can take
        // longer than 2 s to show on a loaded simulator, and a fixed short wait skipped it, so the thumbnail never came. Poll for either
        // outcome, and tap the button only once: after a stall the first tap has registered even while the picker is still open.
        let thumbnail = any("attachment-thumbnail-0")
        let end = Date().addingTimeInterval(20)
        while Date() < end, !thumbnail.exists {
            if let button = ["Add", "Done"].map({ app.buttons[$0] }).first(where: { $0.exists }) { button.tap(); break }
            Thread.sleep(forTimeInterval: 0.25)
        }
        // Stage 2, the picker closes. The out-of-process picker can stall the simulator after Add: in one CI run an accessibility
        // query took 10.7 s and the sheet stayed open until about 11.5 s after the tap. 30 s covers that with margin.
        if !thumbnail.exists {
            XCTAssertTrue(image.vanishes(timeout: 30), "the photo picker closes after Add")
        }
        // Stage 3, the thumbnail. After the picker closed, the photo load, the JPEG conversion and the composer's insert animation took
        // about 6 s under that stall. 20 s covers it. A failed load shows in the chat error row, which is not a timeout.
        let loadError = any("chat-error")
        _ = pollUntil(timeout: 20) { thumbnail.exists || loadError.exists }
        if !thumbnail.exists, loadError.exists {
            XCTFail("the app could not load the photo: \(loadError.label)")
        }
        XCTAssertTrue(thumbnail.appears(timeout: 1), "the picked photo shows in the composer")
    }

    // S1
    func testAPickedPhotoUploadsAndTheMessageCarriesIt() throws {
        try pickFirstPhoto()
        // A failed upload first: the badge shows on the attachment, nothing is sent, and the composer keeps its height.
        server.uploadFails = true
        let input = app.textViews["chat-input"]
        let composerBefore = input.frame.height
        app.buttons["send-button"].tap()
        let retry = app.buttons["upload-retry"]
        XCTAssertTrue(retry.appears(timeout: 15), "the failed badge shows on the attachment")
        XCTAssertTrue(retry.label.hasPrefix("Retry upload"))
        XCTAssertFalse(any("upload-error").exists, "no text row in the composer")
        XCTAssertFalse(any("chat-error").exists, "no row above the transcript")
        XCTAssertEqual(input.frame.height, composerBefore, accuracy: 0.5, "the composer keeps its height")
        XCTAssertEqual(server.count("POST /v1/chat/current/messages"), 0)
        server.uploadFails = false
        retry.tap()
        let sent = NSPredicate { _, _ in self.server.requests.contains { $0.path == "/v1/chat/current/messages" && ($0.json["upload_ids"] as? [String])?.count == 1 } }
        wait(for: [XCTNSPredicateExpectation(predicate: sent, object: nil)], timeout: 15)
        XCTAssertEqual(server.requests.first { $0.path == "/v1/uploads" }?.headers["content-type"], "image/jpeg")
    }
}
