import Foundation
import IronPetKit

/// The Mac as a sync client: one `SyncLoop` for each Mac this Mac paired to (direction `outbound` in `sync_peers`). A loop runs when
/// the pairing is allowed and at every launch, shortly after a change of this Mac's own, after a peer brought new changes (so a change
/// from one peer goes on to the others), and every 60 seconds.
///
/// One connection per pair (decision 3 of sync step 3): the Mac that pasted the link runs the loop, and the Mac that served the link
/// only answers it. A device that paired to this Mac (`inbound`) gets no loop here.
///
/// The token of each peer is in the Keychain under `tokenService`, with the id the peer gave it as the account. `sync_peers` keeps
/// where the peer listens and its certificate pin, never the token.
@MainActor
package final class SyncClients {
    package static let tokenService = "ironpet.sync-peer"

    /// Why a pairing finished on the other Mac but is not kept here.
    package struct Refused: Error, LocalizedError, Equatable {
        package let message: String
        package init(_ message: String) { self.message = message }
        package var errorDescription: String? { message }
    }

    /// Makes the connection to a peer: the endpoint, the token and this Mac's node id. Tests pass a peer of their own.
    package typealias Connect = @Sendable (ServerEndpoint, String, String?) -> any SyncPeer

    package let database: Database
    package let peers: SyncPeerStore
    private let secrets: any SecretStore
    private let interval: Duration
    private let debounce: Duration
    private let connect: Connect
    /// Runs on the main actor after a peer brought new changes, so the stores read their tables again.
    private let reload: @MainActor () -> Void
    private var loops: [String: SyncLoop] = [:]
    private var started = false
    private var reloadPending = false

    package init(database: Database, secrets: any SecretStore, interval: Duration = .seconds(60), debounce: Duration = .seconds(2),
                 reload: @escaping @MainActor () -> Void = {},
                 connect: @escaping Connect = { IronPetClient(endpoint: $0, token: $1, node: $2) }) {
        self.database = database
        peers = SyncPeerStore(database: database)
        self.secrets = secrets
        self.interval = interval
        self.debounce = debounce
        self.reload = reload
        self.connect = connect
    }

    /// This Mac's node id. Nil when `ironpet.db` has no change log.
    package var nodeID: String? { NodeIdentity.nodeID(in: database) }

    /// The node ids of the peers with a loop, in order.
    package var running: [String] { loops.keys.sorted() }

    package func loop(for nodeID: String) -> SyncLoop? { loops[nodeID] }

    /// Starts a loop for every outbound peer whose token the Keychain holds, as at launch. Reading the tokens can show a Keychain
    /// dialog (after the app's signature changed), so it runs off the main actor. A peer without a token is left alone: the user
    /// pairs it again.
    package func start() {
        guard !started else { return }
        started = true
        let outbound = peers.all().filter { $0.direction == .outbound && $0.endpoint != nil && $0.deviceID != nil }
        guard !outbound.isEmpty else { return }
        let secrets = secrets, service = Self.tokenService
        Task { [weak self] in
            let found = await Task.detached { () -> [(SyncPeerRecord, String)] in
                outbound.compactMap { record in
                    guard let device = record.deviceID else { return nil }
                    do {
                        guard let token = try secrets.text(service: service, account: device, allowingPrompt: true) else {
                            NSLog("ironpet: no token for sync peer %@ in the Keychain; pair it again", record.name)
                            return nil
                        }
                        return (record, token)
                    } catch {
                        NSLog("ironpet: could not read the token of sync peer %@: %@", record.name, error.localizedDescription)
                        return nil
                    }
                }
            }.value
            guard let self, self.started else { return }
            for (record, token) in found where self.loops[record.nodeID] == nil { self.run(record, token: token) }
        }
    }

    /// Stops every loop. What they applied or pushed stays.
    package func stop() {
        started = false
        for loop in loops.values { loop.stop() }
        loops = [:]
    }

    /// Asks every loop for a run, as after a peer pushed new changes to this Mac, so they go on to the Macs this one paired to.
    package func syncAll() {
        for loop in loops.values { loop.syncNow() }
    }

    // MARK: Pairing

    /// Pairs with the Mac that made `link`: asks with the code, waits until the user presses Allow on that Mac, then keeps the peer and
    /// starts its loop. `onWaiting` runs once the other Mac shows its Allow bubble. Throws when the other Mac denies it, the code
    /// expires, or the pairing cannot be kept (`add`).
    @discardableResult
    package func pair(_ link: PairingLink, deviceName: String, onWaiting: @Sendable () -> Void = {}) async throws -> SyncPeerRecord {
        let flow = PairingFlow(link: link, deviceName: deviceName, nodeID: nodeID, kind: .mac)
        let device: PairedDevice
        do { device = try await flow.run(onWaiting: onWaiting) } catch ClientError.pairingDenied {
            // The other Mac also refuses an Allow when it paired to this Mac while its bubble waited (`RemoteService.decide`).
            throw Refused("The other Mac did not allow the pairing. If it paired to this Mac meanwhile, the two already sync.")
        }
        return try add(device)
    }

    /// Keeps a finished pairing: the token in the Keychain, the peer in `sync_peers` as outbound, and a loop that starts now. A
    /// pairing with a Mac already paired out replaces it.
    @discardableResult
    package func add(_ device: PairedDevice) throws -> SyncPeerRecord {
        guard let node = device.nodeID, let record = device.peerRecord else {
            throw Refused("The other Mac did not say which device it is. Update ironpet on it and pair again.")
        }
        if node == nodeID { throw Refused("That is this Mac's own pairing link. Copy the link from the other Mac.") }
        if let existing = peers.peer(nodeID: node), existing.direction == .inbound {
            throw Refused("\(existing.name) already syncs with this Mac, because it paired to this Mac.")
        }
        let old = peers.peer(nodeID: node)
        try secrets.set(Data(device.token.utf8), service: Self.tokenService, account: device.deviceID)
        do {
            try peers.upsert(record)
        } catch {
            try? secrets.delete(service: Self.tokenService, account: device.deviceID)
            throw error
        }
        // The other Mac handed out a new token, so the one under the old pairing's id is of no use.
        if let previous = old?.deviceID, previous != device.deviceID { try? secrets.delete(service: Self.tokenService, account: previous) }
        started = true
        run(record, token: device.token)
        return peers.peer(nodeID: node) ?? record
    }

    // MARK: Loops

    private func run(_ record: SyncPeerRecord, token: String) {
        guard let url = record.endpoint else { return }
        loops.removeValue(forKey: record.nodeID)?.stop()
        let node = record.nodeID
        let local = MacSyncLocal(database: database) { [weak self] in
            Task { @MainActor in self?.applied(from: node) }
        }
        let peer = connect(ServerEndpoint(baseURL: url, pin: record.pin), token, local.nodeID)
        let registration = SyncLoop.Registration(store: peers, nodeID: node) { found in
            var record = record
            record.nodeID = found
            return record
        }
        let loop = SyncLoop(local: local, peer: peer, interval: interval, debounce: debounce, registration: registration)
        loops[node] = loop
        loop.start()
    }

    /// A pull from `node` brought new changes: the stores read their tables again and the other peers get a run, so the changes go on.
    /// A first sync of a long history applies many pages, each calling this, so the reload waits for the main actor's next turn and
    /// covers every page that came in until then.
    private func applied(from node: String) {
        for (other, loop) in loops where other != node { loop.syncNow() }
        guard !reloadPending else { return }
        reloadPending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            reloadPending = false
            reload()
        }
    }
}

extension SecretStore {
    /// The value as trimmed text, nil when missing or blank. Unlike `text(service:account:)` it throws when the store fails, so a
    /// Keychain that would not answer is not taken for a missing token.
    fileprivate func text(service: String, account: String, allowingPrompt: Bool) throws -> String? {
        guard let data = try get(service: service, account: account, allowingPrompt: allowingPrompt) else { return nil }
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}
