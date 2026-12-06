import Foundation
import IronPetKit

/// A device that runs chat sessions, as this Mac knows it (sync step 4c): its name and kind for the labels of Previous chats and the
/// chat header, and whether this Mac can chat in its sessions now.
package struct SessionDevice: Equatable, Sendable {
    package enum Kind: String, Equatable, Sendable {
        case mac, phone
        /// A device that is not paired with this Mac. Sync brings its sessions through another Mac, but not its name or kind.
        case unknown
    }

    package var node: String
    package var name: String
    package var kind: Kind
    package var isThisMac: Bool
    /// From this Mac's view, as the Devices page shows it. Nil for this Mac and for a device that is not paired with it.
    package var state: SyncPeerState?
    /// This Mac holds a token for the device's server. Only a Mac has one.
    package var hasToken: Bool

    package init(node: String, name: String, kind: Kind, isThisMac: Bool = false, state: SyncPeerState? = nil, hasToken: Bool = false) {
        self.node = node
        self.name = name
        self.kind = kind
        self.isThisMac = isThisMac
        self.state = state
        self.hasToken = hasToken
    }

    package var symbol: String {
        switch kind {
        case .mac: return SharedSymbols.sourceMac
        case .phone: return SharedSymbols.sourceIPhone
        case .unknown: return SharedSymbols.otherDevice
        }
    }
}

/// What this Mac can do in a chat session.
package enum SessionAccess: Equatable, Sendable {
    /// This Mac runs it.
    case local
    /// Another Mac runs it and is reachable: a message goes to that Mac, its agent answers there (decision 1 of sync step 4).
    case online
    /// Nothing can be sent. The text says why, for the notice above the input.
    case readOnly(String)
}

/// The devices whose sessions this Mac shows: itself, the devices paired with it in either direction, and an unnamed device for any
/// other node. Built from the same rows as the Devices page, so a session's device is reachable exactly when its row says so
/// (decision 3: a reachable direct peer, within `SyncPeerRecord.reachableWindow`).
package struct SessionDevices: Equatable, Sendable {
    package static let unknownName = "Another device"

    package var thisNode: String?
    package var thisName: String
    package var devices: [String: SessionDevice]
    package var now: Date

    /// `devices` are the rows of `remote_devices`, `peers` those of `sync_peers`, and `tokens` the nodes this Mac holds a token for.
    package init(thisNode: String?, thisName: String, devices: [RemoteDevice], peers: [SyncPeerRecord], tokens: Set<String>, now: Date) {
        self.thisNode = thisNode
        self.thisName = thisName
        self.now = now
        var found: [String: SessionDevice] = [:]
        for row in PairedDevices.rows(devices: devices, peers: peers, now: now) {
            let node: String?, kind: SyncPeerKind
            switch row.link {
            case .inbound(let device): (node, kind) = (device.nodeID, device.kind)
            case .outbound(let peer): (node, kind) = (peer.nodeID, peer.kind)
            }
            guard let node, node != thisNode else { continue }
            let mapped: SessionDevice.Kind = kind == .mac ? .mac : .phone
            found[node] = SessionDevice(node: node, name: row.name, kind: mapped, state: row.state, hasToken: mapped == .mac && tokens.contains(node))
        }
        self.devices = found
    }

    /// The device that runs a session of `owner`. Nil is this Mac, as for a thread saved before sync step 4.
    package func device(_ owner: String?) -> SessionDevice {
        guard let owner, owner != thisNode else { return SessionDevice(node: thisNode ?? "", name: thisName, kind: .mac, isThisMac: true) }
        return devices[owner] ?? SessionDevice(node: owner, name: Self.unknownName, kind: .unknown)
    }

    /// Whether this Mac can chat in a session of `owner`, and the notice when it cannot.
    package func access(owner: String?) -> SessionAccess {
        let device = device(owner)
        if device.isThisMac { return .local }
        switch device.kind {
        case .phone:
            // The phone has no server, so nothing can send into its sessions (decision 2).
            return .readOnly("This chat runs on \(device.name). Continue it there.")
        case .unknown:
            return .readOnly("\(device.name) is not paired with this Mac. This chat is read-only.")
        case .mac:
            switch device.state {
            case .reachable?:
                guard device.hasToken else {
                    return .readOnly("\(device.name) has not given this Mac access to its chats yet. This chat is read-only until the two sync.")
                }
                return .online
            case .unreachable(let since?)?:
                return .readOnly("\(device.name) is unreachable since \(PairedDevices.moment(since, now: now)). This chat is read-only.")
            case .unreachable(nil)?, nil:
                return .readOnly("\(device.name) has not been reached yet. This chat is read-only.")
            }
        }
    }
}

/// Reads the devices and their tokens for the chat windows. `IronPetAPI` makes one when it attaches the sync clients; the chat reads
/// `shared`, as it reads `SyncFiles.shared`, since every agent's chat shows the same devices.
@MainActor
package final class ChatDevices {
    package static var shared: ChatDevices?

    private let database: Database
    private weak var clients: SyncClients?
    private let thisName: @MainActor () -> String
    private let now: () -> Date
    /// Tests pass their own client.
    private let connect: (@MainActor (String) -> (any RemoteSessionClient)?)?

    package init(database: Database, clients: SyncClients?, thisName: @escaping @MainActor () -> String, now: @escaping () -> Date = Date.init,
                 connect: (@MainActor (String) -> (any RemoteSessionClient)?)? = nil) {
        self.database = database
        self.clients = clients
        self.thisName = thisName
        self.now = now
        self.connect = connect
    }

    /// The devices as the tables have them now, with whether this Mac holds a token for `node`, the one Mac the caller asks about.
    /// This runs on the main actor, so the Keychain is read for that Mac alone, and not at all when `held` answers it (a chat with that
    /// Mac already runs). Without `node` no Mac counts as one this Mac can chat with: the labels of Previous chats need only names.
    package func current(tokenFor node: String? = nil, held: Bool? = nil) -> SessionDevices {
        let peers = SyncPeerStore(database: database).all()
        var tokens: Set<String> = []
        if let node, peers.contains(where: { $0.nodeID == node && $0.kind == .mac }), held ?? (client(for: node) != nil) { tokens.insert(node) }
        return SessionDevices(thisNode: NodeIdentity.nodeID(in: database), thisName: thisName(), devices: RemoteStore(database: database).devices(),
                              peers: peers, tokens: tokens, now: now())
    }

    /// A client for the Mac `node` with a token this Mac holds for it. Nil without one.
    package func client(for node: String) -> (any RemoteSessionClient)? {
        if let connect { return connect(node) }
        return clients?.client(for: node)
    }
}

/// The calls a chat window makes to the Mac that runs a session (sync step 4b's routes). `IronPetClient` makes them; tests fake them.
package protocol RemoteSessionClient: Sendable {
    func send(threadID: String, text: String, clientID: String) async throws -> RemoteSendResult
    func openChat(etag: String?, agentId: String?) async throws -> ChatRead
    func stop(agentId: String?) async throws
    func image(_ image: SyncedImage) async throws -> Data
}

extension IronPetClient: RemoteSessionClient {
    package func send(threadID: String, text: String, clientID: String) async throws -> RemoteSendResult {
        try await sendMessage(threadID: threadID, text: text, clientID: clientID)
    }

    package func openChat(etag: String?, agentId: String?) async throws -> ChatRead {
        try await chatIfChanged(etag: etag, agentId: agentId)
    }

    package func stop(agentId: String?) async throws { try await stopChat(agentId: agentId) }

    package func image(_ image: SyncedImage) async throws -> Data { try await downloadChatImage(image) }
}
