import XCTest
@testable import IronPetCore

/// The command line of a dashboard terminal on Windows, built and checked on every platform.
final class WindowsTerminalCommandTests: XCTestCase {
    private let environment = ["SystemRoot": "C:\\Windows", "Path": "C:\\Windows\\System32;C:\\Program Files\\PowerShell\\7"]
    private let awkward = ["C:\\Program Files\\Tool\\tool.exe", "two words", "it's", "a&b", "100%", "say \"hi\"", "back\\slash\\", "ä ö ü ┌─┐", "$(x) `y`", "", "curly ‘quote’"]

    private func launch(_ argv: [String], _ shell: WindowsTerminalCommand.Shell, pwsh: Bool = false) -> WindowsTerminalCommand.Launch? {
        WindowsTerminalCommand.launch(argv: argv, shell: shell, environment: environment, fileExists: { pwsh && $0 == "C:\\Program Files\\PowerShell\\7\\pwsh.exe" })
    }

    private func decoded(_ commandLine: String) throws -> String {
        let encoded = try XCTUnwrap(commandLine.components(separatedBy: " -EncodedCommand ").last)
        let data = try XCTUnwrap(Data(base64Encoded: encoded))
        let units = stride(from: 0, to: data.count, by: 2).map { UInt16(data[$0]) | UInt16(data[$0 + 1]) << 8 }
        return String(decoding: units, as: UTF16.self)
    }

    func testTheSettingIsPowerShellUnlessItSaysCmd() {
        XCTAssertEqual(WindowsTerminalCommand.Shell(setting: "cmd"), .cmd)
        XCTAssertEqual(WindowsTerminalCommand.Shell(setting: " CMD "), .cmd)
        for other in ["powershell", "pwsh", "bash", ""] { XCTAssertEqual(WindowsTerminalCommand.Shell(setting: other), .powershell, other) }
    }

    func testPowerShellIsPwshWhenItIsOnThePathAndWindowsPowerShellElse() throws {
        XCTAssertEqual(launch(["cmd"], .powershell, pwsh: true)?.application, "C:\\Program Files\\PowerShell\\7\\pwsh.exe")
        XCTAssertEqual(launch(["cmd"], .powershell)?.application, "C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe")
        let line = try XCTUnwrap(launch(["cmd"], .powershell)).commandLine
        XCTAssertTrue(line.hasPrefix("\"C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe\" -NoLogo -NoProfile -ExecutionPolicy Bypass -EncodedCommand "), line)
    }

    func testThePowerShellScriptSetsUTF8AndQuotesEveryArgument() throws {
        let line = try XCTUnwrap(launch(awkward, .powershell)).commandLine
        XCTAssertFalse(line.contains("Program Files\\Tool"), "the program is inside the encoded script only")
        let script = try decoded(line)
        XCTAssertTrue(script.contains("[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false"), script)
        XCTAssertTrue(script.contains("[Console]::InputEncoding"), script)
        XCTAssertTrue(script.contains("& 'C:\\Program Files\\Tool\\tool.exe' @a"), script)
        let expected = "$a = @('two words', 'it''s', 'a&b', '100%', 'say \"hi\"', 'back\\slash\\', 'ä ö ü ┌─┐', '$(x) `y`', '', 'curly ‘‘quote’’')"
        XCTAssertTrue(script.contains(expected), script)
        XCTAssertTrue(script.hasSuffix("exit $c"), script)
    }

    func testAQuoteCannotLeaveAPowerShellString() {
        XCTAssertEqual(WindowsTerminalCommand.powershellLiteral("a'; Remove-Item x; '"), "'a''; Remove-Item x; '''")
        XCTAssertEqual(WindowsTerminalCommand.powershellLiteral("\u{2019}"), "'\u{2019}\u{2019}'")
        XCTAssertEqual(WindowsTerminalCommand.powershellLiteral(""), "''")
    }

    func testCmdQuotesTheProgramAndEveryArgument() throws {
        let launch = try XCTUnwrap(launch(["C:\\Program Files\\Tool\\tool.exe", "two words", "it's", "a&b", "100%", "back\\slash\\", "ä ö ü ┌─┐"], .cmd))
        XCTAssertEqual(launch.application, "C:\\Windows\\System32\\cmd.exe")
        XCTAssertEqual(launch.commandLine, "\"C:\\Windows\\System32\\cmd.exe\" /d /s /c \"chcp 65001>nul & \"C:\\Program Files\\Tool\\tool.exe\" \"two words\" \"it's\" \"a&b\" \"100%\" \"back\\slash\\\\\" \"ä ö ü ┌─┐\"\"")
    }

    func testCmdUsesComSpecWhenItIsSet() {
        let line = WindowsTerminalCommand.launch(argv: ["dir"], shell: .cmd, environment: ["ComSpec": "D:\\win\\cmd.exe"])
        XCTAssertEqual(line?.application, "D:\\win\\cmd.exe")
    }

    func testCmdEscapesAQuoteTheWayTheCRuntimeReadsIt() throws {
        let line = try XCTUnwrap(launch(["echo", "say \"hi\"", "C:\\dir\\\"x"], .cmd)).commandLine
        XCTAssertTrue(line.hasSuffix("\"echo\" \"say \\\"hi\\\"\" \"C:\\dir\\\\\\\"x\"\""), line)
    }

    func testCmdRefusesAQuoteNextToAnOperator() {
        for argument in ["\"&calc", "a\"|b", "<\"", "^\"", "x\">y"] { XCTAssertNil(launch(["echo", argument], .cmd), argument) }
        XCTAssertNotNil(launch(["echo", "a&b"], .cmd), "an operator inside the quotes is plain text")
    }

    func testACommandThatCannotBePassedOnIsRefused() {
        for shell in [WindowsTerminalCommand.Shell.powershell, .cmd] {
            XCTAssertNil(launch([], shell))
            XCTAssertNil(launch([""], shell))
            XCTAssertNil(launch(["a\0b"], shell))
            XCTAssertNil(launch(["echo", "x\0"], shell))
            XCTAssertNil(launch(["echo", String(repeating: "x", count: 40_000)], shell))
        }
        XCTAssertNil(launch(["echo", "one\ntwo"], .cmd))
        XCTAssertNotNil(launch(["echo", "one\ntwo"], .powershell), "a line break is plain text in a PowerShell string")
    }

    func testTheQuotingRulesOfOneArgument() {
        XCTAssertEqual(WindowsTerminalCommand.quote("plain"), "\"plain\"")
        XCTAssertEqual(WindowsTerminalCommand.quote(""), "\"\"")
        XCTAssertEqual(WindowsTerminalCommand.quote("a b\\"), "\"a b\\\\\"")
        XCTAssertEqual(WindowsTerminalCommand.quote("a\\\"b"), "\"a\\\\\\\"b\"")
        XCTAssertEqual(WindowsTerminalCommand.quote("x\\y"), "\"x\\y\"")
    }
}
