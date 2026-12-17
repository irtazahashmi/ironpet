import XCTest
@testable import IronPetKit

final class StandaloneCompactionTests: XCTestCase {
    func testAStandaloneDatabaseFromBeforePruningIsCompactedOnceInTheBackground() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-standalone-compact-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent(StandaloneDatabase.fileName)
        let legacy = try Database(path: url, migrations: [])
        try legacy.vacuumIncremental(autoVacuum: 0)

        let phone = StandaloneDatabase(directory: folder)
        let deadline = Date().addingTimeInterval(10)
        func mode() -> Int64? { try? phone.database.write { try $0.rows("PRAGMA auto_vacuum").first?.first as? Int64 } }
        // The write queue is busy while the vacuum runs, so a write returns once it is done.
        while mode() != Database.incrementalAutoVacuum && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        let reopened = StandaloneDatabase(directory: folder)
        XCTAssertEqual(try reopened.database.read { try $0.rows("PRAGMA auto_vacuum").first?.first as? Int64 }, Database.incrementalAutoVacuum)
    }
}
