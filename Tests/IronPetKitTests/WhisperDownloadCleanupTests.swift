import XCTest
@testable import IronPetKit

final class WhisperDownloadCleanupTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-whisper-\(UUID().uuidString)")
        let model = root.appendingPathComponent("models/argmaxinc/whisperkit-coreml/variant/AudioEncoder.mlmodelc")
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: model.appendingPathComponent("weights.bin"))
        try Data("b".utf8).write(to: model.appendingPathComponent("weights2.bin.incomplete"))
        let cache = root.appendingPathComponent("models/argmaxinc/whisperkit-coreml/.cache/huggingface/download")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Data("c".utf8).write(to: cache.appendingPathComponent("x.incomplete"))
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func incompleteFiles() -> [String] {
        let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        return (walker?.allObjects as? [URL] ?? []).map(\.lastPathComponent).filter { $0.hasSuffix(".incomplete") }
    }

    func testAModelThatIsWholeLosesOnlyItsIncompleteFiles() {
        XCTAssertEqual(incompleteFiles().count, 2)
        WhisperDownloadCleanup.clean(root: root, isWhole: true)
        XCTAssertEqual(incompleteFiles(), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("models/argmaxinc/whisperkit-coreml/variant/AudioEncoder.mlmodelc/weights.bin").path))
    }

    func testAModelThatIsNotWholeLosesItsFolder() {
        WhisperDownloadCleanup.clean(root: root, isWhole: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testAMissingFolderIsFine() {
        WhisperDownloadCleanup.clean(root: root.appendingPathComponent("nope"), isWhole: false)
        XCTAssertEqual(WhisperDownloadCleanup.removeIncompleteFiles(in: root.appendingPathComponent("nope")), 0)
    }
}
