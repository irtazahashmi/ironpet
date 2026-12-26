import AppKit
import Combine
import XCTest
@testable import IronPet
@testable import IronPetCore

@MainActor
final class MenuBarIconTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeAtlas() throws -> Atlas {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1536, pixelsHigh: 2704, bitsPerSample: 8,
                                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                 bytesPerRow: 0, bitsPerPixel: 0))
        // Fill a centered shape in the (0, 0) idle cell so opaqueBounds finds a non-empty silhouette.
        for y in 40..<168 {
            for x in 40..<152 {
                rep.setColor(NSColor(deviceRed: 0.2, green: 0.6, blue: 0.9, alpha: 1), atX: x, y: y)
            }
        }
        let url = root.appendingPathComponent("pet.png")
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
        return try XCTUnwrap(Atlas.load(url))
    }

    func testRenderProducesTemplateImageAtMenuBarPointSize() throws {
        let atlas = try makeAtlas()
        let idle = MenuBarIcon.render(atlas, activity: .idle)
        XCTAssertNotNil(idle)
        XCTAssertEqual(idle?.isTemplate, true)
        XCTAssertEqual(idle?.size, NSSize(width: MenuBarIcon.pointSize, height: MenuBarIcon.pointSize))

        let working = MenuBarIcon.render(atlas, activity: .working)
        XCTAssertNotNil(working)
        XCTAssertEqual(working?.isTemplate, true)
        XCTAssertEqual(working?.size, NSSize(width: MenuBarIcon.pointSize, height: MenuBarIcon.pointSize))
    }

    func testIndicatorDotChangesRenderedPixelsForActiveStates() throws {
        let atlas = try makeAtlas()
        let idle = try XCTUnwrap(MenuBarIcon.render(atlas, activity: .idle)?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let attention = try XCTUnwrap(MenuBarIcon.render(atlas, activity: .needsAttention)?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertNotEqual(alphaBytes(of: idle), alphaBytes(of: attention))
    }

    private func alphaBytes(of image: CGImage) -> [UInt8] {
        let width = image.width, height = image.height
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(data: &buffer, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return stride(from: 3, to: buffer.count, by: 4).map { buffer[$0] }
    }
}

@MainActor
final class MenuBarPetNameTests: XCTestCase {
    func testInitialStateTakesTheNameFromTheConfig() {
        let saved = ConfigStore.shared.config
        defer { ConfigStore.shared.usePreview(saved) }
        var config = saved
        config.pet.name = "Mochi"
        ConfigStore.shared.usePreview(config)
        XCTAssertEqual(MenuBarController().currentState.petName, "Mochi")
        XCTAssertEqual(MenuBarController(petName: "Bunny").currentState.petName, "Bunny")
    }
}

@MainActor
final class PetCopyTests: XCTestCase {
    private var saved: Config!

    override func setUp() {
        saved = ConfigStore.shared.config
        var config = saved!
        config.pet.name = "Mochi"
        ConfigStore.shared.usePreview(config)
    }

    override func tearDown() { ConfigStore.shared.usePreview(saved) }

    /// S2: a chat with the second pet names it, while texts about the app name the main pet.
    func testChatTextsNameThatChatsPetAndAppTextsNameTheMainPet() {
        let main = SettingsAPI.live.config.pet.name
        XCTAssertEqual(main, "Mochi")
        let chat = PetCopy.chatName(agentName: "Bunny", mainName: main)
        XCTAssertEqual(PetCopy.memoryFolderTooltip(chat), "Open the notes Bunny keeps about you and your projects")
        XCTAssertEqual(PetCopy.projectPickerNote(chat), "Bunny runs the agent in that folder")
        XCTAssertEqual(PetCopy.chatName(agentName: nil, mainName: main), "Mochi")
        XCTAssertTrue(PetCopy.memoryEmpty(main).hasPrefix("Mochi writes a page"))
        XCTAssertTrue(PetCopy.notificationsEmpty(main).contains("Mochi"))
    }

    /// S1 and S6: every text names the pet it is given, and `SettingsAPI.live` announces a rename, which is what makes the
    /// observing views redraw without a restart.
    func testRenameIsAnnouncedAndTheTextsFollowIt() {
        var announced = 0
        let token = SettingsAPI.live.objectWillChange.sink { announced += 1 }
        defer { token.cancel() }
        var renamed = ConfigStore.shared.config
        renamed.pet.name = "Pip" // usePreview keeps the test from saving config.json
        ConfigStore.shared.usePreview(renamed)
        XCTAssertGreaterThan(announced, 0)
        let name = SettingsAPI.live.config.pet.name
        XCTAssertEqual(name, "Pip")
        let texts = [PetCopy.timelineEmpty(name), PetCopy.notificationsEmpty(name), PetCopy.memoryEmpty(name), PetCopy.memoryTypeEmpty(name),
                     PetCopy.aboutYouHint(name), PetCopy.forgetValueHelp("x", name), PetCopy.callRecordingFooter(name),
                     PetCopy.calendarNotesFooter(name), PetCopy.memoryFolderTooltip(name), PetCopy.projectPickerNote(name)]
        for text in texts {
            XCTAssertTrue(text.contains("Pip"), text)
            XCTAssertFalse(text.contains("Ghost"), text)
        }
    }
}
