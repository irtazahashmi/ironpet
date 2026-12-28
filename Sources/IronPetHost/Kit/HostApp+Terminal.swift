import IronPetServer

extension HostApp {
    /// Linux runs a dashboard's terminal in a pseudo-terminal. A Mac gets `MacTerminalProcess` from `MacServerTerminal`, and Windows has no spawner yet.
    /// A static function, because `init` calls it before every property is set.
    static func installTerminalSpawner(on server: RemoteServer) {
        #if os(Linux)
        server.terminalSpawner = PosixTerminalProcess.spawn
        #endif
    }
}
