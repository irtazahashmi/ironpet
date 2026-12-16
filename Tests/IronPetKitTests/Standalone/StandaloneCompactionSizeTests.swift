import XCTest
@testable import IronPetKit
#if canImport(SQLite3)
import SQLite3

/// The phone's `standalone.db` from before pruning shrinks when the phone opens it (#1019).
final class StandaloneCompactionSizeTests: XCTestCase {
    private func diskBytes(_ url: URL) -> Int {
        ["", "-wal"].reduce(0) { $0 + ((try? FileManager.default.attributesOfItem(atPath: url.path + $1)[.size] as? Int) ?? 0) }
    }

    func testAStandaloneDatabaseWithThousandsOfReplacedDashboardChangesShrinks() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-standalone-size-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent(StandaloneDatabase.fileName)
        // A file that already has a table was made before incremental auto-vacuum.
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(handle, "CREATE TABLE legacy_marker(x)", nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)

        let payload = String(repeating: "x", count: 2000)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        do {
            let database = try Database(path: url, migrations: StandaloneDatabase.migrations)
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

        // The phone opens it, which prunes and shrinks it in the background.
        let phone = StandaloneDatabase(directory: folder)
        let deadline = Date().addingTimeInterval(20)
        func replaced() -> Int64 {
            ((try? phone.database.read { try $0.rows("SELECT COUNT(*) FROM sync_changes WHERE field = 'storage'").first?.first as? Int64 }) ?? nil) ?? -1
        }
        while replaced() != 3 && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertEqual(replaced(), 3)
        // A write returns once the vacuum that follows the prune is done.
        _ = try? phone.database.write { _ in }
        phone.database.checkpoint()
        XCTAssertLessThan(diskBytes(url), big / 10)
        let reopened = try Database(path: url, migrations: StandaloneDatabase.migrations)
        XCTAssertEqual(try reopened.read { try $0.rows("PRAGMA auto_vacuum").first?.first as? Int64 }, Database.incrementalAutoVacuum)
    }
}
#endif
