import Foundation
import IronPetKit

/// The tool channels paired phones hold open to this Mac (`GET /v1/phone-tools`), and the Mac's calls over them.
///
/// A phone is reachable for tools only while its channel is open. The phone's app opens the channel when it is in front and closes it
/// when iOS moves the app to the background, so there is no state to keep for an absent phone. A list or call for a device with no open
/// channel fails at once with `not_reachable`. Nothing is queued: a call is written to the channel the moment it is made, and a call
/// that was waiting when the channel closed fails with the same error and is never sent again, not even after the phone reconnects.
///
/// The phone runs each call under its own rules and permissions. This class only carries the frames of `PhoneToolWire`.
@MainActor
package final class PhoneToolChannels {
    /// How long a call waits for the phone's answer. The Mac then tells the phone to stop the call.
    package static let callTimeout: TimeInterval = 60

    package init(macNode: @escaping () -> String?, callTimeout: TimeInterval = PhoneToolChannels.callTimeout) {
        self.macNode = macNode
        self.timeout = callTimeout
    }

    private let macNode: () -> String?
    private let timeout: TimeInterval

    private struct Link {
        let id: UUID
        let device: RemoteDevice
        let send: (String) -> Void
        let close: () -> Void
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

    // MARK: The socket's side

    /// Registers an open channel. A device has one: a channel that is already open for it is replaced, and its waiting calls fail.
    package func attach(device: RemoteDevice, send: @escaping (String) -> Void, close: @escaping () -> Void = {}) -> UUID {
        if let old = links[device.id] {
            detach(old.id)
            old.close()
        }
        let link = Link(id: UUID(), device: device, send: send, close: close)
        links[device.id] = link
        return link.id
    }

    /// The channel closed. Its waiting calls fail as not reachable.
    package func detach(_ id: UUID) {
        if let entry = links.first(where: { $0.value.id == id }) {
            links[entry.key] = nil
            fail(link: id, Self.notReachable(entry.value.device))
        }
    }

    /// A frame from the phone. It answers a request only on the channel that request went out on.
    package func receive(_ text: String, link: UUID) {
        guard let frame = PhoneToolWire.decode(text), let id = frame["id"] as? String, let entry = pending[id], entry.link == link else { return }
        pending[id] = nil
        switch frame["kind"] as? String {
        case PhoneToolWire.listResult: entry.resume(.listed(frame["tools"] as? [[String: Any]] ?? []))
        case PhoneToolWire.callResult: entry.resume(.called(frame["result"] as? [String: Any] ?? [:]))
        case PhoneToolWire.error:
            entry.resume(.failed(RemoteFailure(status: 502, code: frame["code"] as? String ?? "failed", message: frame["message"] as? String ?? "the phone could not run the call")))
        default: entry.resume(.failed(RemoteFailure(status: 502, code: "bad_reply", message: "the phone sent a frame the Mac does not know")))
        }
    }

    // MARK: Reachability

    package func isReachable(deviceID: String) -> Bool { links[deviceID] != nil }

    /// The devices with an open channel now.
    package var reachable: [RemoteDevice] { links.values.map(\.device).sorted { $0.name < $1.name } }

    // MARK: The Mac's side

    /// The phone's tools.
    package func list(deviceID: String) async throws -> [RemoteTool] {
        let link = try open(deviceID)
        let answer = await request(link, ["kind": PhoneToolWire.list])
        switch answer {
        case .failed(let failure): throw failure
        case .listed(let tools):
            let data = try JSONSerialization.data(withJSONObject: tools)
            return try JSONDecoder().decode([RemoteTool].self, from: data)
        case .called: throw RemoteFailure(status: 502, code: "bad_reply", message: "the phone answered a list with a call result")
        }
    }

    /// Runs one tool on the phone. The result is the phone's own, a refusal included. The `ToolRun` records the Mac as the asking
    /// device and the phone as the running one.
    package func call(deviceID: String, name: String, arguments: [String: Any] = [:], agent: String? = nil) async throws -> (result: RemoteToolResult, run: ToolRun) {
        let link = try open(deviceID)
        let run = ToolRun(name: name, askedNode: macNode(), askedAgent: agent ?? ToolRun.defaultAgent, ranNode: link.device.nodeID)
        let answer = await request(link, ["kind": PhoneToolWire.call, "name": name, "arguments": arguments])
        switch answer {
        case .failed(let failure): throw failure
        case .called(let object):
            let data = try JSONSerialization.data(withJSONObject: object)
            return (try JSONDecoder().decode(RemoteToolResult.self, from: data), run)
        case .listed: throw RemoteFailure(status: 502, code: "bad_reply", message: "the phone answered a call with a list")
        }
    }

    // MARK: Requests

    private func open(_ deviceID: String) throws -> Link {
        guard let link = links[deviceID] else {
            throw RemoteFailure(status: 503, code: "not_reachable", message: "the phone is not reachable: its app is not open")
        }
        return link
    }

    private static func notReachable(_ device: RemoteDevice) -> RemoteFailure {
        RemoteFailure(status: 503, code: "not_reachable", message: "\(device.name) is not reachable: its app closed the channel")
    }

    private func request(_ link: Link, _ frame: [String: Any]) async -> Answer {
        let id = UUID().uuidString.lowercased()
        var frame = frame
        frame["id"] = id
        return await withCheckedContinuation { (continuation: CheckedContinuation<Answer, Never>) in
            pending[id] = Pending(link: link.id) { continuation.resume(returning: $0) }
            link.send(PhoneToolWire.encode(frame))
            Task { @MainActor [timeout, weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard let self, let entry = self.pending.removeValue(forKey: id) else { return }
                self.links[link.device.id].map { $0.send(PhoneToolWire.encode(["kind": PhoneToolWire.cancel, "id": id])) }
                entry.resume(.failed(RemoteFailure(status: 504, code: "timeout", message: "the phone did not answer within \(Int(self.timeout)) seconds")))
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
