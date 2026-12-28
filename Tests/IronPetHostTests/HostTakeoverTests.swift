import Foundation
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit
@testable import IronPetKit

/// The first open of a folder the Swift app wrote, on made-up folders in a temporary directory.
final class HostTakeoverTests: XCTestCase {
    private var parent: URL!
    private var root: URL { parent.appendingPathComponent(".ironpet-test") }
    private var progressLines: [String] = []

    override func setUpWithError() throws {
        parent = FileManager.default.temporaryDirectory.appendingPathComponent("takeover-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: parent)
    }

    private func environment(copier: ((URL, URL) throws -> Void)? = nil, free: Int64 = .max, schema: Int = AppMigrations.latestVersion,
                             integrity: ((URL) throws -> Bool)? = nil) -> HostTakeover.Environment {
        var environment = HostTakeover.Environment.live
        if let copier { environment.copier = copier }
        environment.freeSpace = { _ in free }
        environment.knownSchema = schema
        environment.version = "9.9.9"
        if let integrity { environment.integrity = integrity }
        environment.now = { Date(timeIntervalSince1970: 1_800_000_000) }
        environment.progress = { _, _ in }
        return environment
    }

    /// A folder like the Swift app's: a database whose newest rows are still in the WAL, settings, a pet, a key, dashboards, and the
    /// files of a running instance. The returned database stays open so the WAL is not checkpointed.
    private func populate() throws -> Database {
        let database = try Database(path: root.appendingPathComponent("ironpet.db"), migrations: AppMigrations.all)
        try database.write { connection in
            try connection.script("CREATE TABLE IF NOT EXISTS probe (id INTEGER PRIMARY KEY, text TEXT)")
            for number in 0..<50 { try connection.execute("INSERT INTO probe (text) VALUES (?)", ["row \(number)"]) }
        }
        let files: [String: String] = [
            "config.json": "{\"voice\": {}}", "pets/ghost/pet.json": "{}", "remote/identity.key": "secret key bytes",
            "dashboards/one.json": "[1,2,3]", "automations/a.json": "{\"name\":\"a\"}",
            "instance.lock": "123", "port": "47321", "token": "t", "agent.sock": "",
        ]
        for (path, text) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: root.appendingPathComponent("remote/identity.key").path)
        return database
    }

    private func files(in folder: URL) -> [String: Data] {
        var result: [String: Data] = [:]
        for case let path as String in FileManager.default.enumerator(atPath: folder.path)! {
            let url = folder.appendingPathComponent(path)
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            if !isDirectory.boolValue { result[path] = (try? Data(contentsOf: url)) ?? Data() }
        }
        return result
    }

    private func assertNothingChanged(_ before: [String: Data], file: StaticString = #filePath, line: UInt = #line) {
        let after = files(in: root).filter { !$0.key.hasPrefix("ironpet.db") }
        XCTAssertEqual(after, before.filter { !$0.key.hasPrefix("ironpet.db") }, file: file, line: line)
        XCTAssertNil(after[HostTakeover.markerName], file: file, line: line)
        let siblings = try? FileManager.default.contentsOfDirectory(atPath: parent.path)
        XCTAssertEqual(siblings, [root.lastPathComponent], "a failed backup leaves nothing next to the folder", file: file, line: line)
    }

