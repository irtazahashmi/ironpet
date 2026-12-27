import XCTest
import IronPetKit
@testable import IronPetCore

// The file tools run only on a Mac and take POSIX paths (absolute or ~/), so the Windows build does not run these tests: its temp folder is C:/...
#if !os(Windows)
/// The file tools of a Mac with "Run commands and change files on this Mac" on (#1250), without a server.
final class RemoteFileToolsTests: XCTestCase {
    private var folder: URL!
    private let ledger = RemoteReadLedger()
    private let device = "dev-1"

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-file-tools-\(UUID().uuidString)").resolvingSymlinksInPath()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { [folder] in try? FileManager.default.removeItem(at: folder!) }
    }

    private func make(_ name: String, _ text: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func ok(_ result: Result<String, RemoteFailure>, file: StaticString = #filePath, line: UInt = #line) -> String {
        switch result {
        case .success(let text): return text
        case .failure(let failure): XCTFail("failed: \(failure.message)", file: file, line: line); return ""
        }
    }

    private func message(_ result: Result<String, RemoteFailure>, file: StaticString = #filePath, line: UInt = #line) -> String {
        switch result {
        case .success(let text): XCTFail("succeeded: \(text)", file: file, line: line); return ""
        case .failure(let failure): return failure.message
        }
    }

    private func read(_ url: URL, _ extra: [String: Any] = [:]) -> Result<String, RemoteFailure> {
        RemoteFileTools.read(["path": url.path].merging(extra) { a, _ in a }, device: device, ledger: ledger)
    }

    private func edit(_ url: URL, _ old: String, _ new: String, all: Bool? = nil) -> Result<String, RemoteFailure> {
        var arguments: [String: Any] = ["path": url.path, "old_text": old, "new_text": new]
        if let all { arguments["replace_all"] = all }
        return RemoteFileTools.edit(arguments, device: device, ledger: ledger)
    }

    // MARK: S4

    func testAnEditAfterAChangeOnDiskFailsAndLeavesTheFileAsItIs() throws {
        let url = try make("a.txt", "one\ntwo\n")
        _ = ok(read(url))
        try "one\ntwo\nthree\n".write(to: url, atomically: true, encoding: .utf8)
        let before = try Data(contentsOf: url)
        XCTAssertTrue(message(edit(url, "one", "1")).contains("changed since you read it"))
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    func testAnEditOfAFileThatWasNeverReadFails() throws {
        let url = try make("b.txt", "one\n")
        XCTAssertTrue(message(edit(url, "one", "1")).contains("read"))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "one\n")
    }

    func testAnEditNeedsTheTextOnceUnlessReplaceAll() throws {
        let url = try make("c.txt", "a b a\n")
        _ = ok(read(url))
        XCTAssertTrue(message(edit(url, "zzz", "y")).contains("not found"))
        XCTAssertTrue(message(edit(url, "a", "x")).contains("2 times"))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "a b a\n")
        _ = ok(edit(url, "a", "x", all: true))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "x b x\n")
    }

    func testASuccessfulEditNeedsNoSecondReadAndAFreshReadAfterAChangeWorks() throws {
        let url = try make("d.txt", "alpha\nbeta\n")
        _ = ok(read(url))
        _ = ok(edit(url, "alpha", "ALPHA"))
        _ = ok(edit(url, "beta", "BETA"))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "ALPHA\nBETA\n")
        try "ALPHA\nBETA\nC\n".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertTrue(message(edit(url, "C", "c")).contains("changed since"))
        _ = ok(read(url))
        _ = ok(edit(url, "C", "c"))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "ALPHA\nBETA\nc\n")
    }

    func testAnotherDeviceHasToReadForItself() throws {
        let url = try make("e.txt", "x\n")
        _ = ok(read(url))
        let other = RemoteFileTools.edit(["path": url.path, "old_text": "x", "new_text": "y"], device: "dev-2", ledger: ledger)
        XCTAssertTrue(message(other).contains("read"))
    }

    // MARK: S5

    func testReadReturnsALineRangeWithAHeader() throws {
        let url = try make("lines.txt", (1...10).map { "line \($0)" }.joined(separator: "\n") + "\n")
        XCTAssertEqual(ok(read(url, ["offset": 3, "limit": 2])), "lines 3-4 of 10\nline 3\nline 4")
        XCTAssertEqual(ok(read(url)).hasPrefix("lines 1-10 of 10\nline 1\n"), true)
        XCTAssertTrue(message(read(url, ["offset": 11])).contains("past the end"))
    }

    func testReadRefusesABinaryFileAndARelativePath() throws {
        let url = folder.appendingPathComponent("blob.bin")
        try Data([0x01, 0x00, 0x02]).write(to: url)
        XCTAssertTrue(message(read(url)).contains("binary"))
        XCTAssertTrue(message(RemoteFileTools.read(["path": "notes.txt"], device: device, ledger: ledger)).contains("absolute"))
    }

    func testReadCutsAtTheReplyLimit() throws {
        let url = try make("big.txt", String(repeating: "x", count: RemoteFileTools.maxReplyBytes + 100) + "\n")
        let text = ok(read(url))
        XCTAssertTrue(text.contains("cut at 256 KiB"))
        XCTAssertLessThan(text.utf8.count, RemoteFileTools.maxReplyBytes + 200)
    }

    func testWriteCreatesParentFoldersAndKeepsThroughASymlink() throws {
        let target = try make("real/target.txt", "old")
        let link = folder.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        _ = ok(RemoteFileTools.write(["path": link.path, "content": "new"], device: device, ledger: ledger))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "new")
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: link.path))
        let deep = folder.appendingPathComponent("a/b/c.txt")
        _ = ok(RemoteFileTools.write(["path": deep.path, "content": "deep"], device: device, ledger: ledger))
        XCTAssertEqual(try String(contentsOf: deep, encoding: .utf8), "deep")
        // The write counts as a read of what it wrote.
        _ = ok(edit(deep, "deep", "deeper"))
    }

    func testListShowsTypeSizeAndModifiedAndHonoursDepth() throws {
        _ = try make("top.txt", "12345")
        _ = try make("sub/inner.txt", "x")
        let flat = ok(RemoteFileTools.list(["path": folder.path]))
        XCTAssertTrue(flat.contains("f 5 ") && flat.contains(" top.txt"))
        XCTAssertTrue(flat.contains("d - ") && flat.contains(" sub/"))
        XCTAssertFalse(flat.contains("inner.txt"))
        XCTAssertTrue(ok(RemoteFileTools.list(["path": folder.path, "depth": 2])).contains(" sub/inner.txt"))
    }

    func testListCutsAtTheEntryLimit() throws {
        for index in 0..<(RemoteFileTools.maxListEntries + 5) { _ = try make("many/f\(index).txt", "") }
        let text = ok(RemoteFileTools.list(["path": folder.appendingPathComponent("many").path]))
        XCTAssertEqual(text.components(separatedBy: "\n").count, RemoteFileTools.maxListEntries + 1)
        XCTAssertTrue(text.hasSuffix("entries; list a deeper folder]"))
    }

    func testSearchFindsAPatternWithPathAndLineAndSkipsGitAndBinaryFiles() throws {
        let hit = try make("src/a.swift", "let x = 1\nfunc Needle() {}\n")
        _ = try make("src/b.txt", "needle in text\n")
        _ = try make(".git/config", "needle in git\n")
        try Data([0x00, 0x6E, 0x65, 0x65, 0x64, 0x6C, 0x65]).write(to: folder.appendingPathComponent("bin.dat"))
        let all = ok(RemoteFileTools.search(["pattern": "needle", "path": folder.path, "ignore_case": true]))
        XCTAssertTrue(all.contains("\(hit.path):2: func Needle() {}"))
        XCTAssertTrue(all.contains("b.txt:1: needle in text"))
        XCTAssertFalse(all.contains(".git"))
        XCTAssertFalse(all.contains("bin.dat"))
        XCTAssertEqual(ok(RemoteFileTools.search(["pattern": "needle", "path": folder.path])), "\(folder.path)/src/b.txt:1: needle in text")
        let swiftOnly = ok(RemoteFileTools.search(["pattern": "needle", "path": folder.path, "glob": "*.swift", "ignore_case": true]))
        XCTAssertTrue(swiftOnly.contains("a.swift") && !swiftOnly.contains("b.txt"))
        let deep = ok(RemoteFileTools.search(["pattern": "needle", "path": folder.path, "glob": "**/*.txt", "ignore_case": true]))
        XCTAssertTrue(deep.contains("b.txt") && !deep.contains("a.swift"))
        let top = ok(RemoteFileTools.search(["pattern": "needle", "path": folder.appendingPathComponent("src").path, "glob": "**/*.txt"]))
        XCTAssertTrue(top.contains("b.txt:1"))
        XCTAssertTrue(message(RemoteFileTools.search(["pattern": "(", "path": folder.path])).contains("regular expression"))
    }

    func testSearchCutsAtTheMatchLimit() throws {
        _ = try make("m.txt", String(repeating: "hit\n", count: RemoteFileTools.maxMatches + 10))
        let text = ok(RemoteFileTools.search(["pattern": "hit", "path": folder.path]))
        XCTAssertEqual(text.components(separatedBy: "\n").count, RemoteFileTools.maxMatches + 1)
        XCTAssertTrue(text.contains("cut at 200 matches"))
    }
}
#endif
