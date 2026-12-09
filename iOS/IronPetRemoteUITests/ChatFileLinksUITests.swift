import AVFoundation
import IronPetKit
import UIKit
import XCTest

/// File paths in a reply are links. A tap asks the Mac for the file: its text if the path is inside the chat's folder, the Mac's reason if not.
final class ChatFileLinksUITests: XCTestCase {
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

    /// Taps the path a reply starts with.
    private func tapPath(in message: String, _ path: String) {
        let link = app.links[path]
        if link.appears(timeout: 3) {
            link.tap()
            return
        }
        let bubble = app.staticTexts["bubble-\(message)"]
        XCTAssertTrue(bubble.appears(timeout: 20), "no message \(message): \(app.debugDescription)")
        bubble.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.25)).tap()
    }

    /// `video` adds the two video replies. They stay out of the other tests, because more messages scroll the first ones off the screen.
    private func openChat(video: Bool = false) {
        // One path at the start of each reply. Some simulator runtimes do not expose a link inside a Text as an element, so a test taps
        // the start of the message when `app.links` has nothing, and that is where the path is.
        server.chat.items = [
            RemoteChatItem(id: "m-1", kind: "user", date: Date(), text: "where does the login test fail?"),
            RemoteChatItem(id: "m-2", kind: "assistant", date: Date(), text: "/Users/dev/demo-app/src/auth/login.ts:42 is where it fails."),
            RemoteChatItem(id: "m-3", kind: "assistant", date: Date(), text: "/etc/hosts holds the settings."),
            RemoteChatItem(id: "m-4", kind: "assistant", date: Date(), text: "/Users/dev/demo-app/docs/diagram.png is the chart."),
            RemoteChatItem(id: "m-5", kind: "assistant", date: Date(), text: "/Users/dev/demo-app/blob.bin is the archive."),
            RemoteChatItem(id: "m-6", kind: "assistant", date: Date(), text: "/Users/dev/demo-app/docs/guide.pdf is the guide."),
            RemoteChatItem(id: "m-7", kind: "assistant", date: Date(), text: "/Users/dev/demo-app/README.md is the readme."),
        ]
        if video {
            server.chat.items += [
                RemoteChatItem(id: "m-8", kind: "assistant", date: Date(), text: "/Users/dev/demo-app/demo.mp4 is the recording."),
                RemoteChatItem(id: "m-9", kind: "assistant", date: Date(), text: "/Users/dev/demo-app/broken.mp4 is the other one."),
            ]
        }
        server.chat.state = "done"
        let size = CGSize(width: 240, height: 120)
        let png = UIGraphicsImageRenderer(size: size).pngData { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor.white.setFill()
            context.fill(CGRect(x: 20, y: 20, width: 80, height: 80))
        }
        server.setFilePreview(png, path: "/Users/dev/demo-app/docs/diagram.png", contentType: "image/png")
        server.setFilePreview(Data([0x50, 0x4B, 0, 3]), path: "/Users/dev/demo-app/blob.bin", contentType: "application/octet-stream")
        server.setFilePreview(Data("export function login(user: string) {\n  return refreshToken(user)\n}\n".utf8), path: "/Users/dev/demo-app/src/auth/login.ts")
        let pdf = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792)).pdfData { context in
            for page in 1...3 {
                context.beginPage()
                ("Guide page \(page)" as NSString).draw(at: CGPoint(x: 72, y: 72), withAttributes: [.font: UIFont.systemFont(ofSize: 32)])
            }
        }
        server.setFilePreview(pdf, path: "/Users/dev/demo-app/docs/guide.pdf", contentType: "application/pdf")
        server.setFilePreview(Data("# Readme title\n\n- first item\n- second item\n\nSee [the site](https://example.com).\n\n```swift\nlet x = 1\n```\n".utf8), path: "/Users/dev/demo-app/README.md")
        if let clip = try? Self.makeMP4(seconds: 3) { server.setFilePreview(clip, path: "/Users/dev/demo-app/demo.mp4", contentType: "video/mp4") }
        // Bytes that are not a video: the Mac sends them as one, and the player fails to open them.
        server.setFilePreview(Data(repeating: 7, count: 4096), path: "/Users/dev/demo-app/broken.mp4", contentType: "video/mp4")
        app.launchArguments = ["--reset-credentials"]
        app.launch()
        app.enterPairingLink(server.pairingLink)
        app.buttons["pair-button"].tap()
        let tab = app.tabBars.buttons["Chat"]
        XCTAssertTrue(tab.appears(timeout: 20))
        tab.tap()
        XCTAssertTrue(app.textViews["chat-input"].appears(timeout: 20))
    }

    func testTappingAPathInAReplyShowsTheFileFromTheMac() {
        openChat()
        XCTAssertTrue(app.staticTexts["bubble-m-5"].appears(timeout: 20))
        attach("file-1-reply-with-links")
        tapPath(in: "m-2", "/Users/dev/demo-app/src/auth/login.ts:42")
        let text = app.staticTexts["file-preview-text"]
        XCTAssertTrue(text.appears(timeout: 10))
        XCTAssertTrue(text.label.contains("refreshToken(user)"), text.label)
        XCTAssertEqual(app.staticTexts["file-preview-path"].label, "/Users/dev/demo-app/src/auth/login.ts")
        XCTAssertEqual(server.previewRequests, ["/Users/dev/demo-app/src/auth/login.ts"], "the line number is not part of the path")
        attach("file-2-preview")
        app.buttons["file-preview-done"].tap()
        XCTAssertFalse(text.appears(timeout: 2))
    }

    func testAPathOutsideTheMacsFolderIsRefusedWithAClearMessage() {
        openChat()
        tapPath(in: "m-3", "/etc/hosts")
        let error = app.staticTexts["file-preview-error"]
        XCTAssertTrue(error.appears(timeout: 10))
        XCTAssertEqual(error.label, "The Mac only previews files inside the folders its chat works in")
        XCTAssertFalse(app.staticTexts["file-preview-text"].exists)
        attach("file-3-refused")
        app.buttons["file-preview-done"].tap()
    }

    func testTappingAnImagePathShowsTheImageAndABinaryFileSaysItIsNotShown() {
        openChat()
        tapPath(in: "m-4", "/Users/dev/demo-app/docs/diagram.png")
        XCTAssertTrue(app.images["file-preview-image"].appears(timeout: 10))
        XCTAssertFalse(app.staticTexts["file-preview-text"].exists)
        attach("file-4-image-preview")
        app.buttons["file-preview-done"].tap()

        tapPath(in: "m-5", "/Users/dev/demo-app/blob.bin")
        let error = app.staticTexts["file-preview-error"]
        XCTAssertTrue(error.appears(timeout: 10))
        XCTAssertEqual(error.label, "The phone previews text files, images, PDFs and videos (mp4, mov and m4v) only.")
        app.buttons["file-preview-done"].tap()
    }

    /// A small H.264 clip of a colour that changes each frame, so the player has something to show.
    private static func makeMP4(seconds: Int) throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("clip-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB, kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 180])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<(seconds * 10) {
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.01) }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_32ARGB, nil, &buffer)
            guard let buffer else { continue }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                let shade = UInt8((frame * 8) % 256)
                memset(base, Int32(shade), CVPixelBufferGetBytesPerRow(buffer) * 180)
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 10))
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        return try Data(contentsOf: url)
    }

    func testAVideoPlaysInTheSheetAndItsSharePreviewIsThere() {
        openChat(video: true)
        XCTAssertTrue(app.staticTexts["bubble-m-9"].appears(timeout: 20))
        tapPath(in: "m-8", "/Users/dev/demo-app/demo.mp4")
        XCTAssertTrue(app.otherElements["file-preview-video"].appears(timeout: 15))
        XCTAssertTrue(app.buttons["file-preview-share"].appears(timeout: 5), "Share stays in the toolbar for a video")
        XCTAssertFalse(app.staticTexts["file-preview-error"].exists)
        Thread.sleep(forTimeInterval: 2)
        attach("file-8-video")
        app.buttons["file-preview-done"].tap()
    }

    func testAVideoThePlayerCannotOpenSaysSoInTheSheet() {
        openChat(video: true)
        XCTAssertTrue(app.staticTexts["bubble-m-9"].appears(timeout: 20))
        tapPath(in: "m-9", "/Users/dev/demo-app/broken.mp4")
        let error = app.staticTexts["file-preview-error"]
        XCTAssertTrue(error.appears(timeout: 20))
        XCTAssertTrue(error.label.contains("video"), error.label)
        attach("file-9-video-error")
        app.buttons["file-preview-done"].tap()
    }

    func testAPDFShowsInAZoomablePageViewWithAShareButton() {
        openChat()
        XCTAssertTrue(app.staticTexts["bubble-m-7"].appears(timeout: 20))
        tapPath(in: "m-6", "/Users/dev/demo-app/docs/guide.pdf")
        XCTAssertTrue(app.otherElements["file-preview-pdf"].appears(timeout: 10))
        XCTAssertTrue(app.buttons["file-preview-share"].appears(timeout: 5))
        attach("file-5-pdf")
        app.buttons["file-preview-share"].tap()
        XCTAssertTrue(app.buttons["Save to Files"].appears(timeout: 10) || app.staticTexts["guide.pdf"].appears(timeout: 5), "the share sheet names the file")
        attach("file-6-pdf-share-sheet")
    }

    func testMarkdownRendersAndTheToggleShowsTheSourceAndBack() {
        openChat()
        XCTAssertTrue(app.staticTexts["bubble-m-7"].appears(timeout: 20))
        tapPath(in: "m-7", "/Users/dev/demo-app/README.md")
        XCTAssertTrue(app.otherElements["file-preview-markdown"].appears(timeout: 10) || app.staticTexts["Readme title"].appears(timeout: 5))
        XCTAssertFalse(app.staticTexts["file-preview-text"].exists)
        attach("file-7-markdown-rendered")
        let toggle = app.buttons["file-preview-source-toggle"]
        XCTAssertTrue(toggle.appears(timeout: 5))
        toggle.tap()
        let source = app.staticTexts["file-preview-text"]
        XCTAssertTrue(source.appears(timeout: 5))
        XCTAssertTrue(source.label.contains("# Readme title"), source.label)
        attach("file-8-markdown-source")
        toggle.tap()
        XCTAssertTrue(app.staticTexts["Readme title"].appears(timeout: 5))
    }
}
