import SwiftTerm
import UIKit
import XCTest
@testable import IronPetRemote

/// The phone's terminal view: swiping through scrollback and the keyboard button of the key bar.
@MainActor
final class PhoneTerminalUIViewTests: XCTestCase {
    private func filledView(lines: Int) -> PhoneTerminalUIView {
        let view = PhoneTerminalUIView(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
        view.layoutIfNeeded()
        for index in 0..<lines { view.feed(text: "line \(index)\r\n") }
        return view
    }

    /// 1 at the bottom of the scrollback, 0 at the top.
    private func position(_ view: PhoneTerminalUIView) -> Double { view.scrollPosition }

    // S3
    func testSwipingDownShowsOlderLinesAndSwipingUpReturns() {
        let view = filledView(lines: 200)
        XCTAssertEqual(position(view), 1, "a view at the bottom starts at the bottom")
        let row = ceil(view.font.lineHeight)
        XCTAssertEqual(view.scroll(byPoints: row * 5), 5)
        XCTAssertLessThan(position(view), 1)
        view.scroll(byPoints: -row * 5)
        XCTAssertEqual(position(view), 1)
    }

    func testFingerTravelUnderOneRowCarriesToTheNextMove() {
        let view = filledView(lines: 200)
        let row = ceil(view.font.lineHeight)
        XCTAssertEqual(view.scroll(byPoints: row * 0.6), 0)
        XCTAssertEqual(view.scroll(byPoints: row * 0.6), 1)
    }

    func testNewOutputDoesNotMoveAViewThatScrolledUp() {
        let view = filledView(lines: 200)
        view.scroll(byPoints: ceil(view.font.lineHeight) * 10)
        XCTAssertLessThan(position(view), 1)
        let before = view.accessibilityValue
        for index in 0..<20 { view.output(Data("new \(index)\r\n".utf8)) }
        XCTAssertLessThan(position(view), 1, "output does not pull a scrolled view down")
        XCTAssertEqual(view.accessibilityValue, before, "the same lines stay on screen")
    }

    func testTheFirstOutputOfAnEmptyViewEndsAtTheBottom() {
        let view = PhoneTerminalUIView(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
        view.layoutIfNeeded()
        view.output(Data((0..<100).map { "line \($0)\r\n" }.joined().utf8))
        XCTAssertEqual(position(view), 1, "a view with no scrollback yet follows the output")
        XCTAssertTrue(view.accessibilityValue?.contains("line 99") == true)
    }

    func testNewOutputFollowsAViewAtTheBottom() {
        let view = filledView(lines: 200)
        for index in 0..<20 { view.feed(text: "new \(index)\r\n") }
        XCTAssertEqual(position(view), 1)
    }

    func testTheDrawnRowsFollowTheBufferAfterSwiftTermMovesTheOffset() {
        let view = filledView(lines: 200)
        view.scroll(byPoints: ceil(view.font.lineHeight) * 10)
        let scrolled = view.contentOffset.y
        XCTAssertGreaterThan(scrolled, 0)
        // SwiftTerm puts the offset back at the bottom on its own events.
        view.contentOffset = CGPoint(x: 0, y: view.contentSize.height - view.bounds.height)
        view.setNeedsLayout()
        view.layoutIfNeeded()
        XCTAssertEqual(view.contentOffset.y, scrolled, accuracy: 1, "layout shows the rows the buffer is on")
    }

    func testTheViewScrollsByItsOwnPanNotTheScrollViewsPan() {
        let view = filledView(lines: 10)
        XCTAssertFalse(view.isScrollEnabled)
    }

    // S4
    func testTheKeyBarKeyboardButtonLowersTheKeyboardAndTheExtraKeysPanel() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let view = PhoneTerminalUIView(frame: window.bounds)
        window.addSubview(view)
        window.makeKeyAndVisible()
        let accessory = try XCTUnwrap(view.inputAccessoryView)
        accessory.bounds = CGRect(x: 0, y: 0, width: 390, height: 36)
        accessory.layoutIfNeeded()
        let expectation = expectation(description: "patched")
        DispatchQueue.main.async { expectation.fulfill() }
        wait(for: [expectation], timeout: 2)
        view.inputView = UIView()
        let button = try XCTUnwrap(PhoneTerminalUIView.buttons(in: accessory).first { $0.accessibilityIdentifier == "terminal-keyboard-dismiss" })
        button.sendActions(for: .touchUpInside)
        XCTAssertEqual(button.gestureRecognizers?.compactMap { $0 as? UILongPressGestureRecognizer }.count, 1, "a long press keeps the extra keys reachable")
        XCTAssertNil(view.inputView, "the extra keys panel is gone, so the next focus shows the letter keyboard")
        XCTAssertFalse(view.isFirstResponder)
    }
}
