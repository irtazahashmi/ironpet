import Foundation
import IronPetKit

/// What a command that ran (or failed to run) on a paired desktop app gave back. `result` reads like a local command's result.
package struct DeviceCommandResult: Equatable {
    package init(result: CommandResult, device: String? = nil, offline: Bool = false) {
        self.result = result
        self.device = device
        self.offline = offline
    }

    package var result: CommandResult
    /// The device's name, nil when the id names no paired device.
    package var device: String?
    /// The device had no open tool channel or did not answer the probe. Nothing was sent to it.
    package var offline: Bool

    package static func failure(_ message: String, device: String? = nil, offline: Bool = false) -> DeviceCommandResult {
        DeviceCommandResult(result: CommandResult(spawnError: message), device: device, offline: offline)
    }
}

/// A paired desktop app an automation can run commands on.
package struct DeviceChoice: Equatable {
    package var id: String
    package var name: String
    package var connected: Bool
}

/// Runs an automation's shell command on a paired desktop app, through that app's tool channel (`shell_exec`). The app runs it in
/// the user's login session under the Commands and files switch of its pairing.
@MainActor
package final class DeviceCommands {
    /// The longest a device command may run. The channel gives up on a call after 60 s, and a script's deadline is 60 s too.
    package nonisolated static let maxSeconds: TimeInterval = 55
    /// How long the `list` probe may take before the device counts as offline.
    package nonisolated static let probeSeconds: TimeInterval = 5

    package init(channels: @escaping () -> DeviceToolChannels?, devices: @escaping () -> [RemoteDevice], probeTimeout: TimeInterval = DeviceCommands.probeSeconds) {
        self.channels = channels
        self.devices = devices
        self.probeTimeout = probeTimeout
    }

    /// The server's channels. Nil while the server is off, as when the Mac app has remote access switched off.
    private let channels: () -> DeviceToolChannels?
    private let devices: () -> [RemoteDevice]
    private let probeTimeout: TimeInterval

    /// The paired desktop apps, in the order they paired. A phone is not one.
    package func choices() -> [DeviceChoice] {
        devices().filter { $0.kind == .windows }.map { DeviceChoice(id: $0.id, name: $0.name, connected: channels()?.isReachable(deviceID: $0.id) ?? false) }
    }

    /// Why `id` cannot be a command device, with the ones that can. Nil when it can.
    package func refusal(_ id: String) -> String? {
        let usable = choices()
        if usable.contains(where: { $0.id == id }) { return nil }
        let list = usable.isEmpty ? "No desktop app is paired with this server."
            : "Paired desktop apps: " + usable.map { "\($0.name) (\($0.id))" }.joined(separator: ", ") + "."
        return "\"\(id)\" is not a paired desktop app of this server, and a phone cannot run commands. \(list)"
    }

    package func run(deviceID: String, command: String, timeout: TimeInterval, automation: String) async -> DeviceCommandResult {
        guard let device = devices().first(where: { $0.id == deviceID }) else {
            return .failure("\(refusal(deviceID) ?? "unknown device")")
        }
        guard device.kind == .windows else { return .failure("\(device.name) is not a desktop app, so it cannot run commands", device: device.name) }
        let offline = "device offline: \(device.name) "
        guard let channels = channels(), channels.isReachable(deviceID: deviceID) else {
            return .failure(offline + "has no open connection to this server. Open IronPet on it and check that it is awake.", device: device.name, offline: true)
        }
        guard await answersProbe(deviceID, on: channels) else {
            return .failure(offline + "did not answer within \(Int(probeTimeout.rounded())) s. It may be asleep.", device: device.name, offline: true)
        }
        let seconds = Int(min(max(1, timeout), Self.maxSeconds).rounded(.down))
        do {
            let (result, _) = try await channels.call(deviceID: deviceID, name: "shell_exec",
                                                      arguments: ["command": command, "timeout_seconds": seconds], agent: "automation:\(automation)")
            return Self.decode(result, device: device.name)
        } catch let failure as RemoteFailure {
            switch failure.code {
            case "not_reachable": return .failure(offline + "lost its connection to this server.", device: device.name, offline: true)
            case "unknown_tool": return .failure("\(device.name) does not run commands for automations yet. Update IronPet on \(device.name).", device: device.name)
            case "result_unknown": return .failure("\(device.name) did not answer in time, so it is not known whether the command ran", device: device.name)
            default: return .failure(failure.message, device: device.name)
            }
        } catch {
            return .failure(error.localizedDescription, device: device.name)
        }
    }

    /// Whether the device answers a `list` within the probe time. An answer the server cannot read still shows the device is there.
    private func answersProbe(_ deviceID: String, on channels: DeviceToolChannels) async -> Bool {
        let gate = Gate()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            Task { @MainActor in
                do { _ = try await channels.list(deviceID: deviceID); if gate.claim() { continuation.resume(returning: true) } } catch let failure as RemoteFailure {
                    // A failed channel is no answer. A bad reply is one.
                    if gate.claim() { continuation.resume(returning: failure.code == "bad_reply") }
                } catch { if gate.claim() { continuation.resume(returning: false) } }
            }
            Task { @MainActor [probeTimeout] in
                try? await Task.sleep(nanoseconds: UInt64(probeTimeout * 1_000_000_000))
                if gate.claim() { continuation.resume(returning: false) }
            }
        }
    }

    @MainActor
    private final class Gate {
        private var claimed = false
        func claim() -> Bool { if claimed { return false }; claimed = true; return true }
    }

    /// The device's answer: a JSON text `{code, signal, stdout, stderr, timedOut, truncated}`, or its refusal text.
    private static func decode(_ result: RemoteToolResult, device: String) -> DeviceCommandResult {
        DeviceCommandReply.decode(result, device: device)
    }
}
