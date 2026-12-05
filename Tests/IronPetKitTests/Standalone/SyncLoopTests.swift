import XCTest
@testable import IronPetKit

/// The standalone phone's sync with its peer (#661): one `PeerSync` run pulls and pushes until both logs hold the same, a change too
/// large to push is skipped, a run cut off resumes from the vectors, and `SyncLoop` runs on start, after a local change and on a timer.
/// The peer here is a second phone database behind the same checks the Mac's `SyncAPI` makes.
final class SyncLoopTests: XCTestCase {
    private var directories: [URL] = []

    override func tearDownWithError() throws {
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
    }

    private func database() throws -> StandaloneDatabase {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sync-loop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directories.append(directory)
        return StandaloneDatabase(directory: directory)
    }

    private func add(_ database: StandaloneDatabase, _ id: String, notes: String = "") async throws {
        try await LocalInboxRemote(database: database).deliver(QueuedInboxItem(id: id, title: "Item \(id)", notes: notes))
    }

    private func titles(_ database: StandaloneDatabase) async throws -> [String] {
        try await LocalInboxRemote(database: database).items().map(\.title).sorted()
    }

    private func poll(_ timeout: TimeInterval = 5, _ condition: () async throws -> Bool) async rethrows {
        let deadline = Date().addingTimeInterval(timeout)
        while try await !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }

    // MARK: One run

    func testARunPullsAndPushesUntilBothHoldTheSame() async throws {
        let phone = try database(), mac = try database()
        try await add(phone, "phone-1")
        try await add(mac, "mac-1")
        try await add(mac, "mac-2")

        let report = try await PeerSync.run(local: phone, peer: DatabasePeer(mac))
        XCTAssertGreaterThan(report.pulled, 0)
        XCTAssertGreaterThan(report.pushed, 0)
        XCTAssertEqual(report.pushedThrough, try phone.syncVector()[XCTUnwrap(phone.nodeID)])
        XCTAssertEqual(try phone.syncVector(), try mac.syncVector())
        let phoneTitles = try await titles(phone), macTitles = try await titles(mac)
        XCTAssertEqual(phoneTitles, ["Item mac-1", "Item mac-2", "Item phone-1"])
        XCTAssertEqual(macTitles, phoneTitles)

        let again = try await PeerSync.run(local: phone, peer: DatabasePeer(mac))
        XCTAssertEqual([again.pulled, again.pushed], [0, 0], "a second run finds nothing to send")
    }

    func testAChangeTooLargeToPushIsSkippedAndTheRestGoes() async throws {
        let phone = try database(), mac = try database()
        try await add(phone, "big", notes: String(repeating: "x", count: PeerSync.maxBodyBytes + 10))
        try await add(phone, "after")
        let peer = DatabasePeer(mac)
        let warnings = Lines()

        let report = try await PeerSync.run(local: phone, peer: peer, warn: { warnings.append($0) })
        let big = try XCTUnwrap(phone.changes().first { $0.recordID == "big" && $0.field == "notes" })
        XCTAssertEqual(report.skipped, [big.id])
        XCTAssertEqual(warnings.lines.count, 1)
        XCTAssertTrue(warnings.lines.first?.contains(big.id) == true)
        XCTAssertTrue(peer.pushSizes.allSatisfy { $0 <= PeerSync.maxBodyBytes }, "every push stays under the body limit")
        let macTitles = try await titles(mac)
        XCTAssertEqual(macTitles, ["Item after", "Item big"], "the item's other fields and later changes still go")
        XCTAssertNotNil(try phone.changes().first { $0.id == big.id }, "the skipped change stays in the phone's log")
        XCTAssertNil(try mac.changes().first { $0.id == big.id })
    }

    func testARunCutOffHalfWayResumesWithNoChangeTwiceOrLost() async throws {
        let phone = try database(), mac = try database()
        for index in 0..<200 { try await add(mac, "mac-\(index)") }
        let total = try mac.changes().count
        let peer = DatabasePeer(mac)
        peer.failAtCall = 3

        do {
            _ = try await PeerSync.run(local: phone, peer: peer, limit: 50)
            XCTFail("the third request fails")
        } catch {}
        let kept = try phone.changes().count
        XCTAssertEqual(kept, 100, "the two pages that arrived are kept")

        peer.failAtCall = nil
        let report = try await PeerSync.run(local: phone, peer: peer, limit: 50)
        XCTAssertEqual(report.pulled, total - kept, "the resumed run asks only for what is missing")
        XCTAssertEqual(peer.served, total, "no change is sent twice")
        XCTAssertEqual(try phone.syncVector(), try mac.syncVector())
        XCTAssertEqual(Set(try phone.changes().map(\.id)), Set(try mac.changes().map(\.id)), "no change is lost")
    }

