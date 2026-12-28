import Foundation
import XCTest
@testable import IronPetCore

#if !os(Windows)
/// `IronPetHost --schema-version` is what the Linux and Windows release builds read to set `IRONPET_SCHEMA` for the desktop app.
final class HostSchemaVersionTests: XCTestCase {
    func testPrintsTheLatestMigrationAndExitsWithoutOpeningTheFolder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("schema-version-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try HostProcess(root: root, arguments: ["--schema-version"])
        defer { host.stop() }
        let status = await host.exitStatus(within: 20)
        XCTAssertEqual(status, 0)
        XCTAssertEqual(host.text.trimmingCharacters(in: .whitespacesAndNewlines), String(AppMigrations.latestVersion))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(leftovers, [], "--schema-version must not create the lock, the database or a log")
    }
}
#endif
