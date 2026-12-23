import XCTest

extension XCUIElement {
    /// Waits for the element to exist, like `waitForExistence(timeout:)`, but returns at once when it is already there and polls every
    /// 0.5 s otherwise. `waitForExistence` always spends about a second on its first check, even for an element that is on screen.
    /// The timeout is an upper bound, so a present element costs nothing.
    @discardableResult
    func appears(timeout: TimeInterval) -> Bool {
        poll(timeout: timeout) { self.exists }
    }

    /// Waits for the element to go away, like `waitForNonExistence(timeout:)`, with the same quick first check and 0.5 s polling.
    @discardableResult
    func vanishes(timeout: TimeInterval) -> Bool {
        poll(timeout: timeout) { !self.exists }
    }

    /// Waits for the element to be hittable, which a menu that is still animating in is not.
    @discardableResult
    func becomesHittable(timeout: TimeInterval) -> Bool {
        poll(timeout: timeout) { self.exists && self.isHittable }
    }

    /// Waits for the label to contain `text`, reading the element again on every check. An `XCTNSPredicateExpectation` on
    /// the label can keep judging an old snapshot, so a label that already has the text still times out on a slow runner.
    @discardableResult
    func labelContains(_ text: String, timeout: TimeInterval) -> Bool {
        poll(timeout: timeout) { self.exists && self.label.contains(text) }
    }

    private func poll(timeout: TimeInterval, until condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if condition() { return true }
            if Date() >= deadline { return false }
            usleep(500_000)
        }
    }
}

/// Polls `condition` every 0.5 s and returns true as soon as it holds, false after `timeout`. The first check happens at once.
func pollUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while true {
        if condition() { return true }
        if Date() >= deadline { return false }
        usleep(500_000)
    }
}

/// Fails the test with `message` unless `condition` holds within `timeout`. For state the app does not show, such as the requests the
/// mock Mac received.
func waitFor(_ message: String, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) {
    XCTAssertTrue(pollUntil(timeout: timeout, condition), message, file: file, line: line)
}

/// The way `scrollUntilHittable` swipes. A swipe up moves the content up and shows what is below.
enum SwipeDirection {
    case up, down, left, right

    /// The direction the finger moves, as a unit vector in screen coordinates.
    var unit: CGVector {
        switch self {
        case .up: CGVector(dx: 0, dy: -1)
        case .down: CGVector(dx: 0, dy: 1)
        case .left: CGVector(dx: -1, dy: 0)
        case .right: CGVector(dx: 1, dy: 0)
        }
    }
}

/// Swipes `container` until `element` is hittable, which a lazy list makes true only after it has drawn the row. Gives up after
/// `maxSwipes` and fails with the element's identifier, so a screen that grew taller shows up as one clear failure instead of a
/// tap on nothing. Use it instead of a fixed number of swipes or a tap at a normalized position.
///
/// A swipe flings the content and its landing point depends on the screen and the content above, so one swipe can carry a row from
/// under the tab bar to under the navigation bar without it ever being hittable. With `fine` set, each step is a 150 pt drag with no
/// inertia instead, for a row that sits just outside the visible area.
func scrollUntilHittable(_ element: XCUIElement, in container: XCUIElement, maxSwipes: Int = 12, direction: SwipeDirection = .up,
                         fine: Bool = false, file: StaticString = #filePath, line: UInt = #line) {
    var swipes = 0
    while !(element.exists && element.isHittable), swipes < maxSwipes {
        if fine {
            let move = CGVector(dx: direction.unit.dx * 150, dy: direction.unit.dy * 150)
            let start = container.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(move))
        } else {
            switch direction {
            case .up: container.swipeUp()
            case .down: container.swipeDown()
            case .left: container.swipeLeft()
            case .right: container.swipeRight()
            }
        }
        swipes += 1
    }
    let name = element.exists ? (element.identifier.isEmpty ? element.debugDescription : element.identifier) : element.description
    XCTAssertTrue(element.exists && element.isHittable, "\(name) is not hittable after \(maxSwipes) scrolls", file: file, line: line)
}

/// Flips a switch in a form. On some iOS versions the element of a SwiftUI switch spans its whole row, and a tap at its centre lands on
/// the label and changes nothing. The first tap is a plain one. When the value did not change, a second tap goes to the trailing end of
/// the row, where the control is.
func flip(_ toggle: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
    let before = toggle.value as? String
    toggle.tap()
    if pollUntil(timeout: 1, { (toggle.value as? String) != before }) { return }
    toggle.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(CGVector(dx: -40, dy: 0)).tap()
    XCTAssertTrue(pollUntil(timeout: 3, { (toggle.value as? String) != before }), "\(toggle.identifier) did not change", file: file, line: line)
}
