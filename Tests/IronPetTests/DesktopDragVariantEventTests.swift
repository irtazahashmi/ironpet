import CoreGraphics
import IronPetCore
import IronPetMacServer
import XCTest
@testable import IronPet

/// S498: the events a variant builds carry its flags, source state, click state and deltas.
final class DesktopDragVariantEventTests: XCTestCase {
    private let start = DesktopPoint(x: 2577, y: 860)
    private let end = DesktopPoint(x: 2983, y: 860)

    private func events(_ number: Int) throws -> [CGEvent] {
        let variant = DesktopDragVariant.experiments[number - 1]
        let source = try XCTUnwrap(LiveSystemPointer.makeSource(variant.source))
        return try variant.plan(from: start, to: end, centre: DesktopPoint(x: 2610, y: 872)).steps.map { try XCTUnwrap(LiveSystemPointer.cgEvent(for: $0.event, source: source)) }
    }

    func testTheSourceStateFollowsTheVariant() throws {
        let privateSource = try XCTUnwrap(LiveSystemPointer.makeSource(.privateState))
        XCTAssertEqual(privateSource.localEventsSuppressionInterval, 0)
        XCTAssertNotEqual(privateSource.sourceStateID, .combinedSessionState)
        XCTAssertEqual(try XCTUnwrap(LiveSystemPointer.makeSource(.combinedSession)).sourceStateID, .combinedSessionState)
        for number in 1...12 {
            let want = DesktopDragVariant.experiments[number - 1].source == .combinedSession ? Int64(CGEventSourceStateID.combinedSessionState.rawValue) : nil
            for event in try events(number) {
                let state = event.getIntegerValueField(.eventSourceStateID)
                if let want { XCTAssertEqual(state, want, "variant \(number)") } else { XCTAssertNotEqual(state, Int64(CGEventSourceStateID.combinedSessionState.rawValue), "variant \(number)") }
            }
        }
    }

    func testTheNonCoalescedBitAndTheClickStateReachTheEvents() throws {
        for event in try events(4) { XCTAssertTrue(event.flags.rawValue & 0x100 != 0) }
        for event in try events(1) { XCTAssertTrue(event.flags.rawValue & 0x100 == 0) }
        let drags = try events(10).filter { $0.type == .leftMouseDragged }
        XCTAssertFalse(drags.isEmpty)
        for event in drags { XCTAssertEqual(event.getIntegerValueField(.mouseEventClickState), 0) }
        for event in try events(1).filter({ $0.type == .leftMouseDragged }) { XCTAssertEqual(event.getIntegerValueField(.mouseEventClickState), 1) }
    }

    func testEveryDraggedEventKeepsItsDelta() throws {
        for number in [1, 3, 5, 11] {
            let drags = try events(number).filter { $0.type == .leftMouseDragged }
            let total = drags.reduce(0) { $0 + $1.getIntegerValueField(.mouseEventDeltaX) }
            XCTAssertEqual(Double(total), end.x - start.x, accuracy: Double(drags.count), "variant \(number)")
        }
    }

    func testTheLivePointerHandsOutTheCombinedSessionToTheExperimentOnly() {
        let ax = LiveDesktopAX()
        XCTAssertTrue(ax.pointerDriver(source: .privateState) === LiveSystemPointer.shared)
        XCTAssertTrue(ax.pointerDriver(source: .combinedSession) === LiveSystemPointer.combined)
        XCTAssertTrue(ax.pointerDriver === LiveSystemPointer.shared, "a normal drag stays on the private source")
    }
}
