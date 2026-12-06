import XCTest
@testable import IronPetKit

/// The phone's queue of requests to forget it (#668, decision 6): a removed Mac that cannot be reached is asked again until it answers.
@MainActor
final class PendingForgetsTests: XCTestCase {
    private func mac(_ id: String, token: String = "ipt_x") -> PairedDevice {
        PairedDevice(endpoint: ServerEndpoint(baseURL: URL(string: "https://\(id).local:47380")!), token: token, deviceID: id, name: "Mac \(id)")
    }

    private func poll(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }

    func testARequestWaitsWhileTheMacIsAwayAndGoesOutWhenItAnswers() async throws {
        let calls = Calls()
        calls.failure = URLError(.cannotConnectToHost)
        let storage = InMemoryPendingForgets()
        let forgets = PendingForgets(storage: storage, interval: .milliseconds(50)) { endpoint, token in try calls.call(endpoint, token) }
        forgets.start()
        forgets.add(mac("a"))
        await forgets.settled()
        XCTAssertEqual(forgets.pending.map(\.deviceID), ["a"], "kept while the Mac is away")
        await poll { calls.count >= 3 }
        XCTAssertGreaterThanOrEqual(calls.count, 3, "the timer tries again")

        calls.failure = nil
        await poll { forgets.pending.isEmpty }
        forgets.stop()
        XCTAssertTrue(forgets.pending.isEmpty)
        XCTAssertEqual(calls.tokens.last, "ipt_x")
    }

    /// The list is kept in storage, so a new queue (a relaunch) sends it. A 401 means the Mac already forgot the phone.
    func testAWaitingRequestSurvivesARelaunchAndA401IsDone() async throws {
        let storage = InMemoryPendingForgets()
        let first = PendingForgets(storage: storage) { _, _ in throw URLError(.timedOut) }
        first.add(mac("a"))
        first.add(mac("b"))
        first.add(mac("a", token: "ipt_new"))
        await first.settled()
        XCTAssertEqual(storage.loadForgets().map(\.deviceID), ["b", "a"], "a Mac removed twice waits once, with the last token")
        XCTAssertEqual(storage.loadForgets().last?.token, "ipt_new")

        let calls = Calls()
        let relaunched = PendingForgets(storage: storage) { endpoint, token in
            try calls.call(endpoint, token)
            if token == "ipt_x" { throw ClientError.unauthorized }
        }
        relaunched.start()
        await poll { storage.loadForgets().isEmpty }
        relaunched.stop()
        XCTAssertTrue(storage.loadForgets().isEmpty)
        XCTAssertEqual(Set(calls.tokens), ["ipt_x", "ipt_new"])
    }

    /// A list that cannot be written still gets one try.
    func testARequestThatCannotBeKeptIsTriedOnce() async throws {
        let calls = Calls()
        let forgets = PendingForgets(storage: Unwritable()) { endpoint, token in try calls.call(endpoint, token) }
        forgets.add(mac("a"))
        await poll { calls.count == 1 }
        XCTAssertEqual(calls.tokens, ["ipt_x"])
    }
}

private final class Calls: @unchecked Sendable { // `state` is touched only under `lock`.
    private let lock = NSLock()
    private var state = (tokens: [String](), failure: (any Error)?.none)
    var tokens: [String] { lock.withLock { state.tokens } }
    var count: Int { tokens.count }
    var failure: (any Error)? {
        get { lock.withLock { state.failure } }
        set { lock.withLock { state.failure = newValue } }
    }
    func call(_ endpoint: ServerEndpoint, _ token: String) throws {
        let failure: (any Error)? = lock.withLock {
            state.tokens.append(token)
            return state.failure
        }
        if let failure { throw failure }
    }
}

private final class Unwritable: PendingForgetStorage {
    func loadForgets() -> [PairedDevice] { [] }
    func saveForgets(_ list: [PairedDevice]) throws { throw URLError(.cannotWriteToFile) }
}
