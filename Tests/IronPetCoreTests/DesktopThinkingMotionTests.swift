import XCTest
@testable import IronPetCore

/// The thinking look (S212, S213): a pulse of the sprite's opacity in place, and the listening look while a `wait` runs.
@MainActor
final class DesktopThinkingMotionTests: XCTestCase {
    func testThePulseIsFullAtTheStartHalfwayLowAndNeverOutsideItsRange() async {
        XCTAssertEqual(DesktopThinkingMotion.pulseOpacity(t: 0), 1.0, accuracy: 1e-9)
        XCTAssertEqual(DesktopThinkingMotion.pulseOpacity(t: 0.8), 0.8, accuracy: 1e-9)
        XCTAssertEqual(DesktopThinkingMotion.pulseOpacity(t: 1.6), 1.0, accuracy: 1e-9)
        XCTAssertEqual(DesktopThinkingMotion.pulseOpacity(t: 0.4), 0.9, accuracy: 1e-9)
        var t = 0.0
        while t < 10 {
            let opacity = DesktopThinkingMotion.pulseOpacity(t: t)
            XCTAssertGreaterThanOrEqual(opacity, 0.8 - 1e-9)
            XCTAssertLessThanOrEqual(opacity, 1.0 + 1e-9)
            t += 0.013
        }
    }

    func testThePulseIsBackAtExactlyOneAtTheStartOfEachOfAThousandPeriods() async {
        for k in 0..<1_000 {
            XCTAssertEqual(DesktopThinkingMotion.pulseOpacity(t: Double(k) * DesktopThinkingMotion.period), 1.0, accuracy: 1e-6, "period \(k)")
        }
    }

    func testThePulseFollowsTheFormulaOfTheBrief() async {
        for t in stride(from: 0.0, through: 4.0, by: 0.07) {
            let expected = 0.8 + 0.2 * (0.5 + 0.5 * cos(2 * Double.pi * t / 1.6))
            XCTAssertEqual(DesktopThinkingMotion.pulseOpacity(t: t), expected, accuracy: 1e-9)
        }
    }

    func testTheMotionHasNoTranslationAndNoScale() async {
        for t in stride(from: 0.0, through: 3.2, by: 0.1) {
            XCTAssertEqual(DesktopThinkingMotion.offset(t: t).x, 0)
            XCTAssertEqual(DesktopThinkingMotion.offset(t: t).y, 0)
            XCTAssertEqual(DesktopThinkingMotion.scale(t: t), 1)
        }
    }

    func testWhileAWaitRunsTheLookIsListeningNeverThinkingOrActing() async {
        let presences: [DesktopPresence] = [.gotIt, .onTheWay, .correction, .changingCourse, .clicking, .dragging, .typing]
        for presence in presences {
            XCTAssertEqual(DesktopAvatarLook.look(presence: presence, agentThinking: true, result: nil, modeOn: true, micOpen: false, waiting: true), .listening, "\(presence)")
            XCTAssertEqual(DesktopAvatarLook.look(presence: presence, agentThinking: false, result: nil, modeOn: true, micOpen: true, level: 0.5, waiting: true), .hearing, "\(presence)")
        }
        XCTAssertEqual(DesktopAvatarLook.look(presence: .onTheWay, agentThinking: true, result: nil, modeOn: true, micOpen: true, waiting: true), .listening)
    }

    func testAfterTheWaitWakesTheNextModelRequestThinksAgain() async {
        XCTAssertEqual(DesktopAvatarLook.look(presence: .onTheWay, agentThinking: true, result: nil, modeOn: true, micOpen: false, waiting: false), .thinking)
        XCTAssertEqual(DesktopAvatarLook.look(presence: .gotIt, agentThinking: true, result: nil, modeOn: true, micOpen: false), .thinking)
    }

    func testAnEndedRequestShowsItsResultEvenIfAWaitFlagIsStale() async {
        XCTAssertEqual(DesktopAvatarLook.look(presence: .finished, agentThinking: false, result: .done, modeOn: true, micOpen: false, waiting: true), .done)
        XCTAssertEqual(DesktopAvatarLook.look(presence: .failed, agentThinking: false, result: .failed, modeOn: true, micOpen: false, waiting: true), .failed)
    }
}