    // MARK: The loop

    @MainActor
    func testTheLoopSyncsOnStartAndShortlyAfterALocalChange() async throws {
        let phone = try database(), mac = try database()
        try await add(mac, "mac-1")
        let peer = DatabasePeer(mac)
        let loop = SyncLoop(local: phone, peer: peer, interval: .seconds(3600), debounce: .milliseconds(50))
        loop.start()
        await poll { loop.lastSynced != nil }
        let pulled = try await titles(phone)
        XCTAssertEqual(pulled, ["Item mac-1"], "it syncs on start")

        // The writes of the sync's own apply log nothing of the phone's, so they start no run.
        let calls = peer.calls
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(peer.calls, calls)

        try await add(phone, "phone-1")
        try await poll { try await titles(mac).contains("Item phone-1") }
        let macTitles = try await titles(mac)
        XCTAssertEqual(macTitles, ["Item mac-1", "Item phone-1"], "a change on the phone reaches the peer without waiting for the timer")
        loop.stop()
    }

    @MainActor
    func testTheLoopTriesAgainOnTheTimerAfterAFailure() async throws {
        let phone = try database(), mac = try database()
        try await add(mac, "mac-1")
        let peer = DatabasePeer(mac)
        peer.unreachable = true
        let loop = SyncLoop(local: phone, peer: peer, interval: .milliseconds(100), debounce: .seconds(3600))
        loop.start()
        await poll { loop.lastError != nil }
        XCTAssertNil(loop.lastSynced)

        peer.unreachable = false
        await poll { loop.lastSynced != nil }
        XCTAssertNil(loop.lastError)
        let pulled = try await titles(phone)
        XCTAssertEqual(pulled, ["Item mac-1"])
        loop.stop()
        let calls = peer.calls
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(peer.calls, calls, "a stopped loop makes no more requests")
    }
}

/// Lines collected from any thread.
private final class Lines: @unchecked Sendable { // `stored` is touched only under `lock`.
    private let lock = NSLock()
    private var stored: [String] = []
    func append(_ line: String) { lock.withLock { stored.append(line) } }
    var lines: [String] { lock.withLock { stored } }
}

/// A peer on a second database, with the checks `SyncAPI.push` makes. It counts requests and can fail one, or all while unreachable.
private final class DatabasePeer: SyncPeer, @unchecked Sendable { // `state` is touched only under `lock`.
    private let database: StandaloneDatabase
    private let lock = NSLock()
    private var state = (calls: 0, served: 0, pushSizes: [Int](), failAtCall: Int?.none, unreachable: false)

    init(_ database: StandaloneDatabase) { self.database = database }

    var calls: Int { lock.withLock { state.calls } }
    var served: Int { lock.withLock { state.served } }
    var pushSizes: [Int] { lock.withLock { state.pushSizes } }
    var failAtCall: Int? {
        get { lock.withLock { state.failAtCall } }
        set { lock.withLock { state.failAtCall = newValue } }
    }
    var unreachable: Bool {
        get { lock.withLock { state.unreachable } }
        set { lock.withLock { state.unreachable = newValue } }
    }

    private func call() throws {
        let fails: Bool = lock.withLock {
            state.calls += 1
            return state.unreachable || state.calls == state.failAtCall
        }
        if fails { throw URLError(.networkConnectionLost) }
    }

    func syncChanges(since vector: SyncVector, limit: Int?) async throws -> SyncPage {
        try call()
        let page = try database.syncPage(since: vector, limit: limit ?? SyncExchange.defaultLimit, maxBytes: SyncExchange.maxPageBytes)
        lock.withLock { state.served += page.changes.count }
        return page
    }

    func pushChanges(_ push: SyncPush) async throws -> SyncPushResult {
        try call()
        let size = try WireJSON.makeEncoder().encode(push).count
        lock.withLock { state.pushSizes.append(size) }
        guard size <= PeerSync.maxBodyBytes else { throw URLError(.dataLengthExceedsMaximum) }
        try SyncExchange.check(push, own: try XCTUnwrap(database.nodeID))
        let have = try database.syncVector()
        if let node = SyncExchange.gap(push, have: have) { throw SyncExchange.Invalid("gap at \(node)") }
        let before = try database.changes().count
        try database.apply(push.changes)
        return SyncPushResult(accepted: try database.changes().count - before, have: try database.syncVector())
    }
}
