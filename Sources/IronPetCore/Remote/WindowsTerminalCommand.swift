import Foundation

/// The command line that starts a dashboard terminal's command on Windows. The command is a program and its arguments. Windows
/// finds a program by its extension (`claude` is `claude.exe`, `claude.cmd` or `claude.ps1`) and only a shell does that, so the
/// command runs through PowerShell or `cmd.exe` in the pseudo-console, with the console set to UTF-8. Pure text in, text out, so
/// the quoting is tested on every platform. `WindowsTerminalProcess` in IronPetHost starts the result.
package enum WindowsTerminalCommand {
    /// The `terminal.windowsShell` setting.
    package enum Shell: Equatable {
        case powershell, cmd

        /// `"cmd"` is `cmd.exe`. Anything else, the default `"powershell"` included, is PowerShell.
        package init(setting: String) {
            self = setting.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "cmd" ? .cmd : .powershell
        }
    }

    package struct Launch: Equatable {
        /// The shell's executable.
        package var application: String
        /// The whole command line, starting with the quoted executable, as `CreateProcessW` takes it.
        package var commandLine: String
    }

    /// `CreateProcessW` reads at most 32,767 characters of command line. The margin leaves room for the shell's own path.
    package static let maxCommandLine = 32_000

    /// The shell and command line for `argv`, or nil when the command cannot be passed on safely: no program, a NUL or a line break
    /// in an argument, a command line that is too long, or (`cmd` only) a double quote next to a character that `cmd.exe` would
    /// read as an operator.
    package static func launch(argv: [String], shell: Shell, environment: [String: String],
                               fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> Launch? {
        guard let program = argv.first, !program.isEmpty, !argv.contains(where: { $0.contains("\0") }) else { return nil }
        let line: Launch?
        switch shell {
        case .powershell:
            let application = powershell(environment: environment, fileExists: fileExists)
            line = Launch(application: application, commandLine: "\(quote(application)) -NoLogo -NoProfile -ExecutionPolicy Bypass -EncodedCommand \(encodedScript(argv))")
        case .cmd:
            guard let body = cmdBody(argv) else { return nil }
            let application = cmdExecutable(environment: environment)
            line = Launch(application: application, commandLine: "\(quote(application)) /d /s /c \"\(body)\"")
        }
        guard let line, line.commandLine.utf16.count <= maxCommandLine else { return nil }
        return line
    }

    // MARK: Shell paths

    private static func systemRoot(_ environment: [String: String]) -> String {
        let root = environment["SystemRoot"] ?? environment["SYSTEMROOT"] ?? environment["windir"] ?? ""
        return root.isEmpty ? "C:\\Windows" : root
    }

    /// `pwsh.exe` when it is on the PATH, else the Windows PowerShell that every Windows 10 has.
    static func powershell(environment: [String: String], fileExists: (String) -> Bool) -> String {
        let path = environment["Path"] ?? environment["PATH"] ?? ""
        for folder in path.split(separator: ";").map({ String($0).trimmingCharacters(in: CharacterSet(charactersIn: "\" ")) }) where !folder.isEmpty {
            let candidate = folder.hasSuffix("\\") || folder.hasSuffix("/") ? folder + "pwsh.exe" : folder + "\\pwsh.exe"
            if fileExists(candidate) { return candidate }
        }
        return systemRoot(environment) + "\\System32\\WindowsPowerShell\\v1.0\\powershell.exe"
    }

    static func cmdExecutable(environment: [String: String]) -> String {
        if let comspec = environment["ComSpec"] ?? environment["COMSPEC"], !comspec.isEmpty { return comspec }
        return systemRoot(environment) + "\\System32\\cmd.exe"
    }

    // MARK: PowerShell

    /// A PowerShell single-quoted string. The quote is doubled, and so are the three typographic single quotes that PowerShell also
    /// reads as a quote, so text cannot leave the string.
    static func powershellLiteral(_ text: String) -> String {
        var out = "'"
        for character in text {
            out.append(character)
            if ["'", "\u{2018}", "\u{2019}", "\u{201A}", "\u{201B}"].contains(character) { out.append(character) }
        }
        return out + "'"
    }

    /// The script `-EncodedCommand` runs: the console in UTF-8, then the program with its arguments, then its exit code. Windows
    /// PowerShell 5.1 and PowerShell before 7.3 hand an argument to a program without escaping a double quote in it, so the script
    /// escapes it the way `CommandLineToArgvW` reads it.
    static func script(_ argv: [String]) -> String {
        let arguments = argv.dropFirst().map(powershellLiteral).joined(separator: ", ")
        return """
        [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false
        [Console]::InputEncoding = [Console]::OutputEncoding
        $a = @(\(arguments))
        if ($PSVersionTable.PSVersion -lt [version]'7.3') { $a = @($a | ForEach-Object { $_ -replace '(\\\\*)"', '$1$1\\"' }) }
        & \(powershellLiteral(argv[0])) @a
        $ok = $?; $c = $LASTEXITCODE
        if ($null -eq $c) { $c = if ($ok) { 0 } else { 1 } }
        exit $c
        """
    }

    /// `-EncodedCommand` takes the script as base64 of UTF-16 little endian text, which keeps every character of it away from the
    /// command line's own quoting.
    static func encodedScript(_ argv: [String]) -> String {
        Data(script(argv).utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }).base64EncodedString()
    }

    // MARK: cmd.exe

    /// What follows `/c` inside the outer quotes: the code page command, then the program and every argument in double quotes.
    /// `cmd.exe` expands `%name%` even inside quotes, which cannot be turned off, so a `%` in an argument can change. Nil for an
    /// argument that no quoting keeps safe.
    static func cmdBody(_ argv: [String]) -> String? {
        var parts: [String] = []
        for argument in argv {
            if argument.contains("\n") || argument.contains("\r") { return nil }
            // After a double quote that the program reads as part of its argument, `cmd.exe` thinks it is outside quotes.
            if argument.contains("\""), argument.contains(where: { "&|<>^".contains($0) }) { return nil }
            parts.append(quote(argument))
        }
        return "chcp 65001>nul & " + parts.joined(separator: " ")
    }

    /// One argument in double quotes, escaped the way `CommandLineToArgvW` and the C runtime read it: a backslash run before a quote
    /// (or before the closing quote) is doubled and the quote gets a backslash.
    static func quote(_ argument: String) -> String {
        var out = "\""
        var backslashes = 0
        for character in argument {
            if character == "\\" {
                backslashes += 1
                continue
            }
            if character == "\"" {
                out += String(repeating: "\\", count: backslashes * 2 + 1) + "\""
            } else {
                out += String(repeating: "\\", count: backslashes) + String(character)
            }
            backslashes = 0
        }
        return out + String(repeating: "\\", count: backslashes * 2) + "\""
    }
}
