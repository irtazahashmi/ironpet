import XCTest
import IronPetKit
@testable import IronPetCore
@testable import IronPetHostKit

/// The host leaves the desktop apps' old Application Support folder alone (S12).
final class HostLegacyFolderTests: XCTestCase {
    func testTheHostPassesNoLegacyFolderToTheMigration() async throws {
        XCTAssertNil(HostApp.legacyAppSupport)
    }

    func testMigrationWithoutALegacyFolderTouchesNeitherFileNorWritesConfigNorAddsAPeer() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("ironpet-host-legacy-\(UUID().uuidString)")
        let root = dir.appendingPathComponent("ironpet", isDirectory: true)
        let appSupport = dir.appendingPathComponent("AppSupport/IronPet", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.createDirectory(at: appSupport, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let pairing = appSupport.appendingPathComponent("desktop-pairing.json")
        let settings = appSupport.appendingPathComponent("desktop-settings.json")
        let pairingText = #"{"base_url":"https://127.0.0.1:47380","device_id":"dev-1"}"#
        let settingsText = #"{"sidebar_collapsed":true,"theme":"dark"}"#
        try Data(pairingText.utf8).write(to: pairing)
        try Data(settingsText.utf8).write(to: settings)

        let database = try Database(path: root.appendingPathComponent("ironpet.db"), migrations: AppMigrations.all)
        let report = StorageMigration.run(
            root: root, appSupport: HostApp.legacyAppSupport, defaults: nil, database: database,
            chatState: ChatStateStore(database: database), writingStyle: WritingStyleStore(database: database))

        XCTAssertEqual(try String(contentsOf: pairing, encoding: .utf8), pairingText)
        XCTAssertEqual(try String(contentsOf: settings, encoding: .utf8), settingsText)
        XCTAssertFalse(report.migratedDesktopSettings)
        XCTAssertFalse(report.migratedDesktopPairing)
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("config.json").path))
        let peers = try database.read { db in try db.rows("SELECT 1 FROM sync_peers") }
        XCTAssertTrue(peers.isEmpty)
    }
}
