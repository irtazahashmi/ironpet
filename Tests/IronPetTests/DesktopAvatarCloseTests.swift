import XCTest
import IronPetCore
@testable import IronPet

@MainActor
final class DesktopAvatarCloseTests: XCTestCase {
    private let pet = CGRect(x: 500, y: 300, width: 120, height: 120)

    // S16
    func testTheCloseAreaIsTheRestingFrameGrownByEightPoints() {
        let spot = DesktopHelperPlacement.place(pet: DesktopRect(x: 500, y: 300, width: 120, height: 120), screens: [], current: .right)
        let resting = CGRect(x: spot.frame.x, y: spot.frame.y, width: spot.frame.width, height: spot.frame.height)
        let area = DesktopAvatarPanel.closeArea(of: resting)
        let rest = DesktopAvatarPanel.restingPoint(of: spot)
        XCTAssertEqual(area, CGRect(x: rest.x - 28, y: rest.y - 28, width: 56, height: 56))
        XCTAssertEqual(area.size, CGSize(width: 56, height: 56))
        XCTAssertTrue(area.contains(CGPoint(x: rest.x, y: rest.y)))
        XCTAssertTrue(area.contains(CGPoint(x: area.minX, y: area.minY)))
        XCTAssertTrue(area.contains(CGPoint(x: area.maxX - 1, y: area.maxY - 1)))
    }

    func testAPointOnePointOutsideOrElsewhereInTheWindowIsOutside() {
        let spot = DesktopHelperPlacement.place(pet: DesktopRect(x: 500, y: 300, width: 120, height: 120), screens: [], current: .right)
        let area = DesktopAvatarPanel.closeArea(of: CGRect(x: spot.frame.x, y: spot.frame.y, width: spot.frame.width, height: spot.frame.height))
        XCTAssertFalse(area.contains(CGPoint(x: area.minX - 1, y: area.midY)))
        XCTAssertFalse(area.contains(CGPoint(x: area.maxX + 1, y: area.midY)))
        XCTAssertFalse(area.contains(CGPoint(x: area.midX, y: area.minY - 1)))
        XCTAssertFalse(area.contains(CGPoint(x: area.midX, y: area.maxY + 1)))
        // The window is 200 × 200 around the resting spot: its corners are far outside the area.
        let rest = DesktopAvatarPanel.restingPoint(of: spot)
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

    // S78
    func testTheXSitsOnTheOuterTopCornerOfEitherSide() {
        XCTAssertEqual(DesktopAvatarView.closeOffset(for: .right), CGSize(width: 14, height: -14))
        XCTAssertEqual(DesktopAvatarView.closeOffset(for: .left), CGSize(width: -14, height: -14))
        let screens = [DesktopRect(x: 0, y: 0, width: 1440, height: 875)]
        for (x, side) in [(1100.0, DesktopHelperSide.left), (200.0, .right)] {
            let petRect = DesktopRect(x: x, y: 200, width: 120, height: 120)
            let spot = DesktopHelperPlacement.place(pet: petRect, screens: screens, current: nil)
            XCTAssertEqual(spot.side, side)
            let rest = DesktopAvatarPanel.restingPoint(of: spot)
            let corner = DesktopAvatarView.closeOffset(for: side)
            let close = CGPoint(x: rest.x + corner.width, y: rest.y - corner.height)
            XCTAssertFalse(CGRect(x: petRect.x, y: petRect.y, width: petRect.width, height: petRect.height).contains(close), "the x never lies over the pet (\(side))")
        }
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

/// S214: the thinking look pulses the sprite's opacity in place, also with Reduce Motion, and never moves it.
@MainActor
final class DesktopThinkingPoseTests: XCTestCase {
    private let head = CGSize(width: 0, height: -60)

    func testThinkingOnlyChangesTheOpacityAndNeverMoves() async {
        for t in stride(from: 0.0, through: 3.2, by: 0.2) {
            for reduce in [false, true] {
                let pose = DesktopAvatarPose.pose(.thinking, t: t, head: head, reduceMotion: reduce)
                XCTAssertEqual(pose.offset, .zero, "t \(t) reduce \(reduce)")
                XCTAssertEqual(pose.rotation, 0)
                XCTAssertEqual(pose.opacity, DesktopThinkingMotion.pulseOpacity(t: t), accuracy: 1e-9)
            }
        }
    }

    func testThePointerOnTheAvatarHoldsItAtFullOpacity() async {
        let pose = DesktopAvatarPose.pose(.thinking, t: 0.8, head: head, reduceMotion: false, hovered: true)
        XCTAssertEqual(pose, DesktopAvatarPose.Pose())
        XCTAssertEqual(pose.opacity, 1)
    }

    func testOtherLooksKeepFullOpacityAndStillShowNoMotionUnderReduceMotion() async {
        for look in DesktopAvatarLook.allCases where look != .thinking {
            XCTAssertEqual(DesktopAvatarPose.pose(look, t: 0.8, head: head, reduceMotion: false).opacity, 1, "\(look)")
            XCTAssertEqual(DesktopAvatarPose.pose(look, t: 0.8, head: head, reduceMotion: true), DesktopAvatarPose.Pose(), "\(look)")
        }
    }
}
