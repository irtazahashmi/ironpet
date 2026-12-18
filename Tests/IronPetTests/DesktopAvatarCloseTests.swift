import XCTest
import IronPetCore
@testable import IronPet

@MainActor
final class DesktopAvatarCloseTests: XCTestCase {
    private let pet = CGRect(x: 500, y: 300, width: 120, height: 120)

    // S16
    func testTheCloseAreaIsTheRestingFrameGrownByEightPoints() {
        let area = DesktopAvatarPanel.closeArea(near: pet)
        let rest = DesktopAvatarPanel.restingPoint(near: pet)
        XCTAssertEqual(area, CGRect(x: rest.x - 28, y: rest.y - 28, width: 56, height: 56))
        XCTAssertEqual(area.size, CGSize(width: 56, height: 56))
        XCTAssertTrue(area.contains(CGPoint(x: rest.x, y: rest.y)))
        XCTAssertTrue(area.contains(CGPoint(x: area.minX, y: area.minY)))
        XCTAssertTrue(area.contains(CGPoint(x: area.maxX - 1, y: area.maxY - 1)))
    }

    func testAPointOnePointOutsideOrElsewhereInTheWindowIsOutside() {
        let area = DesktopAvatarPanel.closeArea(near: pet)
        XCTAssertFalse(area.contains(CGPoint(x: area.minX - 1, y: area.midY)))
        XCTAssertFalse(area.contains(CGPoint(x: area.maxX + 1, y: area.midY)))
        XCTAssertFalse(area.contains(CGPoint(x: area.midX, y: area.minY - 1)))
        XCTAssertFalse(area.contains(CGPoint(x: area.midX, y: area.maxY + 1)))
        // The window is 200 × 200 around the resting spot: its corners are far outside the area.
        let rest = DesktopAvatarPanel.restingPoint(near: pet)
        let size = DesktopAvatarPose.windowSize
        let window = CGRect(x: rest.x - DesktopAvatarPose.rest.x, y: rest.y - (size.height - DesktopAvatarPose.rest.y), width: size.width, height: size.height)
        for corner in [CGPoint(x: window.minX, y: window.minY), CGPoint(x: window.maxX - 1, y: window.minY),
                       CGPoint(x: window.minX, y: window.maxY - 1), CGPoint(x: window.maxX - 1, y: window.maxY - 1)] {
            XCTAssertFalse(area.contains(corner))
        }
    }

    // S17
    func testTheAvatarRestsInEveryLookWhileTheXShows() {
        let head = CGSize(width: 0, height: -60)
        for look in DesktopAvatarLook.allCases {
            XCTAssertEqual(DesktopAvatarPose.pose(look, t: 0.7, head: head, reduceMotion: false, hovered: true), DesktopAvatarPose.Pose(), "\(look)")
        }
    }

    func testThinkingStillOrbitsWithoutTheHover() {
        let head = CGSize(width: 0, height: -60)
        XCTAssertNotEqual(DesktopAvatarPose.pose(.thinking, t: 0.7, head: head, reduceMotion: false, hovered: false), DesktopAvatarPose.Pose())
        XCTAssertNotEqual(DesktopAvatarPose.pose(.thinking, t: 0.7, head: head, reduceMotion: false), DesktopAvatarPose.Pose())
    }

    func testTheModelStartsWithoutTheX() {
        let model = DesktopAvatarModel()
        XCTAssertFalse(model.closeHovered)
        var closed = 0
        model.onClose = { closed += 1 }
        model.onClose()
        XCTAssertEqual(closed, 1)
    }
}
