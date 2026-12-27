import XCTest
import IronPetKit
@testable import IronPetCore

/// #1245 step 3: the formatter behind `AutomationClock.format` and the apply of a peer's push, which no longer run on the main thread.
@MainActor
final class RequestRepliesTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: AutomationClock

    func testFormatBuildsOneFormatterPerTimeZoneAndIsSafeAcrossThreads() async {
        // The zone is an argument: `NSTimeZone.default` does not reach `TimeZone.current` on every platform (Windows ignores it).
        let berlin = TimeZone(identifier: "Europe/Berlin")!
        _ = AutomationClock.format(date, in: berlin)
        let built = ISO8601Formats.formattersBuilt
        let results = ResultBox()
        DispatchQueue.concurrentPerform(iterations: 1000) { _ in results.add(AutomationClock.format(date, in: berlin)) }
        XCTAssertEqual(results.all.count, 1000)
        XCTAssertEqual(Set(results.all), ["2027-01-15T09:00:00+01:00"])
        XCTAssertEqual(ISO8601Formats.formattersBuilt, built, "1,000 calls in one zone build no further formatter")
    }

    /// `TimeZone.current` ignores `NSTimeZone.default` once it has been read (Foundation caches the system zone), so the zones come in
    /// as arguments, the way `AutomationClock.format` passes `TimeZone.current` to the cache on every call.
    func testEachTimeZoneGetsItsOwnOffsetFromTheSharedFormatters() async {
        let zones = [("UTC", "2027-01-15T08:00:00Z"), ("Asia/Tokyo", "2027-01-15T17:00:00+09:00"),
                     ("America/New_York", "2027-01-15T03:00:00-05:00"), ("Europe/Berlin", "2027-01-15T09:00:00+01:00")]
        for _ in 0..<2 {
            for (id, expected) in zones { XCTAssertEqual(ISO8601Formats.string(from: date, timeZone: TimeZone(identifier: id)), expected, id) }
        }
        let built = ISO8601Formats.formattersBuilt
        for _ in 0..<100 { for (id, _) in zones { _ = ISO8601Formats.string(from: date, timeZone: TimeZone(identifier: id)) } }
        XCTAssertEqual(ISO8601Formats.formattersBuilt, built, "one formatter per zone")
        let fresh = ISO8601DateFormatter()
        fresh.timeZone = .current
        XCTAssertEqual(AutomationClock.format(date), fresh.string(from: date))
    }

    func testTheWireEncoderWritesTheSameDatesAsAFreshFormatter() async throws {
        struct Wrapper: Encodable { var at: Date }
        let data = try WireJSON.makeEncoder().encode(Wrapper(at: date))
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "{\"at\":\"\(ISO8601DateFormatter().string(from: date))\"}")
    }

    private final class ResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ item: String) { lock.withLock { items.append(item) } }
        var all: [String] { lock.withLock { items } }
    }

    // MARK: SyncAPI.push

    private func macDatabase() throws -> Database { try Database(path: nil, migrations: AppMigrations.all) }

    private func phoneDatabase() throws -> Database {
        try Database(path: nil, migrations: NodeIdentity.migrations + [.init(561, "sync", sql: SyncLog.schema)])
    }

    private func log(_ database: Database, _ count: Int) throws {
        try database.write { db in
            for index in 0..<count {
                try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.inboxItem, id: "item-\(index)", fields: [("title", "Item \(index)")]), agent: nil)
            }
        }
    }

    func testAPushOf200ChangesAppliesOffTheMainThreadAndTheFollowUpRunsOnIt() async throws {
        let mac = try macDatabase(), phone = try phoneDatabase()
        try log(phone, 200)
        let api = SyncAPI(database: mac)
        let followUps = ResultBox()
        api.applied = { followUps.add(Thread.isMainThread ? "main" : "other") }
        let changes = try phone.read { try SyncLog.changes($0) }
        XCTAssertEqual(changes.count, 200)
        var result: SyncPushResult?
        let calls = try await MainThreadIOProbe.record {
            result = try await api.push(SyncPush(since: [:], changes: changes))
        }
        XCTAssertEqual(result?.accepted, 200)
        XCTAssertEqual(calls, [], "a push touched the database on the main thread: \(calls)")
        XCTAssertEqual(followUps.all, ["main"], "the follow-up runs once, on the main actor")
        XCTAssertEqual(try mac.read { try SyncLog.changes($0) }.filter { $0.recordType == SyncLog.inboxItem }.count, 200)
    }

    func testTwoPushesFromOnePeerApplyInArrivalOrder() async throws {
        let mac = try macDatabase(), phone = try phoneDatabase()
        try log(phone, 200)
        let all = try phone.read { try SyncLog.changes($0) }
        let node = try XCTUnwrap(all.first?.nodeID)
        let first = Array(all[0..<100]), second = Array(all[100..<200])
        let api = SyncAPI(database: mac)
        // The first push stops inside its apply, on the write queue. The second arrives meanwhile and has to wait behind it: its batch
        // starts where the first ends, so it is refused as a gap unless the first applied before it.
        let inside = ResultBox(), release = DispatchSemaphore(value: 0)
        api.apply = { db, changes in
            inside.add("apply")
            release.wait()
            return try SyncLog.applyTracked(db, changes)?.outcome.recorded.count ?? 0
        }
        let one = Task { @MainActor in try await api.push(SyncPush(since: [:], changes: first)) }
        while inside.all.isEmpty { try await Task.sleep(nanoseconds: 2_000_000) }
        api.apply = nil
        let two = Task { @MainActor in try await api.push(SyncPush(since: [node: 100], changes: second)) }
        try await Task.sleep(nanoseconds: 50_000_000)
        release.signal()
        let (a, b) = (try await one.value, try await two.value)
        XCTAssertEqual(a.accepted, 100)
        XCTAssertEqual(b.accepted, 100)
        XCTAssertEqual(try mac.read { try SyncExchange.vector($0) }[node], 200)
        XCTAssertEqual(try mac.read { try SyncLog.changes($0) }.filter { $0.recordType == SyncLog.inboxItem }.count, 200)
    }
}
