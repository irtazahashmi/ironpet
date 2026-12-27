import XCTest

/// Fails when code that runs on the main thread calls the database, a file or JSON directly. A file counts as main-thread code when
/// it has one of the markers in `markers` (`@MainActor`, a `View`, an `ObservableObject` and so on). Every such call in the tree is
/// listed in `MainThreadIOAllowList.txt` as `<count> <path>`, sorted by path. The list can only get shorter: a file that is not
/// listed, or has more calls than its line allows, fails with `<path>:<line>: <what> in main-thread code` for each call, and a
/// count above the real one fails too, until the line is lowered (or removed at 0).
///
/// Move IO off the main thread into a file with no marker (for example `TaskStore+Disk.swift`, a plain struct whose methods run
/// inside `Database.readInBackground`, `writeInBackground` or `enqueueWrite`), then lower the file's line.
///
/// The scan sees only the call in the file itself. A main-thread call into a synchronous wrapper that lives in another file is
/// caught at runtime instead, by `MainThreadIOProbe.record { ... }` in each area's test and by the DEBUG probe log.
final class MainThreadIOGuardTests: XCTestCase {
    struct Call: Equatable, CustomStringConvertible {
        var file: String
        var line: Int
        var label: String
        var description: String { "\(file):\(line): \(label) in main-thread code" }
    }

    /// Source folders to scan, relative to the repository root. A folder that does not exist is skipped.
    static let folders = ["Sources/IronPetCore", "Sources/IronPet", "Sources/IronPetKit", "Sources/IronPetServer", "iOS/IronPetRemote"]

    /// Text that makes a file main-thread code. Matched against the code of the file, without comments and strings.
    static let markers: [String] = [
        #"@MainActor"#,
        #"\b(struct|class|enum|extension)\s+\w+(<[^>{]*>)?\s*:\s*[^{\n]*\b(View|App)\b"#,
        #"\bObservableObject\b"#,
        #"@Observable\b"#,
        #"\bNSApplicationDelegate\b"#,
        #"\bUIApplicationDelegate\b"#,
        #"\bNSWindowController\b"#,
        #"\bNSViewController\b"#,
        #"\bUIViewController\b"#,
    ]

