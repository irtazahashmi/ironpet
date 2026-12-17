import XCTest
import IronPetKit
@testable import IronPetCore

/// Pruning of replaced dashboard changes (#1019). A node deletes a `set` change of a dashboard field only when a newer version of that
/// field exists, and never deletes a node's highest sequence, so no vector goes down and no peer asks for the history again.
final class SyncPruneTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func macDatabase() throws -> Database { try Database(path: nil, migrations: AppMigrations.all) }

    private func phoneDatabase() throws -> Database {
        try Database(path: nil, migrations: NodeIdentity.migrations + [.init(561, "sync", sql: SyncLog.schema)])
    }

    private func setField(_ database: Database, value: String, at offset: Double) throws {
        try setField(database, "board", "storage", value, at: offset)
    }

    private func setField(_ database: Database, _ id: String, _ field: String, _ value: String, at offset: Double) throws {
        try database.write { db in
            try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.dashboard, id: id, fields: [(field, value)]), agent: nil,
                            now: start.addingTimeInterval(offset))
        }
    }

    private func prune(_ database: Database, id: String? = nil) throws -> Int {
        try database.write { try SyncLog.pruneReplacedDashboards($0, id: id) }
    }

    private func vectors(_ database: Database) throws -> [SyncStream: SyncVector] {
        try database.read { db in Dictionary(uniqueKeysWithValues: try SyncStream.allCases.map { ($0, try SyncExchange.vector(db, stream: $0)) }) }
    }

    private func count(_ database: Database, _ field: String? = nil) throws -> Int {
        try database.read { db in
            Int(try db.rows("SELECT COUNT(*) FROM sync_changes WHERE record_type = 'dashboard' AND (? IS NULL OR field = ?)", [field, field])
                .first?.first as? Int64 ?? 0)
        }
    }

    private func versions(_ database: Database) throws -> [String] {
        try database.read { db in
            try db.rows("SELECT record_id, field, version, value FROM sync_versions ORDER BY 1, 2").map { $0.map { "\($0 ?? "nil")" }.joined(separator: "|") }
        }
    }

    private func value(_ database: Database, _ field: String = "storage") throws -> String? {
        try database.read {
            (try $0.rows("SELECT value FROM sync_versions WHERE record_type = 'dashboard' AND record_id = 'board' AND field = ?", [field]).first?.first as? String)
                .flatMap { SyncLog.value($0) as? String }
        }
    }

    private func pull(from source: Database, into target: Database) throws -> Int {
        let page = try source.read { try SyncExchange.page($0, since: try target.read { try SyncExchange.vector($0) }, limit: 1000) }
        try target.write { _ = try SyncLog.merge($0, page.changes) }
        return page.changes.count
    }

    /// Syncs both ways until neither has anything to send. Returns the changes of the last round, which is 0 once they have converged.
    private func settle(_ a: Database, _ b: Database) throws -> Int {
        var last = 0
        for _ in 0..<4 { last = try pull(from: a, into: b) + pull(from: b, into: a) }
        return last
    }

    // S1
    func testFiftyVersionsKeepOnlyTheNewest() throws {
        let node = try macDatabase()
        try setField(node, "title-first", "title", "T", at: 0)
        for index in 0..<50 { try setField(node, value: "{\"n\":\(index)}", at: Double(index + 1)) }
        let before = try versions(node)
        XCTAssertEqual(try count(node, "storage"), 50)

        XCTAssertEqual(try prune(node), 49)

        XCTAssertEqual(try count(node, "storage"), 1)
        XCTAssertEqual(try value(node), "{\"n\":49}")
        XCTAssertEqual(try versions(node), before, "sync_versions is not touched")
        XCTAssertEqual(try count(node, "title"), 1, "a field with one version keeps it")
        XCTAssertEqual(try prune(node), 0, "a second run has nothing to do")
    }

    func testTombstonesAndAppendsAreKept() throws {
        let node = try macDatabase()
        for index in 0..<3 { try setField(node, value: "v\(index)", at: Double(index)) }
        try node.write { db in
            try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.automation, id: "auto", fields: [("title", "a")],
                                                 entries: [(field: "runs", entry: "run_1", value: "1"), (field: "runs", entry: "run_1", value: "2")]),
                            agent: nil, now: start)
            try SyncLog.logDelete(db, SyncLog.dashboard, "board", agent: nil, now: start.addingTimeInterval(10))
        }
        let others = try node.read { try $0.rows("SELECT COUNT(*) FROM sync_changes WHERE record_type <> 'dashboard' OR field = ''").first?.first as? Int64 }
        _ = try prune(node)
        XCTAssertEqual(try node.read { try $0.rows("SELECT COUNT(*) FROM sync_changes WHERE record_type <> 'dashboard' OR field = ''").first?.first as? Int64 }, others)
        XCTAssertEqual(try node.read { try $0.rows("SELECT COUNT(*) FROM sync_changes WHERE field = '' AND op = 'delete'").first?.first as? Int64 }, 1)
    }

    // S4
    func testNoVectorChangesWhenTheHighestRowIsReplaced() throws {
        let a = try macDatabase(), b = try phoneDatabase()
        for index in 0..<4 { try setField(a, value: "a\(index)", at: Double(index)) }
        try setField(a, "other", "storage", "other board", at: 1)
        // B's newer write replaces A's newest row of `board`, which is not A's highest row. A then writes `view` of the same board
        // with an old clock and B replaces that too, so A's highest row is a replaced one.
        try setField(a, "board", "view", "old view", at: 2)
        try setField(b, "board", "view", "new view", at: 50)
        try setField(b, "board", "storage", "from B", at: 51)
        _ = try pull(from: b, into: a)
        let before = try vectors(a)

        XCTAssertGreaterThan(try prune(a), 0)

        XCTAssertEqual(try vectors(a), before)
        XCTAssertEqual(try value(a), "from B")
        XCTAssertEqual(try value(a, "view"), "new view")
    }

    // S2
    func testAPeerThatWasOfflineForLongEndsWithTheSameValues() throws {
        let a = try macDatabase(), b = try phoneDatabase()
        for index in 0..<30 { try setField(a, value: "a\(index)", at: Double(index)) }
        try setField(a, "board", "view", "view 1", at: 31)
        try setField(a, "board", "view", "view 2", at: 32)
        // B has seen only the first few changes.
        let early = Array(try a.read { try SyncExchange.page($0, since: [:], limit: 1000) }.changes.filter { $0.recordType == SyncLog.dashboard }.prefix(3))
        try b.write { _ = try SyncLog.merge($0, early) }
        XCTAssertEqual(early.count, 3)
        XCTAssertEqual(try value(b), "a2")

        XCTAssertGreaterThan(try prune(a), 0)

        XCTAssertGreaterThan(try pull(from: a, into: b), 0)
        XCTAssertEqual(try value(b), try value(a))
        XCTAssertEqual(try value(b, "view"), "view 2")
        XCTAssertEqual(try value(b), "a29")
        XCTAssertEqual(try pull(from: a, into: b), 0, "a second sync sends nothing")
        XCTAssertEqual(try pull(from: b, into: a), 0)
    }

    // S3
    func testAnOfflineEditAndALaterPrunedEditConvergeOnTheLaterWrite() throws {
        for aIsLater in [true, false] {
            let a = try macDatabase(), b = try phoneDatabase()
            try setField(a, value: "base", at: 0)
            _ = try pull(from: a, into: b)
            try setField(b, value: "edited on B", at: aIsLater ? 100 : 300)
            for index in 0..<10 { try setField(a, value: "a\(index)", at: aIsLater ? 200 + Double(index) : 10 + Double(index)) }
            _ = try prune(a)

            XCTAssertEqual(try settle(a, b), 0, "the nodes stop sending")

            let winner = aIsLater ? "a9" : "edited on B"
            XCTAssertEqual(try value(a), winner)
            XCTAssertEqual(try value(b), winner)
        }
    }

    // S6
    func testChangesAppliedFromAPeerArePrunedGoingForward() throws {
        let a = try macDatabase(), b = try phoneDatabase()
        try setField(a, value: "base", at: 0)
        for round in 0..<5 {
            for index in 0..<20 { try setField(b, value: "b\(round)-\(index)", at: Double(10 + round * 20 + index)) }
            let page = try b.read { try SyncExchange.page($0, since: try a.read { try SyncExchange.vector($0) }, limit: 1000) }
            try a.write { _ = try SyncLog.apply($0, page.changes, now: start.addingTimeInterval(1000)) }
        }
        XCTAssertLessThanOrEqual(try count(a, "storage"), 3, "100 versions arrived, the replaced ones are gone")
        XCTAssertEqual(try value(a), "b4-19")
    }

    func testAWriteThatLogsADashboardKeepsTheLogShort() throws {
        let node = try macDatabase()
        for index in 0..<40 {
            try node.write { db in
                try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.dashboard, id: "board", fields: [("storage", "v\(index)")]), agent: nil,
                                now: start.addingTimeInterval(Double(index)))
                try SyncLog.pruneReplacedDashboards(db, id: "board")
            }
        }
        XCTAssertLessThanOrEqual(try count(node, "storage"), 2)
    }

    // S5
    /// A database file made before incremental auto-vacuum: the mode is none and the schema is the app's.
    private func legacyDatabaseFile(in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent("ironpet.db")
        let database = try Database(path: url, migrations: [])
        try database.vacuumIncremental(autoVacuum: 0)
        return url
    }

    private func diskBytes(_ url: URL) -> Int {
        ["", "-wal"].reduce(0) { total, suffix in
            // The size is an Int on Apple platforms and a UInt64 elsewhere.
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path + suffix))?[.size]
            return total + ((size as? UInt64).map { Int($0) } ?? (size as? Int) ?? 0)
        }
    }

    func testAnExistingLargeDatabaseIsPrunedOnceAndShrinks() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-prune-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try legacyDatabaseFile(in: folder)
        let payload = String(repeating: "x", count: 2000)
        do {
            let database = try Database(path: url, migrations: AppMigrations.all)
            try database.write { db in
                for index in 0..<3000 {
                    try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.dashboard, id: "board-\(index % 3)", fields: [("storage", "\(index) \(payload)")]),
                                    agent: nil, now: start.addingTimeInterval(Double(index)))
                }
            }
            database.checkpoint()
        }
        let big = diskBytes(url)
        XCTAssertGreaterThan(big, 5_000_000)

        let database = try Database(path: url, migrations: AppMigrations.all)
        XCTAssertEqual(try database.read { try $0.rows("PRAGMA auto_vacuum").first?.first as? Int64 }, 0)
        var runs = 0
        database.compactHistory { runs += 1; return try SyncLog.pruneReplacedDashboards($0, limit: 1000) }

        let chunks = runs
        XCTAssertGreaterThan(chunks, 1, "the prune ran in several short transactions")
        XCTAssertLessThan(diskBytes(url), big / 10, "the freed pages went back to the file system")
        XCTAssertEqual(try count(database, "storage"), 3)
        // A new connection reads the header the vacuum wrote.
        let reopened = try Database(path: url, migrations: AppMigrations.all)
        XCTAssertEqual(try reopened.read { try $0.rows("PRAGMA auto_vacuum").first?.first as? Int64 }, Database.incrementalAutoVacuum)
        reopened.compactHistory { _ in runs += 1; return 0 }

        XCTAssertEqual(runs, chunks, "it does not run again")
    }

    func testANewDatabaseStartsIncremental() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-prune-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = try Database(path: folder.appendingPathComponent("ironpet.db"), migrations: AppMigrations.all)
        XCTAssertEqual(try database.read { try $0.rows("PRAGMA auto_vacuum").first?.first as? Int64 }, Database.incrementalAutoVacuum)
        var runs = 0
        database.compactHistory { _ in runs += 1; return 0 }
        XCTAssertEqual(runs, 0)
    }

    func testAFailedPruneRollsBackAndTheDatabaseStillWorks() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-prune-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = try Database(path: try legacyDatabaseFile(in: folder), migrations: AppMigrations.all)
        try setField(database, value: "keep", at: 0)
        database.compactHistory { db in
            try db.execute("DELETE FROM sync_changes")
            throw Database.Failure(message: "boom")
        }
        XCTAssertEqual(try count(database, "storage"), 1)
        XCTAssertEqual(try database.read { try $0.rows("PRAGMA auto_vacuum").first?.first as? Int64 }, 0, "it tries again next launch")
    }
}
