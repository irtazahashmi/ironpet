#if canImport(WhisperKit)
import XCTest
@testable import IronPetKit

/// A speech model download that throws or is cancelled leaves no `.incomplete` file and no partial model folder (#1019).
final class WhisperDownloadFailureTests: XCTestCase {
    private struct Boom: Error {}
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-whisper-fail-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func store() -> WhisperModelStore {
        WhisperModelStore(model: .whisperLargeV3, variant: "test-variant", folderName: "test", rootOverride: root)
    }

    /// Writes what the real downloader writes before it stops: a half file named `.incomplete` inside a model folder.
    private func leavePartialFiles(_ store: WhisperModelStore) throws {
        let folder = store.root.appendingPathComponent("models/argmaxinc/whisperkit-coreml/test-variant/AudioEncoder.mlmodelc")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("half".utf8).write(to: folder.appendingPathComponent("weights.bin.incomplete"))
    }

    private func leftovers() -> [String] {
        ((FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects as? [URL]) ?? [])
            .map(\.lastPathComponent).filter { $0.hasSuffix(".incomplete") }
    }

    func testAThrownDownloadLeavesNothingBehind() async throws {
        let store = store()
        do {
            try await store.download(progress: { _ in }) { store, _ in
                try self.leavePartialFiles(store)
                XCTAssertEqual(self.leftovers().count, 1)
                throw Boom()
            }
            XCTFail("the download should throw")
        } catch is Boom {}
        XCTAssertEqual(leftovers(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path), "the partial model folder is gone")
    }

    func testACancelledDownloadLeavesNothingBehind() async throws {
        let store = store()
        let started = expectation(description: "the download started")
        let task = Task {
            try await store.download(progress: { _ in }) { store, _ in
                try self.leavePartialFiles(store)
                started.fulfill()
                while true { try await Task.sleep(nanoseconds: 10_000_000) }
            }
        }
        await fulfillment(of: [started], timeout: 5)
        task.cancel()
        do {
            try await task.value
            XCTFail("the download should be cancelled")
        } catch is CancellationError {}
        XCTAssertEqual(leftovers(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testADownloaderThatSwallowsTheCancelStillCleansUp() async throws {
        let store = store()
        let started = expectation(description: "the download started")
        let task = Task {
            try await store.download(progress: { _ in }) { store, _ in
                try self.leavePartialFiles(store)
                started.fulfill()
                while !Task.isCancelled { try? await Task.sleep(nanoseconds: 10_000_000) }
            }
        }
        await fulfillment(of: [started], timeout: 5)
        task.cancel()
        _ = try? await task.value
        XCTAssertEqual(leftovers(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }
}
#endif
