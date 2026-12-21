import XCTest

/// Tests get their `UserDefaults` suites from `makeTestDefaults`, so nothing lands in `~/Library/Preferences`. The scan reads every
/// `.swift` file under `Tests/` and allows a suite to be opened by name only inside the `TestDefaults.swift` files, with no
/// exceptions. This file builds the needle from two pieces so that it does not match itself.
final class TestDefaultsIsolationTests: XCTestCase {
    static let needle = "UserDefaults(" + "suiteName:"

    struct Violation: Equatable, CustomStringConvertible {
        var file: String
        var line: Int
        var description: String {
            "\(file):\(line): opens a suite by name. Use makeTestDefaults (or TestDefaults.reopen) from TestDefaults.swift"
        }
    }

    static func violations(in text: String, file: String) -> [Violation] {
        if (file as NSString).lastPathComponent == "TestDefaults.swift" { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: false).enumerated().compactMap { offset, line in
            line.contains(needle) ? Violation(file: file, line: offset + 1) : nil
        }
    }

    private static var testsRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    func testNoTestOpensASuiteByNameOutsideTheHelper() throws {
        let root = Self.testsRoot
        let walker = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var found: [Violation] = []
        for case let url as URL in walker where url.pathExtension == "swift" {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            found += Self.violations(in: text, file: String(url.path.dropFirst(root.path.count + 1)))
        }
        XCTAssertTrue(found.isEmpty, found.map(\.description).sorted().joined(separator: "\n"))
    }

    func testTheScanNamesTheFileAndLine() {
        let sample = "import XCTest\nlet a = 1\nlet d = \(Self.needle) \"x\")!\n"
        XCTAssertEqual(Self.violations(in: sample, file: "IronPetTests/FooTests.swift"),
                       [Violation(file: "IronPetTests/FooTests.swift", line: 3)])
        XCTAssertEqual(Self.violations(in: sample, file: "IronPetTests/TestDefaults.swift"), [])
    }

    // MARK: The helper

    func testCleanupRemovesTheFolderAndNeverWritesAPreferencesPlist() throws {
        #if canImport(Darwin)
        let made = TestDefaults.make("cleanup")
        made.defaults.set("x", forKey: "k")
        XCTAssertEqual(made.defaults.string(forKey: "k"), "x")
        let folder = URL(fileURLWithPath: made.name).deletingLastPathComponent()
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        made.cleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        let prefs = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(URL(fileURLWithPath: made.name).lastPathComponent).plist")
        XCTAssertFalse(FileManager.default.fileExists(atPath: prefs.path))
        #endif
    }

    func testASecondInstanceWithTheSameNameReadsTheStoredValue() {
        let made = makeTestDefaults("reopen")
        made.defaults.set("stored", forKey: "k")
        XCTAssertEqual(TestDefaults.reopen(made.name).string(forKey: "k"), "stored")
    }
}
