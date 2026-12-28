import XCTest
@testable import IronPetCore

/// The server keeps settings of `config.json` that this build does not know. The Mac app's store does not.
@MainActor
final class ConfigUnknownKeysTests: XCTestCase {
    private var folder: URL!
    private var file: URL { folder.appendingPathComponent("config.json") }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("config-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"future": 1, "voice": {"futureKey": true}, "shortcuts": {"a": "b"}}"#.utf8).write(to: file)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    private func json() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    }

    func testServerKeepsUnknownKeysAtEveryLevel() async throws {
        let store = ConfigStore(file: file, keepsUnknownKeys: true)
        let api = SettingsAPI(store: store)
        try api.set(key: "pet.name", value: "Boo")
        let saved = try json()
        XCTAssertEqual(saved["future"] as? Int, 1)
        XCTAssertEqual((saved["voice"] as? [String: Any])?["futureKey"] as? Bool, true)
        XCTAssertEqual((saved["pet"] as? [String: Any])?["name"] as? String, "Boo")
        XCTAssertEqual(Config.load(from: file).config.pet.name, "Boo")
    }

    func testAnOptionalSettingSetBackToNilIsRemoved() async throws {
        let store = ConfigStore(file: file, keepsUnknownKeys: true)
        store.update { $0.pet.sprite = "/x.png" }
        XCTAssertEqual((try json()["pet"] as? [String: Any])?["sprite"] as? String, "/x.png")
        store.update { $0.pet.sprite = nil }
        XCTAssertNil((try json()["pet"] as? [String: Any])?["sprite"])
        XCTAssertEqual(try json()["future"] as? Int, 1)
    }

    func testTheMacStoreWritesAsBefore() async throws {
        let store = ConfigStore(file: file)
        try SettingsAPI(store: store).set(key: "pet.name", value: "Boo")
        let saved = try json()
        XCTAssertNil(saved["future"])
        XCTAssertNil((saved["voice"] as? [String: Any])?["futureKey"])
        XCTAssertEqual((saved["pet"] as? [String: Any])?["name"] as? String, "Boo")
    }
}
