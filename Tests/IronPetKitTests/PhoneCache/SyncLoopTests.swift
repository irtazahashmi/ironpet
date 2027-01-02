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

    private func database() throws -> PhoneCacheDatabase {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sync-loop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directories.append(directory)
        return PhoneCacheDatabase(directory: directory)
    }

    private func add(_ database: PhoneCacheDatabase, _ id: String, notes: String = "") async throws {
        try await CachedInboxRemote(database: database).deliver(QueuedInboxItem(id: id, title: "Item \(id)", notes: notes))
    }

    private func titles(_ database: PhoneCacheDatabase) async throws -> [String] {
        try await CachedInboxRemote(database: database).items().map(\.title).sorted()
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
        var failures = 0
        loop.onFailed = { _ in failures += 1 }
        loop.start()
        await poll { loop.lastError != nil }
        XCTAssertNil(loop.lastSynced)
        XCTAssertGreaterThan(failures, 0, "each failed run is reported to the owner")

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

    /// #668: a peer that answers 401 revoked this device, and the loop tells its owner. A run that fails for another reason does not.
    @MainActor
    func testAPeerThatAnswers401IsReportedAsRevoked() async throws {
        let phone = try database(), mac = try database()
        let peer = DatabasePeer(mac)
        peer.unreachable = true
        let loop = SyncLoop(local: phone, peer: peer, interval: .milliseconds(50), debounce: .seconds(3600))
        var revoked = 0
        loop.onUnauthorized = { revoked += 1 }
        loop.start()
        await poll { peer.calls >= 2 }
        XCTAssertEqual(revoked, 0, "an unreachable Mac is not a removal")

        peer.unreachable = false
        peer.revoked = true
        await poll { revoked > 0 }
        loop.stop()
        XCTAssertGreaterThan(revoked, 0)
        XCTAssertEqual(loop.lastError, ClientError.unauthorized.localizedDescription)
    }

    // MARK: The peer registry (#664)

    private func pairedMac(_ mac: PhoneCacheDatabase, node: Bool) throws -> PairedDevice {
        PairedDevice(endpoint: ServerEndpoint(baseURL: URL(string: "https://192.168.1.2:47380")!, pin: String(repeating: "a", count: 64)),
                     token: "ipt_x", deviceID: "d1", nodeID: node ? try XCTUnwrap(mac.nodeID) : nil, name: "Studio")
    }

    /// A run that works records the Mac's last success on the phone; a failure marks it unreachable since that success.
    @MainActor
    func testTheLoopRecordsEachRunForThePeer() async throws {
        let phone = try database(), mac = try database()
        let device = try pairedMac(mac, node: true)
        let peer = DatabasePeer(mac)
        let loop = SyncLoop(local: phone, peer: peer, interval: .milliseconds(100), debounce: .seconds(3600),
                            registration: SyncLoop.Registration(store: phone.peers, device: device))
        loop.start()
        await poll { phone.peers.all().first?.lastSuccess != nil }
        let record = try XCTUnwrap(phone.peers.all().first)
        XCTAssertEqual(record.nodeID, device.nodeID)
        XCTAssertEqual(record.kind, .mac)
        XCTAssertEqual(record.direction, .outbound)
        XCTAssertEqual(record.endpoint, device.endpoint.baseURL)
        XCTAssertEqual(record.pin, device.endpoint.pin)
        XCTAssertEqual(record.deviceID, "d1")
        XCTAssertEqual(record.name, "Studio")
        XCTAssertEqual(record.state(), .reachable)
        let first = try XCTUnwrap(record.lastSuccess)

        // The loop runs every 100 ms, so another run may succeed before the peer goes away: compare with the last success it kept.
        peer.unreachable = true
        await poll { phone.peers.all().first?.unreachableSince != nil }
        loop.stop()
        let failed = try XCTUnwrap(phone.peers.all().first)
        let success = try XCTUnwrap(failed.lastSuccess)
        XCTAssertGreaterThanOrEqual(success, first)
        XCTAssertEqual(failed.unreachableSince, success, "unreachable since the last success")
        XCTAssertEqual(failed.state(now: success.addingTimeInterval(121)), .unreachable(since: success))
    }

    /// #796: the first run with a Mac keeps what it brought and merged, for the user to see once. Later runs add nothing to it.
    @MainActor
    func testTheFirstRunKeepsASummaryAndLaterRunsDoNotJoinIt() async throws {
        let phone = try database(), mac = try database()
        try await add(mac, "mac-1")
        try await add(mac, "mac-2")
        let device = try pairedMac(mac, node: true)
        let loop = SyncLoop(local: phone, peer: DatabasePeer(mac), interval: .milliseconds(100), debounce: .seconds(3600),
                            registration: SyncLoop.Registration(store: phone.peers, device: device))
        loop.start()
        await poll { phone.peers.all().first?.lastSuccess != nil }
        let node = try XCTUnwrap(mac.nodeID)
        let summary = try XCTUnwrap(phone.peers.unseenSummaries().first)
        XCTAssertEqual(summary.nodeID, node)
        XCTAssertEqual(summary.summary.added["inbox"], 2)
        XCTAssertEqual(summary.summary.addedLines, ["2 inbox items"])

        // A later item is a plain sync, not part of the pairing.
        try await add(mac, "mac-3")
        await poll { (try? await titles(phone).count) == 3 }
        loop.stop()
        XCTAssertEqual(phone.peers.unseenSummaries().first?.summary.added["inbox"], 2)
        phone.peers.markSummarySeen(nodeID: node)
        XCTAssertTrue(phone.peers.unseenSummaries().isEmpty)
    }

    /// A Mac paired before node ids were exchanged is learned from its first page, added to the peers and handed to the app to keep.
    @MainActor
    func testTheLoopLearnsTheNodeOfAMacPairedBeforeNodeIDs() async throws {
        let phone = try database(), mac = try database()
        let device = try pairedMac(mac, node: false)
        let peer = DatabasePeer(mac)
        peer.unreachable = true
        let loop = SyncLoop(local: phone, peer: peer, interval: .milliseconds(100), debounce: .seconds(3600),
                            registration: SyncLoop.Registration(store: phone.peers, device: device))
        var learned: [String] = []
        loop.onPeerNode = { learned.append($0) }
        loop.start()
        await poll { loop.lastError != nil }
        XCTAssertTrue(phone.peers.all().isEmpty, "a failure with no known node records nothing")

        peer.unreachable = false
        await poll { loop.lastSynced != nil }
        loop.stop()
        XCTAssertEqual(learned, [try XCTUnwrap(mac.nodeID)])
        XCTAssertEqual(phone.peers.all().map(\.nodeID), [try XCTUnwrap(mac.nodeID)])
        XCTAssertNotNil(phone.peers.all().first?.lastSuccess)
    }

    /// A Mac before sync step 3 names no node: the run works and nothing is learned.
    func testARunAgainstAPeerThatNamesNoNodeLearnsNothing() async throws {
        let phone = try database(), mac = try database()
        let report = try await PeerSync.run(local: phone, peer: DatabasePeer(mac, namesNode: false))
        XCTAssertNil(report.peerNode)
        let named = try await PeerSync.run(local: phone, peer: DatabasePeer(mac))
        XCTAssertEqual(named.peerNode, mac.nodeID)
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
final class DatabasePeer: SyncPeer, @unchecked Sendable { // `state` is touched only under `lock`.
    private let database: PhoneCacheDatabase
    /// Whether its pages name its node, as a Mac from sync step 3 on does.
    private let namesNode: Bool
    private let lock = NSLock()
    private var state = (calls: 0, served: 0, pushSizes: [Int](), failAtCall: Int?.none, unreachable: false, revoked: false)

    init(_ database: PhoneCacheDatabase, namesNode: Bool = true) {
        self.database = database
        self.namesNode = namesNode
    }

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
    /// The Mac revoked the token: every request answers 401.
    var revoked: Bool {
        get { lock.withLock { state.revoked } }
        set { lock.withLock { state.revoked = newValue } }
    }

    private func call() throws {
        if revoked {
            lock.withLock { state.calls += 1 }
            throw ClientError.unauthorized
        }
        let fails: Bool = lock.withLock {
            state.calls += 1
            return state.unreachable || state.calls == state.failAtCall
        }
        if fails { throw URLError(.networkConnectionLost) }
    }

    func syncChanges(since vector: SyncVector, limit: Int?, stream: SyncStream) async throws -> SyncPage {
        try call()
        var page = try database.syncPage(since: vector, stream: stream, limit: limit ?? SyncExchange.defaultLimit, maxBytes: SyncExchange.maxPageBytes)
        if namesNode { page.node = database.nodeID }
        lock.withLock { state.served += page.changes.count }
        return page
    }

    func pushChanges(_ push: SyncPush) async throws -> SyncPushResult {
        try call()
        let size = try WireJSON.makeEncoder().encode(push).count
        lock.withLock { state.pushSizes.append(size) }
        guard size <= PeerSync.maxBodyBytes else { throw URLError(.dataLengthExceedsMaximum) }
        try SyncExchange.check(push, own: try XCTUnwrap(database.nodeID))
        let have = try database.syncVector(push.stream ?? .records)
        if let node = SyncExchange.gap(push, have: have) { throw SyncExchange.Invalid("gap at \(node)") }
        let before = try database.changes().count
        try database.apply(push.changes)
        return SyncPushResult(accepted: try database.changes().count - before, have: try database.syncVector(push.stream ?? .records))
    }
}
