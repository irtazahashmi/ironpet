import Foundation
import IronPetKit

/// One frame a client sent, decoded off the main actor. The server's socket decodes in its own task and hands only this to
/// `DeviceToolChannels.receive`, so the main actor does the `id` lookup and nothing else.
package struct DeviceToolFrame: @unchecked Sendable {
    package let id: String
    package let object: [String: Any]

    package init?(_ text: String) {
        guard let object = PhoneToolWire.decode(text), let id = object["id"] as? String else { return nil }
        self.id = id
        self.object = object
    }
}

/// The tool channels paired devices hold open to this server (`GET /v1/phone-tools`), and the server's calls over them. A phone and a
/// desktop app on another computer open the same channel.
///
/// A device is reachable for tools only while its channel is open. A phone opens it when its app is in front and closes it when iOS
/// moves the app to the background, so there is no state to keep for an absent device. A list or call for a device with no open
/// channel fails at once with `not_reachable`: nothing was sent, run or queued. A call that was already sent when the channel closed,
/// was replaced or timed out fails with `result_unknown`, because the device may have run it. It is never sent again, not even after the
/// device reconnects.
///
/// The device runs each call under its own rules and permissions. This class only carries the frames of `PhoneToolWire`.
@MainActor
package final class DeviceToolChannels {
    /// How long a call waits for the device's answer. The server then tells the device to stop the call.
    package static let callTimeout: TimeInterval = 60
    /// The longest message either side sends on the channel.
    package static let maxFrameBytes = 1 << 20
    /// The frames in a row that answer no waiting call before the server closes the channel.
    package static let strayLimit = 16
    /// The close code of a channel that another channel of the same device replaced.
    package static let replacedCode: UInt16 = 4001
    /// The close code of a channel that broke the rules (1008, policy violation).
    package static let policyCode: UInt16 = 1008

    /// `serverName` is the name the server shows for itself. The device's log names it.
    package init(macNode: @escaping () -> String?, serverName: @escaping () -> String = { "" }, callTimeout: TimeInterval = DeviceToolChannels.callTimeout) {
        self.macNode = macNode
        self.serverName = serverName
        self.timeout = callTimeout
    }

    private let macNode: () -> String?
    private let serverName: () -> String
    private let timeout: TimeInterval

    /// Told when a second channel of a device replaced its first, so the server can write an access-log row.
    package var onTakeover: ((RemoteDevice) -> Void)?

    private struct Link {
        let id: UUID
        let device: RemoteDevice
        let send: (String) -> Void
        let close: (UInt16) -> Void
    }

    private enum Answer {
        case listed([[String: Any]])
        case called([String: Any])
        case failed(RemoteFailure)
    }

    private struct Pending {
        let link: UUID
        let resume: (Answer) -> Void
    }

    private var links: [String: Link] = [:]
    private var pending: [String: Pending] = [:]
    /// Frames in a row that answered no waiting call, by link.
    private var strays: [UUID: Int] = [:]

    // MARK: The socket's side

    /// Registers an open channel. A device has one: a channel that is already open for it is replaced, its waiting calls fail as
    /// result unknown, and its socket closes with `replacedCode`.
    package func attach(device: RemoteDevice, send: @escaping (String) -> Void, close: @escaping (UInt16) -> Void = { _ in }) -> UUID {
        if let old = links[device.id] {
            detach(old.id)
            old.close(Self.replacedCode)
            onTakeover?(device)
        }
        let link = Link(id: UUID(), device: device, send: send, close: close)
        links[device.id] = link
        return link.id
    }

    /// The channel closed. Its waiting calls fail as result unknown.
    package func detach(_ id: UUID) {
        strays[id] = nil
        if let entry = links.first(where: { $0.value.id == id }) {
            links[entry.key] = nil
            fail(link: id, Self.resultUnknown(entry.value.device))
        }
    }

    /// Closes the channel of a device now, as when its access is revoked. Its waiting calls fail as result unknown.
    package func close(deviceID: String, code: UInt16 = DeviceToolChannels.policyCode) {
        guard let link = links[deviceID] else { return }
        detach(link.id)
        link.close(code)
    }

    /// A frame from the device. It answers a request only on the channel that request went out on.
    package func receive(_ text: String, link: UUID) { receive(DeviceToolFrame(text), link: link) }

    /// The same for a frame the socket decoded already. A frame that answers no waiting call, or one the device sent on another
    /// channel, counts as a stray, and `strayLimit` of them in a row close the channel.
    package func receive(_ decoded: DeviceToolFrame?, link: UUID) {
        guard let decoded, let entry = pending[decoded.id], entry.link == link else {
            stray(link)
            return
        }
        strays[link] = nil
        pending[decoded.id] = nil
        let frame = decoded.object
        let name = links.values.first { $0.id == link }?.device.name ?? "the device"
        switch frame["kind"] as? String {
        case PhoneToolWire.listResult: entry.resume(.listed(frame["tools"] as? [[String: Any]] ?? []))
        case PhoneToolWire.callResult: entry.resume(.called(frame["result"] as? [String: Any] ?? [:]))
        case PhoneToolWire.error:
            entry.resume(.failed(RemoteFailure(status: 502, code: frame["code"] as? String ?? "failed", message: frame["message"] as? String ?? "\(name) could not run the call")))
        default: entry.resume(.failed(RemoteFailure(status: 502, code: "bad_reply", message: "\(name) sent a frame this server does not know")))
        }
    }

    private func stray(_ link: UUID) {
        // A late frame of a channel that is gone has nothing to count against.
        guard links.values.contains(where: { $0.id == link }) else { return }
        let count = (strays[link] ?? 0) + 1
        strays[link] = count
        guard count >= Self.strayLimit, let entry = links.values.first(where: { $0.id == link }) else { return }
        detach(link)
        entry.close(Self.policyCode)
    }

    // MARK: Reachability

    package func isReachable(deviceID: String) -> Bool { links[deviceID] != nil }

    /// The devices with an open channel now.
    package var reachable: [RemoteDevice] { links.values.map(\.device).sorted { $0.name < $1.name } }

    /// The node id the tool row records for a call that ran on `device`. A desktop client may have no node id, and the one it claimed
    /// at pairing is not the server's to trust, so its row names the device id the server assigned. A phone keeps its node id.
    package nonisolated static func ranNode(of device: RemoteDevice) -> String? {
        device.kind == .windows || device.kind == .desktop ? device.id : device.nodeID
    }

    // MARK: The server's side

    /// The device's tools.
    package func list(deviceID: String) async throws -> [RemoteTool] {
        let link = try open(deviceID)
        let answer = await request(link, ["kind": PhoneToolWire.list])
        switch answer {
        case .failed(let failure): throw failure
        case .listed(let tools):
            do {
                let data = try JSONSerialization.data(withJSONObject: tools)
                return try JSONDecoder().decode([RemoteTool].self, from: data)
            } catch {
                throw RemoteFailure(status: 502, code: "bad_reply", message: "\(link.device.name) sent a tool list this server could not read")
            }
        case .called: throw RemoteFailure(status: 502, code: "bad_reply", message: "\(link.device.name) answered a list with a call result")
        }
    }

    /// Runs one tool on the device. The result is the device's own, a refusal included. The `ToolRun` records this server as the asking
    /// device and the device as the running one.
    package func call(deviceID: String, name: String, arguments: [String: Any] = [:], agent: String? = nil) async throws -> (result: RemoteToolResult, run: ToolRun) {
        let link = try open(deviceID)
        let agentID = agent ?? ToolRun.defaultAgent
        let run = ToolRun(name: name, askedNode: macNode(), askedAgent: agentID, ranNode: Self.ranNode(of: link.device), ranName: link.device.name)
        let answer = await request(link, ["kind": PhoneToolWire.call, "name": name, "arguments": arguments, "agent": agentID, "server": serverName()])
        switch answer {
        case .failed(let failure): throw failure
        case .called(let object):
            do {
                let data = try JSONSerialization.data(withJSONObject: object)
                return (try JSONDecoder().decode(RemoteToolResult.self, from: data), run)
            } catch {
                // The device answered, so it ran the call. Say that the result cannot be read, not that nothing ran.
                throw RemoteFailure(status: 502, code: "bad_reply", message: "\(link.device.name) ran \(name) but sent a result this server could not read, so it is not known what happened")
            }
        case .listed: throw RemoteFailure(status: 502, code: "bad_reply", message: "\(link.device.name) answered a call with a list")
        }
    }

    // MARK: Requests

    private func open(_ deviceID: String) throws -> Link {
        guard let link = links[deviceID] else {
            throw RemoteFailure(status: 503, code: "not_reachable", message: "the device is not reachable: it has no open tool channel")
        }
        return link
    }

    /// A call that was sent and has no answer. The device may have run it.
    private static func resultUnknown(_ device: RemoteDevice) -> RemoteFailure {
        RemoteFailure(status: 504, code: "result_unknown", message: "the connection to \(device.name) dropped during the call, so it is not known whether it ran")
    }

    private func request(_ link: Link, _ frame: [String: Any]) async -> Answer {
        let id = UUID().uuidString.lowercased()
        var frame = frame
        frame["id"] = id
        let text = PhoneToolWire.encode(frame)
        let size = text.utf8.count
        if size > Self.maxFrameBytes {
            return .failed(RemoteFailure(status: 413, code: "too_large", message: "the arguments are too large for \(link.device.name): \(size) bytes, the limit is 1 MiB"))
        }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Answer, Never>) in
            pending[id] = Pending(link: link.id) { continuation.resume(returning: $0) }
            link.send(text)
            Task { @MainActor [timeout, weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard let self, let entry = self.pending.removeValue(forKey: id) else { return }
                if let current = self.links[link.device.id], current.id == link.id {
                    current.send(PhoneToolWire.encode(["kind": PhoneToolWire.cancel, "id": id]))
                }
                entry.resume(.failed(Self.resultUnknown(link.device)))
            }
        }
    }

    private func fail(link: UUID, _ failure: RemoteFailure) {
        for (id, entry) in pending where entry.link == link {
            pending[id] = nil
            entry.resume(.failed(failure))
        }
    }
}