    // S1
    func testBackupHoldsEveryFileAndTheDatabaseIsConsistent() throws {
        let database = try populate()
        withExtendedLifetime(database) {}
        let backup = try XCTUnwrap(HostTakeover.prepare(root: root, environment: environment()))
        XCTAssertEqual(backup.lastPathComponent, ".ironpet-test-backup-" + {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            return formatter.string(from: Date(timeIntervalSince1970: 1_800_000_000))
        }())
        XCTAssertEqual(backup.deletingLastPathComponent().standardizedFileURL.path, parent.standardizedFileURL.path)
        let excluded: Set<String> = ["instance.lock", "port", "token", "agent.sock"]
        let source = files(in: root).filter { !excluded.contains($0.key) && !$0.key.hasPrefix("ironpet.db") && $0.key != HostTakeover.markerName }
        let copy = files(in: backup).filter { !$0.key.hasPrefix("ironpet.db") }
        XCTAssertEqual(copy, source, "every file, byte for byte")
        XCTAssertEqual(source.values.map(\.count).reduce(0, +), copy.values.map(\.count).reduce(0, +))
        let copied = backup.appendingPathComponent("ironpet.db")
        XCTAssertTrue(try DatabaseFile.passesIntegrityCheck(at: copied))
        let counts = try DatabaseFile.rowCounts(at: copied)
        XCTAssertEqual(counts, try DatabaseFile.rowCounts(at: root.appendingPathComponent("ironpet.db")))
        XCTAssertEqual(counts["probe"], 50)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.appendingPathComponent("ironpet.db-wal").path))
        for name in excluded { XCTAssertFalse(FileManager.default.fileExists(atPath: backup.appendingPathComponent(name).path), name) }
        // Modes are kept: the folder is private and so is the key.
        let folderMode = try FileManager.default.attributesOfItem(atPath: backup.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(folderMode?.intValue, 0o700)
        let keyMode = try FileManager.default.attributesOfItem(atPath: backup.appendingPathComponent("remote/identity.key").path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(keyMode?.intValue, 0o600)
        // The marker comes after the backup and names it.
        let marker = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(HostTakeover.markerName))) as? [String: Any]
        XCTAssertEqual(marker?["version"] as? String, "9.9.9")
        XCTAssertEqual(marker?["schema"] as? Int, AppMigrations.latestVersion)
        XCTAssertEqual(marker?["backup"] as? String, backup.path)
        XCTAssertNotNil(marker?["date"] as? String)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.path).filter { $0.hasSuffix(".partial") }, [])
    }

    func testBackupOfADatabaseTheSwiftAppClosedCleanly() throws {
        var database: Database? = try populate()
        database = nil
        _ = database
        let backup = try XCTUnwrap(HostTakeover.prepare(root: root, environment: environment()))
        XCTAssertEqual(try DatabaseFile.rowCounts(at: backup.appendingPathComponent("ironpet.db"))["probe"], 50)
    }

    // S2
    func testAFailingCopyLeavesNothingBehind() throws {
        let database = try populate()
        withExtendedLifetime(database) {}
        let before = files(in: root)
        struct Unreadable: Error {}
        XCTAssertThrowsError(try HostTakeover.prepare(root: root, environment: environment(copier: { _, _ in throw Unreadable() }))) {
            XCTAssertEqual(($0 as? HostTakeover.Failure)?.status, 4)
        }
        assertNothingChanged(before)
    }

    func testACopyThatFailsTheIntegrityCheckLeavesNothingBehind() throws {
        let database = try populate()
        withExtendedLifetime(database) {}
        let before = files(in: root)
        XCTAssertThrowsError(try HostTakeover.prepare(root: root, environment: environment(integrity: { _ in false }))) {
            let failure = $0 as? HostTakeover.Failure
            XCTAssertEqual(failure?.status, 4)
            XCTAssertTrue(failure?.message.contains("integrity") == true, failure?.message ?? "")
        }
        assertNothingChanged(before)
    }

    // S7
    func testTooLittleFreeSpaceFailsBeforeAnyCopy() throws {
        let database = try populate()
        withExtendedLifetime(database) {}
        let before = files(in: root)
        var copies = 0
        let size = before.filter { !["instance.lock", "port", "token", "agent.sock"].contains($0.key) && !$0.key.hasPrefix("ironpet.db-") }
            .values.map(\.count).reduce(0, +)
        XCTAssertThrowsError(try HostTakeover.prepare(root: root, environment: environment(copier: { _, _ in copies += 1 }, free: Int64(size)))) {
            XCTAssertEqual(($0 as? HostTakeover.Failure)?.status, 4)
            XCTAssertTrue(($0 as? HostTakeover.Failure)?.message.contains("free space") == true)
        }
        XCTAssertEqual(copies, 0)
        assertNothingChanged(before)
    }

    // S3
    func testNoBackupWhenTheMarkerExists() throws {
        let database = try populate()
        withExtendedLifetime(database) {}
        try Data("{}".utf8).write(to: root.appendingPathComponent(HostTakeover.markerName))
        XCTAssertNil(try HostTakeover.prepare(root: root, environment: environment()))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.path), [root.lastPathComponent])
    }

    // S4
    func testNoBackupForAFreshFolderAndTheMarkerComesWithItsData() throws {
        XCTAssertNil(try HostTakeover.prepare(root: root, environment: environment()))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        HostTakeover.markOpened(root: root, environment: environment())
        let marker = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent(HostTakeover.markerName))) as? [String: Any]
        XCTAssertEqual(marker?["schema"] as? Int, AppMigrations.latestVersion)
        XCTAssertTrue(marker?["backup"] is NSNull)
        XCTAssertNil(try HostTakeover.prepare(root: root, environment: environment()))
    }

    // S5
    func testNewerDataIsRefusedBeforeAnyBackup() throws {
        let database = try populate()
        let newer = AppMigrations.latestVersion + 1
        try database.write { try $0.script("PRAGMA user_version = \(newer)") }
        let before = files(in: root)
        XCTAssertThrowsError(try HostTakeover.prepare(root: root, environment: environment())) {
            let failure = $0 as? HostTakeover.Failure
            XCTAssertEqual(failure?.status, 5)
            XCTAssertEqual(failure?.message, "this data was written by a newer ironpet (schema \(newer), this server knows \(AppMigrations.latestVersion))")
        }
        assertNothingChanged(before)
    }
}
