import IronPetHostKit

/// The terminal of a dashboard card on a Mac server: `/v1/terminal` starts the command in a pseudo-terminal with the same code the
/// Mac app uses (`MacTerminalProcess`), and the socket closing hangs the process up.
@MainActor
package enum MacServerTerminal {
    package static var extensionItem: HostApp.Extension {
        HostApp.Extension(name: "terminal", startup: { host in host.server.terminalSpawner = MacTerminalProcess.spawn })
    }
}
