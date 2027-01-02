import IronPetKit
import XCTest
@testable import IronPetRemote

/// The shared helpers of `SocketModel`: the notice for a failed change, run-then-reload, and the empty-state check.
@MainActor
final class SocketModelHelpersTests: XCTestCase {
    private final class CountingModel: SocketModel {
        var reloads = 0
        override func reload() async { reloads += 1 }
    }

    private func model() -> CountingModel {
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:1")!), token: "t")
        return CountingModel(client: client, events: NoEvents(), onUnauthorized: {})
    }

    func testFailureNoticeIsTheMacsOwnWordsForARefusal() async {
        let model = model()
        _ = await model.run { throw ClientError.api(status: 403, code: "forbidden", message: "Cannot be changed from the phone.") }
        XCTAssertEqual(model.failureNotice(), "Cannot be changed from the phone.")
    }

    func testFailureNoticeSaysTheMacIsNeededForANetworkFailure() async {
        let model = model()
        _ = await model.run { throw URLError(.notConnectedToInternet) }
        XCTAssertEqual(model.failureNotice(), NeedsMac.unreachable)
        XCTAssertEqual(NeedsMac.unreachable, "This needs your Mac, and it can't be reached now. Try again when it is back.")
    }

    func testRunReloadReloadsOnceOnSuccessAndNotOnFailure() async {
        let model = model()
        let value = await model.runReload { 7 }
        XCTAssertEqual(value, 7)
        XCTAssertEqual(model.reloads, 1)
        let failed: Int? = await model.runReload { throw ClientError.api(status: 500, code: "x", message: "no") }
        XCTAssertNil(failed)
        XCTAssertEqual(model.reloads, 1, "a failed change does not reload")
    }

    func testEmptyStateNeedsALoadedCleanEmptyList() async {
        let model = model()
        XCTAssertFalse(model.showsEmptyState(isEmpty: true), "not loaded yet")
        model.loaded = true
        XCTAssertTrue(model.showsEmptyState(isEmpty: true))
        XCTAssertFalse(model.showsEmptyState(isEmpty: false))
        model.errorMessage = "Nope"
        XCTAssertFalse(model.showsEmptyState(isEmpty: true))
    }
}
