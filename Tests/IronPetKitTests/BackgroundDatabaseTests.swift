import XCTest
@testable import IronPetKit

final class BackgroundDatabaseTests: XCTestCase {
    private let migration = Database.Migration(1, "t", sql: "CREATE TABLE t (id INTEGER PRIMARY KEY, n INTEGER NOT NULL);")

    private func memory() throws -> Database { try Database(path: nil, migrations: [migration]) }

    private func file() throws -> (Database, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bgdb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("a.db")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return (try Database(path: url, migrations: [migration]), url)
    }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock(); private var values: [Int] = []
        func add(_ v: Int) { lock.lock(); values.append(v); lock.unlock() }
        var all: [Int] { lock.lock(); defer { lock.unlock() }; return values }
    }

    func testHundredEnqueuedWritesCommitInCallOrder() async throws {
        let (db, _) = try file()
        let seen = Log()
        try db.write { try $0.script("INSERT INTO t (id, n) VALUES (1, 0)") }
        db.observeCommits { [unowned db] in seen.add(Int((try? db.read { try $0.rows("SELECT n FROM t WHERE id = 1")[0][0] as? Int64 }) ?? -1)) }
        for i in 1...100 { db.enqueueWrite { try $0.script("UPDATE t SET n = \(i) WHERE id = 1") } }
        await db.pendingWritesFinished()
        let value = try db.read { try $0.rows("SELECT n FROM t WHERE id = 1")[0][0] as? Int64 }
        XCTAssertEqual(value, 100)
        XCTAssertEqual(seen.all, Array(1...100))
    }

    func testAReadAfterAnEnqueuedWriteSeesIt() async throws {
        for (db, _) in [try file(), (try memory(), URL(fileURLWithPath: "/"))] {
            db.enqueueWrite { try $0.script("INSERT INTO t (id, n) VALUES (7, 42)") }
            let n = try await db.readInBackground { try $0.rows("SELECT n FROM t WHERE id = 7")[0][0] as? Int64 }
            XCTAssertEqual(n, 42)
        }
    }

    func testTheCallerIsNotBlockedWhileTheWriteQueueIsBusy() async throws {
        let (db, _) = try file()
        db.enqueueWrite { _ in Thread.sleep(forTimeInterval: 0.3) }
        let start = Date()
        db.enqueueWrite { try $0.script("INSERT INTO t (id, n) VALUES (1, 1)") }
        let enqueue = Date().timeIntervalSince(start)
        let read = Task { try await db.readInBackground { _ in 1 } }
        let write = Task { try await db.writeInBackground { _ in 2 } }
        let launched = Date().timeIntervalSince(start)
        XCTAssertLessThan(enqueue, 0.005)
        XCTAssertLessThan(launched, 0.005)
        _ = try await (read.value, write.value)
        XCTAssertGreaterThan(Date().timeIntervalSince(start), 0.25)
    }

    func testAThrowingWriteRollsBackAndLaterWritesStillRun() async throws {
        let (db, _) = try file()
        struct Boom: Error {}
        let errors = Log()
        db.enqueueWrite({ try $0.script("INSERT INTO t (id, n) VALUES (1, 1)"); throw Boom() }, onError: { _ in errors.add(1) })
        db.enqueueWrite { try $0.script("INSERT INTO t (id, n) VALUES (2, 2)") }
        await db.pendingWritesFinished()
        XCTAssertEqual(errors.all, [1])
        let ids = try db.read { try $0.rows("SELECT id FROM t ORDER BY id").map { $0[0] as? Int64 } }
        XCTAssertEqual(ids, [2])
    }

    func testWaitForAllMakesQueuedWritesVisibleToANewDatabase() throws {
        let (db, url) = try file()
        db.enqueueWrite { try $0.script("INSERT INTO t (id, n) VALUES (1, 9)") }
        BackgroundIO.waitForAll()
        let other = try Database(path: url, migrations: [migration])
        XCTAssertEqual(try other.read { try $0.rows("SELECT n FROM t")[0][0] as? Int64 }, 9)
    }
}
