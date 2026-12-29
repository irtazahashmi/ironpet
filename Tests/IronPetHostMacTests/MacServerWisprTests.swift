import SQLite3
import XCTest
import IronPetHostKit
@testable import IronPetCore
@testable import IronPetServer
@testable import IronPetMacServer

/// A made-up Wispr Flow history in a temporary file, and a made-up bundle id for the app the dictations are addressed to.
final class MacServerWisprTests: XCTestCase {
    static let app = "ai.ironpet.test1289"

    private func makeHistory(_ rows: [(app: String, pasted: String, formatted: String, asr: String)]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("wispr-\(UUID().uuidString).sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        sqlite3_exec(db, "CREATE TABLE History (app TEXT, pastedText TEXT, formattedText TEXT, asrText TEXT)", nil, nil, nil)
        for row in rows {
            let sql = "INSERT INTO History VALUES ('\(row.app)', '\(row.pasted)', '\(row.formatted)', '\(row.asr)')"
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testOnlyEntriesAddressedToTheAppComeBackOnce() throws {
        let url = try makeHistory([
            ("com.other.app", "elsewhere", "", ""),
            (Self.app, "first words", "", ""),
            (Self.app, "", "", "  raw words  "),
            (Self.app, "", "", "   "),
        ])
        let history = WisprHistory(database: url)
        XCTAssertTrue(history.isAvailable)
        let found = history.dictations(after: 0, app: Self.app)
        XCTAssertEqual(found.texts, ["first words", "raw words"])
        XCTAssertEqual(found.cursor, 4)
        let again = history.dictations(after: found.cursor, app: Self.app)
        XCTAssertEqual(again.texts, [])
        XCTAssertEqual(again.cursor, 4)
    }

    func testTheBaselineSkipsWhatWasSaidBefore() throws {
        let url = try makeHistory([(Self.app, "old", "", "")])
        let history = WisprHistory(database: url)
        XCTAssertEqual(history.newestRow(), 1)
        XCTAssertEqual(history.dictations(after: history.newestRow(), app: Self.app).texts, [])
    }

    func testAMissingHistoryIsNotAvailable() {
        let history = WisprHistory(database: URL(fileURLWithPath: "/nonexistent/flow.sqlite"))
        XCTAssertFalse(history.isAvailable)
        XCTAssertEqual(history.newestRow(), 0)
        XCTAssertEqual(history.dictations(after: 0, app: Self.app).texts, [])
    }

    func testOnlyIronPetBundleIdsMayBeRead() {
        XCTAssertTrue(RemoteServer.isIronPetBundleID("ai.ironpet.desktop"))
        XCTAssertTrue(RemoteServer.isIronPetBundleID("dev.ironpet.app"))
        XCTAssertFalse(RemoteServer.isIronPetBundleID("com.apple.Safari"))
        XCTAssertFalse(RemoteServer.isIronPetBundleID("ai.ironpet.x' OR '1'='1"))
    }

    func testTheWisprExtensionIsRegistered() async throws {
        await MainActor.run { XCTAssertTrue(MacHostExtras.extensions.contains { $0.name == "wispr" }) }
    }
}
