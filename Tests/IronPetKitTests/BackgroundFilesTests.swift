import XCTest
@testable import IronPetKit

final class BackgroundFilesTests: XCTestCase {
    func testTheLastOfThreeWritesWins() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bgf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("f.txt")
        let files = BackgroundFiles()
        for text in ["one", "two", "three"] { files.write(Data(text.utf8), to: url) }
        let read = await files.read(url)
        XCTAssertEqual(read.map { String(decoding: $0, as: UTF8.self) }, "three")
        files.waitForPendingWrites()
        XCTAssertEqual(try String(contentsOf: url), "three")
    }

    func testAnOlderPayloadNeverLandsAfterANewerOne() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bgf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("f.txt")
        let files = BackgroundFiles()
        var lastSeen = 0
        for round in 0..<20 {
            for n in 1...25 { files.write(Data("\(round * 25 + n)".utf8), to: url) }
            // Whatever is on disk while writes are still queued is never older than what an earlier look saw.
            if let text = try? String(contentsOf: url), let value = Int(text) {
                XCTAssertGreaterThanOrEqual(value, lastSeen)
                lastSeen = value
            }
        }
        files.waitForPendingWrites()
        XCTAssertEqual(try String(contentsOf: url), "500")
    }

    func testWaitForAllCoversFileWrites() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bgf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("g.txt")
        let files = BackgroundFiles()
        files.write(Data("kept".utf8), to: url)
        BackgroundIO.waitForAll()
        XCTAssertEqual(try String(contentsOf: url), "kept")
    }
}
