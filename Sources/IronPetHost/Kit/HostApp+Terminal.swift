import IronPetServer

extension HostApp {
    /// Linux runs a dashboard's terminal in a pseudo-terminal, and Windows in a ConPTY with the shell that `terminal.windowsShell` names.
    /// A Mac gets `MacTerminalProcess` from `MacServerTerminal`.
    /// A static function, because `init` calls it before every property is set.
    static func installTerminalSpawner(on server: RemoteServer) {
        #if os(Linux)
        server.terminalSpawner = PosixTerminalProcess.spawn
        #elseif os(Windows)
        server.terminalSpawner = WindowsTerminalProcess.spawn
        #endif
    }
}
