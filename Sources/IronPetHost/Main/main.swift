import Foundation
import IronPetCore
import IronPetHostKit
#if os(macOS)
import IronPetMacServer
#endif

@main
struct IronPetHostMain {
    /// The lock on the data folder. The process holds it until it exits, so another ironpet on the same folder sees `.running`.
    @MainActor static var instanceLock: SingleInstance?
    @MainActor static var signalSources: [DispatchSourceSignal] = []

    @MainActor
    static func main() async {
        // The release scripts read this to tell the desktop app which database schema this server writes. It opens nothing.
        if CommandLine.arguments.dropFirst().first == "--schema-version" {
            print(AppMigrations.latestVersion)
            exit(0)
        }
        // `IronPetHost mcp` is the stdio bridge an agent starts for ironpet's own MCP server. It talks to the running host and starts none.
        if CommandLine.arguments.dropFirst().first == "mcp" {
            exit(AutomationCLI.stdioBridge(path: MCPEndpoint.path(forScope: ProcessInfo.processInfo.environment[MCPEndpoint.scopeVariable])))
        }
        var settings = HostSettings()
        var arguments = CommandLine.arguments.dropFirst()
        while let argument = arguments.popFirst() {
            switch argument {
            case "--port":
                guard let port = arguments.popFirst().flatMap(Int.init), (1...65535).contains(port) else {
                    FileHandle.standardError.write(Data("ironpet host: --port needs a number from 1 to 65535\n".utf8))
                    exit(2)
                }
                settings.port = port
            case "--bind": settings.bindAddress = arguments.popFirst()
            case "--name": settings.name = arguments.popFirst()
            case "--auto-allow": settings.autoAllowPairing = true
            default:
                FileHandle.standardError.write(Data("usage: IronPetHost [--port N | IRONPET_PORT] [--bind 127.0.0.1|none] [--name NAME] [--auto-allow]\n".utf8))
                exit(2)
            }
        }
        // One ironpet per data folder, the same lock the Mac app takes. It comes before the database and every port.
        switch SingleInstance.acquire(at: Paths.root.appendingPathComponent("instance.lock")) {
        case .acquired(let lock): instanceLock = lock
        case .running(let pid):
            let holder = pid.map { " (pid \($0))" } ?? ""
            FileHandle.standardError.write(Data("ironpet host: another ironpet holds \(Paths.root.path)\(holder)\n".utf8))
            exit(3)
        }
        #if !os(Windows)
        // Agents and node are looked up on the login shell's PATH, which a host started from a script or a service does not inherit.
        // Only the executable does this: `prepare` caches the PATH for the whole process, which would freeze it across host tests.
        LoginShell.prepare(spawner: HostApp.defaultSpawner)
        #endif
        // The backup opens the database, and even a read-only open of a WAL database can touch `-shm` and `-wal`. The lock above keeps the
        // Swift app out of the folder while it does, so the order is checked here and not left to whoever edits this file next.
        precondition(instanceLock != nil, "HostTakeover.prepare must run after the host holds instance.lock")
        // Before anything opens the folder: refuse newer data, and back up an existing folder the server has not opened before.
        do {
            if let backup = try HostTakeover.prepare(root: Paths.root) { print("backup \(backup.path)"); fflush(stdout) }
        } catch let failure as HostTakeover.Failure {
            FileHandle.standardError.write(Data("ironpet host: \(failure.message)\n".utf8))
            exit(failure.status)
        } catch {
            FileHandle.standardError.write(Data("ironpet host: \(error.localizedDescription)\n".utf8))
            exit(HostTakeover.backupFailedStatus)
        }
        do {
            // A setting a newer app wrote stays in `config.json` when the server saves.
            ConfigStore.shared.keepsUnknownKeys = true
            let host = try HostApp(settings: settings)
            #if os(macOS)
            MacHostExtras.install(on: host)
            #else
            // A server that does not read its own screen keeps what desktop apps send.
            host.add(ClientHostCapture.hostExtension())
            #endif
            #if os(Windows)
            // The voice agent acts through the desktop app's tool channel, on this computer or another.
            host.add(HostDesktopAgent.hostExtension())
            #endif
            // A quit from the desktop app and SIGTERM end the host the same way: stop the agents, then exit 0.
            host.onQuit = { Task { @MainActor in await host.stop(); exit(0) } }
            for signalNumber in [SIGTERM, SIGINT] {
                signal(signalNumber, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
                source.setEventHandler { host.onQuit?() }
                source.resume()
                Self.signalSources.append(source)
            }
            HostTakeover.markOpened(root: Paths.root)
            let listening = try await host.start()
            // The front listener is on the port after this one. Without it phones cannot pair, so the reason comes first.
            if let failure = host.server.frontFailure { print("ironpet host: \(failure)") }
            // One line a script can wait for.
            print("ironpet host listening port=\(listening) secure=none kind=\(HostApp.kind.rawValue) front=\(host.server.frontPort.map(String.init) ?? "none")")
            if let link = host.pairingLink() { print("pairing loopback \(HostApp.text(of: link))") }
            print("tls folder \(HostApp.tlsFolder.path)")
            fflush(stdout)
            if !host.settings.autoAllowPairing { Prompt.watch(host) }
            while true { try await Task.sleep(for: .seconds(3600)) }
        } catch {
            FileHandle.standardError.write(Data("ironpet host: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}

/// Without `--auto-allow`, a pairing request of a Mac or a phone's ask waits for a yes on standard input, and a device that paired with a code
/// is named with a line to remove it. The desktop shell asks the same of its user.
@MainActor
enum Prompt {
    static func watch(_ host: HostApp) {
        // The bubble the host shows stays: the line below is added to it.
        let bubble = host.service.onPairingRequest
        host.service.onPairingRequest = { request in
            bubble?(request)
            print("pairing request \(request.id) from \(request.deviceName) (\(request.kind.rawValue)). Type: allow \(request.id)  or  deny \(request.id)")
            fflush(stdout)
        }
        let paired = host.service.onDevicePaired
        host.service.onDevicePaired = { device, local in
            paired?(device, local)
            print("paired \(device.name) (\(device.id)). Type: remove \(device.id)")
            fflush(stdout)
        }
        Thread.detachNewThread {
            while let line = readLine() {
                let words = line.split(separator: " ").map(String.init)
                guard words.count == 2, ["allow", "deny", "remove"].contains(words[0]) else { continue }
                let id = words[1], allow = words[0] == "allow"
                if words[0] == "remove" {
                    Task { @MainActor in host.service.revoke(id) }
                    continue
                }
                Task { @MainActor in host.service.decide(id, allow: allow) }
            }
        }
    }
}