    /// The calls that count, with the name the failure message uses. `.write(to:` skips a call whose second argument is a bare name,
    /// like `take.write(to: dir, name)`, which is a local method and not `Data.write(to:options:)`.
    static let patterns: [(label: String, regex: String)] = [
        ("database read", #"\b\w*([dD]atabase|db)\??\.read\s*[({]"#),
        ("database write", #"\b\w*([dD]atabase|db)\??\.write\s*[({]"#),
        ("database checkpoint", #"\.checkpoint\(\)"#),
        ("database vacuum", #"\.vacuumIncremental\("#),
        ("file read", #"\bData\(contentsOf:"#),
        ("file read", #"\bString\(contentsOf:"#),
        ("file write", #"\.write\(to:(?![^,)]*,\s*[A-Za-z_]\w*\))"#),
        ("file system call", #"FileManager\.default\.(contents|contentsOfDirectory|copyItem|moveItem|removeItem|createDirectory|attributesOfItem|subpaths)\b"#),
        ("JSON encoding", #"\bJSONEncoder\(\)"#),
        ("JSON decoding", #"\bJSONDecoder\(\)"#),
        ("JSON serialization", #"\bJSONSerialization\."#),
        ("property list encoding", #"\bPropertyListEncoder\(\)"#),
        ("property list decoding", #"\bPropertyListDecoder\(\)"#),
    ]

    private static let compiledPatterns: [(String, NSRegularExpression)] = patterns.map { ($0.label, try! NSRegularExpression(pattern: $0.regex)) }

    private static var root: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    static var allowListURL: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("MainThreadIOAllowList.txt")
    }

    private static func swiftFiles() -> [(path: String, text: String)] {
        var result: [(path: String, text: String)] = []
        for folder in folders {
            let base = root.appendingPathComponent(folder)
            guard let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker where url.pathExtension == "swift" {
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                result.append((String(url.path.dropFirst(root.path.count + 1)), text))
            }
        }
        return result.sorted { $0.path < $1.path }
    }

    // MARK: Scanner

    /// The code lines of `text`: comments are removed and the inside of string literals is blanked, so a call named in a comment,
    /// a doc line or a string is not a call. The result has one entry per source line.
    static func codeLines(in text: String) -> [String] {
        var inBlockComment = 0
        var inMultiLineString = false
        var lines: [String] = []
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let chars = Array(raw)
            var out = ""
            var i = 0
            var inString = false
            while i < chars.count {
                let c = chars[i]
                let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
                if inBlockComment > 0 {
                    if c == "*", next == "/" { inBlockComment -= 1; i += 2 }
                    else if c == "/", next == "*" { inBlockComment += 1; i += 2 }
                    else { i += 1 }
                } else if inMultiLineString {
                    if c == "\"", next == "\"", i + 2 < chars.count, chars[i + 2] == "\"" { inMultiLineString = false; i += 3 }
                    else if c == "\\" { i += 2 }
                    else { i += 1 }
                } else if inString {
                    if c == "\\" { i += 2 }
                    else if c == "\"" { inString = false; out.append("\""); i += 1 }
                    else { i += 1 }
                } else if c == "/", next == "/" {
                    break
                } else if c == "/", next == "*" {
                    inBlockComment += 1; i += 2
                } else if c == "\"", next == "\"", i + 2 < chars.count, chars[i + 2] == "\"" {
                    inMultiLineString = true; i += 3
                } else if c == "\"" {
                    inString = true; out.append("\""); i += 1
                } else {
                    out.append(c); i += 1
                }
            }
            lines.append(out)
        }
        return lines
    }

    /// Whether the file is main-thread code.
    static func isMainThreadFile(_ text: String) -> Bool {
        let code = codeLines(in: text).joined(separator: "\n")
        return markers.contains { code.range(of: $0, options: .regularExpression) != nil }
    }

    /// Every counted call in `text`, or none when the file has no main-thread marker.
    static func calls(in text: String, file: String) -> [Call] {
        guard isMainThreadFile(text) else { return [] }
        var found: [Call] = []
        for (offset, line) in codeLines(in: text).enumerated() {
            if line.isEmpty { continue }
            let whole = NSRange(line.startIndex..., in: line)
            for (label, regex) in compiledPatterns {
                for _ in 0..<regex.numberOfMatches(in: line, range: whole) { found.append(Call(file: file, line: offset + 1, label: label)) }
            }
        }
        return found.sorted { ($0.line, $0.label) < ($1.line, $1.label) }
    }

    // MARK: List

    /// Parses `<count> <path>` lines. Blank lines and lines starting with `#` are ignored. Returns the problems with the format too.
    static func parseAllowList(_ text: String) -> (counts: [String: Int], problems: [String]) {
        var counts: [String: Int] = [:]
        var problems: [String] = []
        var previous = ""
        for (offset, raw) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2, let count = Int(parts[0]), count > 0 else {
                problems.append("MainThreadIOAllowList.txt:\(offset + 1): a line is `<count> <path>` with a count above 0")
                continue
            }
            if counts[parts[1]] != nil { problems.append("MainThreadIOAllowList.txt:\(offset + 1): \(parts[1]) is listed twice") }
            if parts[1] < previous { problems.append("MainThreadIOAllowList.txt:\(offset + 1): \(parts[1]) is not in path order") }
            previous = parts[1]
            counts[parts[1]] = count
        }
        return (counts, problems)
    }

    /// The failures of comparing the calls found per file with the allowed counts. Empty when they agree.
    static func failures(found: [String: [Call]], allowed: [String: Int]) -> [String] {
        var result: [String] = []
        for path in Set(found.keys).union(allowed.keys).sorted() {
            let calls = found[path] ?? []
            let allowance = allowed[path] ?? 0
            if calls.count > allowance {
                result += calls.map(\.description)
                let rule = allowed[path] == nil ? "is not in MainThreadIOAllowList.txt" : "is allowed \(allowance) in MainThreadIOAllowList.txt"
                result.append("\(path) has \(calls.count) such calls and \(rule). Move the new IO off the main thread into a file without a main-thread marker, never raise the list.")
            } else if calls.count < allowance {
                let action = calls.isEmpty ? "remove its line" : "lower its line to \(calls.count) \(path)"
                result.append("\(path) has \(calls.count) such calls but the list allows \(allowance). The list only gets shorter: \(action).")
            }
        }
        return result
    }

    // MARK: Tests

    func testTheTreeMatchesTheAllowList() throws {
        let files = Self.swiftFiles()
        try XCTSkipIf(files.isEmpty, "no source folder was found next to the tests")
        let listText = try String(contentsOf: Self.allowListURL, encoding: .utf8)
        let (allowed, problems) = Self.parseAllowList(listText)
        XCTAssertTrue(problems.isEmpty, problems.joined(separator: "\n"))
        var found: [String: [Call]] = [:]
        for file in files {
            let calls = Self.calls(in: file.text, file: file.path)
            if !calls.isEmpty { found[file.path] = calls }
        }
        // A listed file that no longer exists is a line to remove, but only when its folder was scanned.
        let existing = Self.folders.filter { FileManager.default.fileExists(atPath: Self.root.appendingPathComponent($0).path) }
        let scannedAllowances = allowed.filter { entry in existing.contains { entry.key.hasPrefix($0 + "/") } }
        let failures = Self.failures(found: found, allowed: scannedAllowances)
        XCTAssertTrue(failures.isEmpty, "main-thread code does IO directly:\n" + failures.joined(separator: "\n"))
    }

    func testAnExtraDatabaseReadInAMainActorFileNamesEachCallAndTheAllowance() {
        let text = """
        @MainActor final class Store {
            func a() { database.read { _ in } }
            func b() { database.read { _ in } }
        }
        """
        let calls = Self.calls(in: text, file: "Sources/IronPet/Store.swift")
        XCTAssertEqual(calls.map(\.description), [
            "Sources/IronPet/Store.swift:2: database read in main-thread code",
            "Sources/IronPet/Store.swift:3: database read in main-thread code",
        ])
        let failures = Self.failures(found: ["Sources/IronPet/Store.swift": calls], allowed: ["Sources/IronPet/Store.swift": 1])
        XCTAssertEqual(failures.count, 3)
        XCTAssertEqual(Array(failures.prefix(2)), calls.map(\.description))
        XCTAssertTrue(failures[2].contains("allowed 1"), failures[2])
    }

    func testEachFileCallPatternInAFileThatIsNotListedFails() {
        let snippets = ["let d = try Data(contentsOf: url)", "try data.write(to: url)", "try data.write(to: url, options: .atomic)", "let e = JSONEncoder()", "let d = JSONDecoder()",
                        "let o = try JSONSerialization.jsonObject(with: d)", "let s = try String(contentsOf: url)",
                        "try FileManager.default.removeItem(at: url)", "db?.write { _ in }", "try appDatabase.checkpoint()"]
        for snippet in snippets {
            let calls = Self.calls(in: "import SwiftUI\nstruct Row: View {\n    func go() {\n        \(snippet)\n    }\n}\n", file: "Sources/IronPet/Row.swift")
            XCTAssertEqual(calls.count, 1, snippet)
            XCTAssertEqual(calls.first?.line, 4, snippet)
            let failures = Self.failures(found: ["Sources/IronPet/Row.swift": calls], allowed: [:])
            XCTAssertTrue(failures.first?.hasPrefix("Sources/IronPet/Row.swift:4: ") == true, snippet)
            XCTAssertTrue(failures.last?.contains("not in MainThreadIOAllowList.txt") == true, snippet)
        }
    }

    func testACountBelowTheAllowanceFailsAndSaysToLowerOrRemoveTheLine() {
        let one = [Call(file: "A.swift", line: 1, label: "database read")]
        let lowered = Self.failures(found: ["A.swift": one], allowed: ["A.swift": 3])
        XCTAssertEqual(lowered.count, 1)
        XCTAssertTrue(lowered[0].contains("lower its line to 1 A.swift"), lowered[0])
        let removed = Self.failures(found: [:], allowed: ["A.swift": 2])
        XCTAssertEqual(removed.count, 1)
        XCTAssertTrue(removed[0].contains("remove its line"), removed[0])
        XCTAssertTrue(Self.failures(found: ["A.swift": one], allowed: ["A.swift": 1]).isEmpty)
    }

    func testAFileWithoutAMainThreadMarkerIsNotCounted() {
        let text = "struct TaskDisk {\n    let database: Database\n    func load() { database.read { _ in } }\n    let d = JSONDecoder()\n}\n"
        XCTAssertFalse(Self.isMainThreadFile(text))
        XCTAssertTrue(Self.calls(in: text, file: "TaskStore+Disk.swift").isEmpty)
    }

    func testEveryMarkerMakesAFileMainThreadCode() {
        let texts = ["@MainActor struct A {}", "struct A: View { var body: some View { X() } }", "struct A: Equatable, View {}", "struct A<T: Hashable>: App {}",
                     "final class A: ObservableObject {}", "@Observable final class A {}", "final class A: NSObject, NSApplicationDelegate {}",
                     "final class A: UIResponder, UIApplicationDelegate {}", "final class A: NSWindowController {}",
                     "final class A: NSViewController {}", "final class A: UIViewController {}", "extension A: View {}"]
        for text in texts { XCTAssertTrue(Self.isMainThreadFile(text), text) }
        for text in ["struct A<T: View> {}", "extension View { func f() {} }", "struct A { var body: some View { X() } }", "// @MainActor\nstruct A {}"] {
            XCTAssertFalse(Self.isMainThreadFile(text), text)
        }
    }

    func testCallsInCommentsAndStringsAreNotCounted() {
        let text = """
        @MainActor final class A {
            // database.read { } and JSONDecoder()
            /// Data(contentsOf: url)
            /* JSONEncoder()
               database.write { } */
            let s = "database.read { } JSONDecoder()"
            let m = \"\"\"
            let d = JSONDecoder()
            database.write { _ in }
            \"\"\"
            let ok = 1 // JSONEncoder()
            func real() { _ = JSONDecoder() }
        }
        """
        XCTAssertEqual(Self.calls(in: text, file: "A.swift").map(\.line), [12])
    }

    func testALocalWriteMethodWithABareSecondArgumentIsNotCounted() {
        XCTAssertTrue(Self.calls(in: "@MainActor final class A { func f() { take.write(to: dir, name) } }", file: "A.swift").isEmpty)
    }

    func testWindowsLineEndingsKeepLineNumbers() {
        let text = "@MainActor final class A {\r\n    // note\r\n    let d = JSONDecoder()\r\n}\r\n"
        XCTAssertEqual(Self.calls(in: text, file: "A.swift").map(\.line), [3])
    }

    func testTwoCallsOnOneLineCountTwice() {
        let calls = Self.calls(in: "@MainActor final class A { let a = JSONEncoder(), b = JSONDecoder() }", file: "A.swift")
        XCTAssertEqual(calls.map(\.label), ["JSON decoding", "JSON encoding"])
    }

    func testTheListFormatIsChecked() {
        let ok = Self.parseAllowList("# note\n2 A/B.swift\n1 A/C.swift\n")
        XCTAssertEqual(ok.counts, ["A/B.swift": 2, "A/C.swift": 1])
        XCTAssertTrue(ok.problems.isEmpty)
        XCTAssertEqual(Self.parseAllowList("1 B.swift\n1 A.swift\n").problems.count, 1)
        XCTAssertEqual(Self.parseAllowList("0 A.swift\n").problems.count, 1)
        XCTAssertEqual(Self.parseAllowList("1 A.swift\n1 A.swift\n").problems.count, 1)
    }
}
