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
