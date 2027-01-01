import Foundation
import IronPetKit

/// A device that runs chat sessions, as this Mac knows it (sync step 4c): its name and kind for the labels of Previous chats and the
/// chat header, and whether this Mac can chat in its sessions now.
package struct SessionDevice: Equatable, Sendable {
    package enum Kind: String, Equatable, Sendable {
        case mac, phone
        /// A device that is not paired with this Mac and has not synced its `device` record here yet, so its kind is not known.
        case unknown
    }

    package var node: String
    package var name: String
    package var kind: Kind
    package var isThisMac: Bool
    /// The device is paired with this Mac in either direction. A device that is not is known only from its `device` record, or not at all.
    package var isPaired: Bool
    /// From this Mac's view, as the Devices page shows it. Nil for this Mac and for a device that is not paired with it.
    package var state: SyncPeerState?
    /// This Mac holds a token for the device's server. Only a Mac has one.
    package var hasToken: Bool

    package init(node: String, name: String, kind: Kind, isThisMac: Bool = false, isPaired: Bool = false, state: SyncPeerState? = nil,
                 hasToken: Bool = false) {
        self.node = node
        self.name = name
        self.kind = kind
        self.isThisMac = isThisMac
        self.isPaired = isPaired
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

/// The devices whose sessions this Mac shows: itself, the devices paired with it in either direction, the devices that synced their name
/// (`SyncLog.device`) without being paired with it, and an unnamed device for any other node. Built from the same rows as the Devices page, so a session's device is reachable exactly when its row says so
/// (decision 3: a reachable direct peer, within `SyncPeerRecord.reachableWindow`).
package struct SessionDevices: Equatable, Sendable {
    package static let unknownName = "Another device"

    package var thisNode: String?
    package var thisName: String
    package var devices: [String: SessionDevice]
    package var now: Date
    /// The paired desktop apps, which can run an automation's commands (`device`). A desktop app has no node id, so it is not in `devices`.
    package var desktopApps: [DeviceChoice] = []

    /// `devices` are the rows of `remote_devices`, `peers` those of `sync_peers`, `tokens` the nodes this Mac holds a token for, and
    /// `named` the devices' own `device` records. A paired device keeps the name its row shows on the Devices page.
    package init(thisNode: String?, thisName: String, devices: [RemoteDevice], peers: [SyncPeerRecord], tokens: Set<String>,
                 named: [SyncedDevice] = [], now: Date) {
        self.thisNode = thisNode
        self.thisName = thisName
        self.now = now
        var found: [String: SessionDevice] = [:]
        for device in named where device.node != thisNode {
            found[device.node] = SessionDevice(node: device.node, name: device.name, kind: device.kind == .mac ? .mac : .phone)
        }
        for row in PairedDevices.rows(devices: devices, peers: peers, named: named, now: now) {
            let node: String?, kind: SyncPeerKind
            switch row.link {
            case .inbound(let device): (node, kind) = (device.nodeID, device.kind)
            case .outbound(let peer): (node, kind) = (peer.nodeID, peer.kind)
            }
            guard let node, node != thisNode else { continue }
            let mapped: SessionDevice.Kind = kind == .mac ? .mac : .phone
            found[node] = SessionDevice(node: node, name: row.name, kind: mapped, isPaired: true, state: row.state,
                                        hasToken: mapped == .mac && tokens.contains(node))
        }
        self.devices = found
        self.desktopApps = devices.filter { $0.kind == .windows }.map { DeviceChoice(id: $0.id, name: $0.name, connected: false) }
    }

    /// The same devices with the desktop apps in `ids` marked connected.
    package func withConnectedDesktops(_ ids: Set<String>) -> SessionDevices {
        var copy = self
        copy.desktopApps = desktopApps.map { DeviceChoice(id: $0.id, name: $0.name, connected: ids.contains($0.id)) }
        return copy
    }

    /// The device that runs a session of `owner`. Nil is this Mac, as for a thread saved before sync step 4.
    package func device(_ owner: String?) -> SessionDevice {
        guard let owner, owner != thisNode else {
            return SessionDevice(node: thisNode ?? "", name: thisName, kind: .mac, isThisMac: true, isPaired: true)
        }
        return devices[owner] ?? SessionDevice(node: owner, name: Self.unknownName, kind: .unknown)
    }

    /// A short block for the agent's first turn: the device it runs on and the paired Macs it can name as an automation's host.
    package var agentBlock: String {
        var lines = ["<devices>", "You run on \(thisName)\(thisNode.map { " (\($0))" } ?? "")."]
        let macs = devices.values.filter { $0.kind == .mac && $0.isPaired }.sorted { $0.name < $1.name }
        if macs.isEmpty {
            lines.append("No other Mac is paired.")
        } else {
            lines.append("Paired Macs (pass the node id as host to automations_create or automations_update):")
            for mac in macs {
                let reachable: Bool = { if case .reachable = mac.state { return true } else { return false } }()
                lines.append("- \(mac.name) (\(mac.node)), \(reachable ? "reachable" : "not reachable")")
            }
        }
        if !desktopApps.isEmpty {
            lines.append("Paired desktop apps (pass the id as device to automations_create or automations_update, to run a script's sh(cmd, {device: true}) or a shell action there):")
            for app in desktopApps.sorted(by: { $0.name < $1.name }) {
                lines.append("- \(app.name) (\(app.id)), \(app.connected ? "connected" : "not connected")")
            }
        }
        lines.append("</devices>")
        return lines.joined(separator: "\n")
    }

    /// "Ran on <device name>" for a tool row that ran on a device other than the one that runs its session (`owner`, nil for this Mac).
    /// Nil for a row that ran on the session's own device and for one that does not say where it ran.
    package func ranOn(_ run: ToolRun?, sessionOwner owner: String?) -> String? {
        guard let node = run?.remoteNode(sessionOwner: owner ?? thisNode) else { return nil }
        // A desktop client has no node id of its own, so its row carries the device id and the name the server knew it by.
        if devices[node] == nil, let name = run?.ranName, !name.isEmpty { return "Ran on \(name)" }
        return "Ran on \(device(node).name)"
    }

    /// "Ran on <device name>" for an automation run or log line that another device ran. Nil for this Mac, and for a row with no node.
    package func ranOn(node: String?) -> String? {
        guard let node, node != thisNode else { return nil }
        return "Ran on \(device(node).name)"
    }

    /// Whether this Mac can chat in a session of `owner`, and the notice when it cannot.
    package func access(owner: String?) -> SessionAccess {
        let device = device(owner)
        if device.isThisMac { return .local }
        switch device.kind {
        case .phone:
            // The phone has no server, so nothing can send into its sessions (decision 2), paired with this Mac or not.
            return .readOnly("This chat runs on \(device.name). Continue it there.")
        case .unknown:
            return .readOnly("\(device.name) is not paired with this Mac. This chat is read-only.")
        case .mac:
            // No relaying through another Mac (decision 3).
            guard device.isPaired else { return .readOnly("\(device.name) is not paired with this Mac. This chat is read-only.") }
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
    /// The ids of the desktop apps with an open tool channel now. The server sets it. Without one none counts as connected.
    package static var connectedDesktops: @MainActor () -> Set<String> = { [] }

    private let database: Database
    private weak var clients: SyncClients?
    private let thisName: @MainActor () -> String
    private let now: () -> Date
    /// Tests pass their own client.
    private let connect: (@MainActor (String) -> (any RemoteSessionClient)?)?
    /// The name this Mac last logged as its `device` record, so a read logs it again only after the user renamed the Mac.
    private var loggedName: String?

    package init(database: Database, clients: SyncClients?, thisName: @escaping @MainActor () -> String, now: @escaping () -> Date = Date.init,
                 connect: (@MainActor (String) -> (any RemoteSessionClient)?)? = nil) {
        self.database = database
        self.clients = clients
        self.thisName = thisName
        self.now = now
        self.connect = connect
        logThisMac()
    }

    /// Logs this Mac's name and kind (`SyncLog.device`) when they changed since the last time, so every device names its sessions.
    package func logThisMac(name: String? = nil) {
        let name = name ?? thisName()
        guard name != loggedName else { return }
        do {
            try database.write { try SyncLog.logDevice($0, name: name, kind: .mac) }
            loggedName = name
        } catch {
            NSLog("ironpet: cannot log this Mac's name: \(error.localizedDescription)")
        }
    }

    /// The devices as the tables have them now, with whether this Mac holds a token for `node`, the one Mac the caller asks about.
    /// This runs on the main actor, so the Keychain is read for that Mac alone, and not at all when `held` answers it (a chat with that
    /// Mac already runs). Without `node` no Mac counts as one this Mac can chat with: the labels of Previous chats need only names.
    package func current(tokenFor node: String? = nil, held: Bool? = nil) -> SessionDevices {
        // A rename in Settings reaches the other devices with the next sync after a chat window reads its devices.
        let name = thisName()
        logThisMac(name: name)
        let peers = SyncPeerStore(database: database).all()
        var tokens: Set<String> = []
        if let node, peers.contains(where: { $0.nodeID == node && $0.kind == .mac }), held ?? (client(for: node) != nil) { tokens.insert(node) }
        let named = (try? database.read { try SyncLog.devices($0) }) ?? []
        return SessionDevices(thisNode: NodeIdentity.nodeID(in: database), thisName: name, devices: RemoteStore(database: database).devices(),
                              peers: peers, tokens: tokens, named: named, now: now())
            .withConnectedDesktops(Self.connectedDesktops())
    }

    /// `current` for a request that must not wait for the tables on the main thread: the rows are read on another thread. No Mac counts
    /// as one this Mac can chat with, as for `current` without a node.
    package func currentInBackground() async -> SessionDevices {
        let name = thisName()
        logThisMac(name: name)
        let rows = await ChatDevicesRows.read(database)
        return SessionDevices(thisNode: rows.node, thisName: name, devices: rows.devices, peers: rows.peers, tokens: [], named: rows.named, now: now())
            .withConnectedDesktops(Self.connectedDesktops())
    }

    /// A client for the Mac `node` with a token this Mac holds for it. Nil without one.
    package func client(for node: String) -> (any RemoteSessionClient)? {
        if let connect { return connect(node) }
        return clients?.client(for: node)
    }

    /// A client for the Mac `node` that runs a dashboard, with the token this Mac holds for it. Nil without one.
    package func dashboardClient(for node: String) -> (any DashboardHostClient)? { clients?.client(for: node) }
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
