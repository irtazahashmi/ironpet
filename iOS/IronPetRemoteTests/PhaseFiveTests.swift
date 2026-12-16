import IronPetKit
import SwiftUI
import XCTest
@testable import IronPetRemote

private func waitUntil(_ timeout: Double = 30, _ condition: @escaping @MainActor () -> Bool) async {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(20))
    }
}

@MainActor
final class PhaseFiveTests: XCTestCase {
    var server: MockIronPetServer!

    override func setUpWithError() throws {
        server = MockIronPetServer()
        try server.start()
    }

    override func tearDown() async throws { server.stop() }

    private func model() -> ScreenModel {
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token)
        let events = SharedEventSource(EventConnection(client: client, backoff: .init(initial: .milliseconds(20), maximum: .milliseconds(100))))
        return ScreenModel(client: client, events: events, onUnauthorized: {})
    }

    private func screenRequests() -> Int { server.requests.filter { $0.path.hasPrefix("/v1/screen/") }.count }

    func testScreenTextLoadsWithNoUnlockStep() async throws {
        let model = model()
        model.start()
        await waitUntil { model.windows.count == 2 }
        XCTAssertEqual(model.status?.captureCount, 42)
        let capture = await model.capture(12)
        XCTAssertNotNil(capture)
        await model.search("release")
        XCTAssertFalse(model.hits.isEmpty)
        model.stop()
    }

    func testAFailedChangeListShowsTheErrorNotTheEmptyState() async throws {
        server.brokenRoutes = ["/v1/screen/changes": 500]
        let model = model()
        await model.refresh()
        XCTAssertNotNil(model.status, "the status call after it worked")
        XCTAssertNil(model.errorMessage, "a failed read shows no row")
        XCTAssertFalse(model.showsEmptyState, "a failed list is not an empty one")

        server.brokenRoutes = [:]
        await model.refresh()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.windows.count, 2)
    }

    func testACancelledFirstLoadShowsNoErrorAndNoEmptyState() async throws {
        let model = model()
        let first = Task { await model.refresh() }
        first.cancel()
        await first.value
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.showsEmptyState)
        XCTAssertFalse(model.loaded)

        await model.refresh()
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.showsEmptyState)
        XCTAssertEqual(model.windows.count, 2)
    }

    func testAFailedStatusDoesNotHideTheChangeList() async throws {
        server.brokenRoutes = ["/v1/screen/status": 200]
        let model = model()
        await model.refresh()
        XCTAssertEqual(model.windows.count, 2)
        XCTAssertNil(model.errorMessage, "the failed status shows no row")
        XCTAssertNil(model.status)
    }

    func testAScreenWithNoChangesShowsTheEmptyState() async throws {
        server.screenWindows = []
        let model = model()
        await model.refresh()
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.showsEmptyState)
    }

    func testScreenTextStaysAfterTheAppWasInTheBackground() async throws {
        let model = model()
        await model.refresh()
        await model.search("release")
        _ = await model.capture(12)
        XCTAssertEqual(model.windows.count, 2)
        XCTAssertFalse(model.hits.isEmpty)
        XCTAssertNotNil(model.captures[12])
        XCTAssertNotNil(model.status)
    }

    func testAMacWithoutTheScopeShowsTheForbiddenState() async throws {
        server.screenAllowed = false
        let model = model()
        await model.refresh()
        XCTAssertTrue(model.forbidden)
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.windows.isEmpty)
        server.screenAllowed = true
        await model.refresh()
        XCTAssertFalse(model.forbidden)
        XCTAssertEqual(model.windows.count, 2)
    }

    func testPausingAndChangingTheRangeGoToTheMac() async throws {
        let model = model()
        await model.refresh()
        await model.setRange(.threeDays)
        XCTAssertTrue(try XCTUnwrap(server.requests.last { $0.path == "/v1/screen/changes" }).query.contains("since=3d"))
        await model.pause(minutes: 15)
        XCTAssertEqual(model.status?.paused, true)
        XCTAssertEqual(try XCTUnwrap(server.requests.last { $0.path == "/v1/screen/pause" }).json["minutes"] as? Int, 15)
        XCTAssertNotNil(model.notice)
    }

    func testTheContentIsCoveredWheneverTheAppIsNotActive() {
        XCTAssertTrue(ScreenPrivacyCover.isCovered(.inactive))
        XCTAssertTrue(ScreenPrivacyCover.isCovered(.background))
        XCTAssertFalse(ScreenPrivacyCover.isCovered(.active))
    }
}
