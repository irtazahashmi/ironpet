import XCTest
@testable import IronPetKit

@MainActor
final class DashboardValueQueueTests: XCTestCase {
    private func event(_ value: String, submit: Bool = false) -> DashboardValueEvent {
        DashboardValueEvent(action: "g1h0", value: value, isSubmit: submit)
    }

    func testEventsGoOutOneAtATimeInTheOrderTheyWereMade() async {
        let queue = DashboardValueQueue()
        var sent: [String] = []
        var inFlight = 0, overlap = false
        let done = expectation(description: "all sent")
        let send: (DashboardValueEvent) async -> Void = { event in
            inFlight += 1
            if inFlight > 1 { overlap = true }
            try? await Task.sleep(for: .milliseconds(30))
            sent.append(event.value)
            inFlight -= 1
            if event.isSubmit { done.fulfill() }
        }
        queue.enqueue(event("p"), send: send)
        try? await Task.sleep(for: .milliseconds(10))
        queue.enqueue(event("pr"), send: send)
        queue.enqueue(event("pri"), send: send)
        queue.enqueue(event("pri", submit: true), send: send)
        await fulfillment(of: [done], timeout: 3)
        XCTAssertFalse(overlap, "two events were in flight at once")
        XCTAssertEqual(sent, ["p", "pri", "pri"], "the first was in flight, the two changes behind it became one")
    }

    func testChangesBehindASendCollapseToTheNewestAndASubmitKeepsItsPlace() async {
        let queue = DashboardValueQueue()
        let release = expectation(description: "first send started")
        var gate: CheckedContinuation<Void, Never>?
        var sent: [DashboardValueEvent] = []
        let done = expectation(description: "drained")
        let send: (DashboardValueEvent) async -> Void = { event in
            sent.append(event)
            if sent.count == 1 {
                release.fulfill()
                await withCheckedContinuation { gate = $0 }
            }
            if event.isSubmit { done.fulfill() }
        }
        queue.enqueue(event("a"), send: send)
        await fulfillment(of: [release], timeout: 3)
        queue.enqueue(event("ab"), send: send)
        queue.enqueue(event("abc"), send: send)
        queue.enqueue(event("abc", submit: true), send: send)
        queue.enqueue(event("abcd"), send: send)
        XCTAssertEqual(queue.waiting.map(\.value), ["abc", "abc", "abcd"])
        XCTAssertEqual(queue.waiting.map(\.isSubmit), [false, true, false])
        gate?.resume()
        await fulfillment(of: [done], timeout: 3)
        XCTAssertEqual(sent.map(\.value), ["a", "abc", "abc", "abcd"])
    }

    func testChangesToTwoFieldsDoNotReplaceEachOther() async {
        let queue = DashboardValueQueue()
        let started = expectation(description: "first send started")
        var gate: CheckedContinuation<Void, Never>?
        var sent: [String] = []
        let done = expectation(description: "drained")
        let send: (DashboardValueEvent) async -> Void = { event in
            sent.append(event.value)
            if sent.count == 1 {
                started.fulfill()
                await withCheckedContinuation { gate = $0 }
            }
            if event.value == "b" { done.fulfill() }
        }
        queue.enqueue(event("x"), send: send)
        await fulfillment(of: [started], timeout: 3)
        queue.enqueue(DashboardValueEvent(action: "g1h0", value: "a"), send: send)
        queue.enqueue(DashboardValueEvent(action: "g1h1", value: "b"), send: send)
        gate?.resume()
        await fulfillment(of: [done], timeout: 3)
        XCTAssertEqual(sent, ["x", "a", "b"])
    }
}
