import Foundation
import IronPetHostKit

@main
struct IronPetHostMain {
    @MainActor
    static func main() async {
        var settings = HostSettings()
        var arguments = CommandLine.arguments.dropFirst()
        while let argument = arguments.popFirst() {
            switch argument {
            case "--port": settings.port = arguments.popFirst().flatMap(Int.init)
            case "--bind": settings.bindAddress = arguments.popFirst()
            case "--name": settings.name = arguments.popFirst()
            case "--auto-allow": settings.autoAllowPairing = true
            default:
                FileHandle.standardError.write(Data("usage: IronPetHost [--port N] [--bind ADDRESS|none] [--name NAME] [--auto-allow]\n".utf8))
                exit(2)
            }
        }
        do {
            let host = try HostApp(settings: settings)
            let listening = try await host.start()
            // One line a script can wait for.
            print("ironpet host listening port=\(listening.port) secure=\(listening.secureAddress ?? "none") kind=\(HostApp.kind.rawValue)")
            if let link = host.pairingLink(network: true) { print("pairing network \(HostApp.text(of: link))") }
            if let link = host.pairingLink(network: false) { print("pairing loopback \(HostApp.text(of: link))") }
            fflush(stdout)
            if !host.settings.autoAllowPairing { Prompt.watch(host) }
            while true { try await Task.sleep(for: .seconds(3600)) }
        } catch {
            FileHandle.standardError.write(Data("ironpet host: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}

/// Without `--auto-allow`, a pairing request waits for a yes on standard input. The desktop shell asks the same of its user.
@MainActor
enum Prompt {
    static func watch(_ host: HostApp) {
        host.service.onPairingRequest = { request in
            print("pairing request \(request.id) from \(request.deviceName). Type: allow \(request.id)  or  deny \(request.id)")
            fflush(stdout)
        }
        Thread.detachNewThread {
            while let line = readLine() {
                let words = line.split(separator: " ").map(String.init)
                guard words.count == 2, ["allow", "deny"].contains(words[0]) else { continue }
                let id = words[1], allow = words[0] == "allow"
                Task { @MainActor in host.service.decide(id, allow: allow) }
            }
        }
    }
}
