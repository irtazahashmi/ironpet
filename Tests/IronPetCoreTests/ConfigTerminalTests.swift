import XCTest
@testable import IronPetCore

/// `terminal.windowsShell` in config.json.
final class ConfigTerminalTests: XCTestCase {
    private func shell(_ json: String) throws -> String {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-terminal-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try json.write(to: file, atomically: true, encoding: .utf8)
        let loaded = Config.load(from: file)
        XCTAssertNil(loaded.error, json)
        return loaded.config.terminal.windowsShell
    }

    func testMissingKeysAndSectionsReadAsPowerShell() throws {
        XCTAssertEqual(try shell("{}"), "powershell")
        XCTAssertEqual(try shell(#"{"terminal":{}}"#), "powershell")
    }

    func testCmdIsKeptInAnyCaseAndAnythingElseFallsBackWithoutResettingTheFile() throws {
        XCTAssertEqual(try shell(#"{"terminal":{"windowsShell":"cmd"}}"#), "cmd")
        XCTAssertEqual(try shell(#"{"terminal":{"windowsShell":" CMD "}}"#), "cmd")
        XCTAssertEqual(try shell(#"{"terminal":{"windowsShell":"bash"}}"#), "powershell")
        XCTAssertEqual(try shell(#"{"terminal":{"windowsShell":""}}"#), "powershell")
    }
}
