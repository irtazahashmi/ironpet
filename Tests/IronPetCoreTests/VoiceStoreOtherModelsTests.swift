#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import XCTest
import IronPetKit
@testable import IronPetCore

/// A Mac and a Windows or Linux server can share one voice file or database. Each writes only the voices of its own embedding model and
/// leaves the other's rows as they are.
final class VoiceStoreOtherModelsTests: XCTestCase {
    private func embedding(_ axis: Int) -> [Float] {
        var vector = [Float](repeating: 0, count: 256)
        vector[axis] = 1
        return vector
    }

    func testAWriteKeepsTheRowsOfAnotherModelInAFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("voice-models-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let key = SymmetricKey(size: .bits256)
        let url = directory.appendingPathComponent("voices.enc")
        let mac = VoiceStore(url: url, key: { key }, modelId: "mac-model")
        let host = VoiceStore(url: url, key: { key }, modelId: "host-model")
        mac.enroll(name: "Ana", embedding: embedding(0), seconds: 30)
        host.enroll(name: "Marko", embedding: embedding(1), seconds: 30)
        host.enroll(name: "Marko", embedding: embedding(1), seconds: 30)
        XCTAssertEqual(mac.voices().map(\.name), ["Ana"])
        XCTAssertEqual(host.voices().map(\.name), ["Marko"])
        let marko = try XCTUnwrap(host.voices().first)
        XCTAssertNoThrow(try host.rename(id: marko.id, to: "Marko K"))
        host.forget(id: marko.id)
        XCTAssertEqual(mac.voices().map(\.name), ["Ana"], "the other model's voice survives rename and forget")
    }

    func testAWriteKeepsTheRowsOfAnotherModelInTheDatabase() throws {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        let key = SymmetricKey(size: .bits256)
        let mac = VoiceStore(database: database, key: { key }, modelId: "mac-model")
        let host = VoiceStore(database: database, key: { key }, modelId: "host-model")
        mac.enroll(name: "Ana", embedding: embedding(0), seconds: 30)
        host.enroll(name: "Marko", embedding: embedding(1), seconds: 30)
        XCTAssertEqual(mac.voices().map(\.name), ["Ana"])
        XCTAssertEqual(host.voices().map(\.name), ["Marko"])
        XCTAssertEqual(host.applySynced([], removing: [])?.dropped, [])
        XCTAssertEqual(mac.voices().map(\.name), ["Ana"])
    }
}
