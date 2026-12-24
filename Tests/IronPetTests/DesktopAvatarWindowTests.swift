import XCTest
@testable import IronPet
@testable import IronPetCore

/// The avatar window sits where `place` computed, also at the top of a display under the menu bar.
@MainActor
final class DesktopAvatarWindowTests: XCTestCase {
    private func makeAvatar() throws -> DesktopAvatarPanel {
        try XCTSkipIf(NSScreen.screens.isEmpty, "no display")
        let avatar = DesktopAvatarPanel(model: DesktopAvatarModel())
        addTeardownBlock { @MainActor in avatar.close() }
        return avatar
    }

    private func assertAtComputedOrigin(_ avatar: DesktopAvatarPanel, pet: CGRect, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        let expected = DesktopAvatarPanel.windowOrigin(for: avatar.spot(near: pet))
        XCTAssertEqual(avatar.windowFrame.origin.x, expected.x, accuracy: 0.5, message, file: file, line: line)
        XCTAssertEqual(avatar.windowFrame.origin.y, expected.y, accuracy: 0.5, message, file: file, line: line)
    }

    func testAFlameRestingUnderTheMenuBarKeepsItsComputedOrigin() throws {
        let avatar = try makeAvatar()
        let visible = try XCTUnwrap(NSScreen.screens.first).visibleFrame
        // The menu bar anchor: the pet's frame sits above the visible top, so the flame rests near the top edge.
        let pet = CGRect(x: visible.midX - 12, y: visible.maxY + 2, width: 24, height: 24)
        avatar.show(near: pet, popped: false)
        let expected = DesktopAvatarPanel.windowOrigin(for: avatar.spot(near: pet))
        // Without the override AppKit pulls the window down: its requested top is above the visible top.
        XCTAssertGreaterThan(expected.y + DesktopAvatarPose.windowSize.height, visible.maxY, "the window must want to reach past the visible top")
        assertAtComputedOrigin(avatar, pet: pet, "resting under the menu bar")
    }

    func testAFlameMovedToTheTopEdgeKeepsItsComputedOrigin() throws {
        let avatar = try makeAvatar()
        let visible = try XCTUnwrap(NSScreen.screens.first).visibleFrame
        let pet = CGRect(x: visible.midX, y: visible.midY, width: 120, height: 120)
        avatar.show(near: pet, popped: false)
        let top = DesktopAvatarPanel.clamped(CGPoint(x: visible.midX, y: visible.maxY + 50))
        avatar.moveFlame(to: top, near: pet, animated: false)
        assertAtComputedOrigin(avatar, pet: pet, "moved to the top edge")
    }

    func testAFlameBesideAMidDisplayPetKeepsItsComputedOrigin() throws {
        let avatar = try makeAvatar()
        let visible = try XCTUnwrap(NSScreen.screens.first).visibleFrame
        let pet = CGRect(x: visible.midX - 60, y: visible.midY - 60, width: 120, height: 120)
        avatar.show(near: pet, popped: false)
        assertAtComputedOrigin(avatar, pet: pet, "beside a mid-display pet")
    }
}
