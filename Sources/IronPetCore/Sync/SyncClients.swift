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
///
/// `remove` stops a loop and drops the peer and its token at once, and asks the other Mac to forget this one (decision 6). Until
/// that Mac answers, the request waits in the Keychain under `forgetService`, token included, and is sent again at launch and
/// every `interval`. Data the two already synced stays on both.
@MainActor
package final class SyncClients {
    package static let tokenService = "ironpet.sync-peer"
    /// The Keychain item of the requests to forget this Mac that the other Macs have not answered yet: one JSON list.
    package static let forgetService = "ironpet.sync-peer.forget"
    package static let forgetAccount = "pending"

    /// Why a pairing finished on the other Mac but is not kept here.
    package struct Refused: Error, LocalizedError, Equatable {
        package let message: String
        package init(_ message: String) { self.message = message }
        package var errorDescription: String? { message }
    }

    /// Makes the connection to a peer: the endpoint, the token and this Mac's node id. Tests pass a peer of their own.
    package typealias Connect = @Sendable (ServerEndpoint, String, String?) -> any SyncPeer
    /// Asks the Mac at the endpoint to revoke the token, `DELETE /v1/devices/me`. Tests pass their own.
    package typealias Forget = @Sendable (ServerEndpoint, String) async throws -> Void

    /// A Mac this Mac removed, until it answers the request to forget this one.
    package struct PendingForget: Codable, Equatable, Sendable {
        package var deviceID: String
        package var name: String
        package var endpoint: URL
        package var pin: String?
        package var token: String
    }

    package let database: Database
    package let peers: SyncPeerStore
    private let secrets: any SecretStore
    private let interval: Duration
    private let debounce: Duration
    private let connect: Connect
    private let forget: Forget
    /// Runs on the main actor after a peer brought new changes, so the stores read their tables again.
    private let reload: @MainActor () -> Void
    private var loops: [String: SyncLoop] = [:]
    /// The token of each running loop, by node id, so `remove` can hand it to the request to forget without reading the Keychain.
    private var tokens: [String: String] = [:]
    private var started = false
    private var reloadPending = false
    /// The last step of the queue of forget requests. Each step reads and writes the Keychain item off the main actor, after the one
    /// before it, so two steps never write over each other.
    private var forgetTail: Task<Void, Never>?
    private var forgetTimer: Task<Void, Never>?

    package init(database: Database, secrets: any SecretStore, interval: Duration = .seconds(60), debounce: Duration = .seconds(2),
                 reload: @escaping @MainActor () -> Void = {},
                 connect: @escaping Connect = { IronPetClient(endpoint: $0, token: $1, node: $2) },
                 forget: @escaping Forget = { try await IronPetClient(endpoint: $0, token: $1).revokeSelf() }) {
        self.database = database
        peers = SyncPeerStore(database: database)
        self.secrets = secrets
        self.interval = interval
        self.debounce = debounce
        self.reload = reload
        self.connect = connect
        self.forget = forget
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
        sendForgets()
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
        tokens = [:]
        forgetTimer?.cancel()
        forgetTimer = nil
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

    // MARK: Remove

    /// Removes a Mac this Mac paired to: stops its loop, deletes its token from the Keychain and its row from `sync_peers`, and asks
    /// that Mac to forget this one, now and, while it cannot be reached, at launch and every `interval` after. Data the two already
    /// synced stays. Returns false when no such outbound peer is known.
    @discardableResult
    package func remove(nodeID: String) -> Bool {
        guard let record = peers.peer(nodeID: nodeID), record.direction == .outbound else { return false }
        loops.removeValue(forKey: nodeID)?.stop()
        let token = tokens.removeValue(forKey: nodeID)
        peers.remove(nodeID: nodeID)
        if let device = record.deviceID {
            let secrets = secrets, name = record.name, endpoint = record.endpoint, pin = record.pin
            enqueueForget { list in
                // A peer whose loop never started (no token at launch) may still have one in the Keychain.
                let token = token ?? (try? secrets.text(service: Self.tokenService, account: device, allowingPrompt: true))
                try? secrets.delete(service: Self.tokenService, account: device)
                list.removeAll { $0.deviceID == device }
                if let token, let endpoint {
                    list.append(PendingForget(deviceID: device, name: name, endpoint: endpoint, pin: pin, token: token))
                }
            }
        }
        sendForgets()
        return true
    }

    /// The forget requests not answered yet. Reads the Keychain, so tests and the app call it off the main actor or with a store that
    /// shows no dialog.
    package nonisolated func pendingForgets() -> [PendingForget] {
        Self.readForgets(secrets) ?? []
    }

    /// Returns when the forget requests queued so far are done. Tests wait on it.
    package func forgetsSettled() async {
        while let tail = forgetTail {
            await tail.value
            if forgetTail == tail { return }
        }
    }

    /// Sends every waiting forget request. One the other Mac answers, or answers that it no longer knows the token, is done; one it
    /// cannot answer stays for the next try. While any stays, a timer tries again every `interval`.
    private func sendForgets() {
        let forget = forget
        enqueueForget(send: { list in
            var left: [PendingForget] = []
            for entry in list {
                do {
                    try await forget(ServerEndpoint(baseURL: entry.endpoint, pin: entry.pin), entry.token)
                } catch ClientError.unauthorized {
                    // The other Mac already revoked the token, so it forgot this one.
                } catch {
                    left.append(entry)
                }
            }
            return left
        }) { [weak self] left in
            self?.scheduleForgets(left > 0)
        }
    }

    private func scheduleForgets(_ needed: Bool) {
        guard needed else {
            forgetTimer?.cancel()
            forgetTimer = nil
            return
        }
        guard forgetTimer == nil else { return }
        let interval = interval
        forgetTimer = Task { [weak self] in
            try? await Task.sleep(for: interval)
            guard !Task.isCancelled, let self else { return }
            self.forgetTimer = nil
            self.sendForgets()
        }
    }

    /// Changes the list in the Keychain, after the steps queued before.
    private func enqueueForget(_ change: @escaping @Sendable (inout [PendingForget]) -> Void) {
        enqueueForget(send: { list in
            var list = list
            change(&list)
            return list
        }) { _ in }
    }

    /// One step of the queue: reads the list, runs `step` on it and writes what it returns when that differs, all off the main actor.
    /// `done` gets the number of entries left. When the Keychain cannot be read the step does nothing, so a list it could not see
    /// is never written over, and `done` gets 1 so a later try reads it again.
    private func enqueueForget(send step: @escaping @Sendable ([PendingForget]) async -> [PendingForget], done: @escaping @MainActor (Int) -> Void) {
        let previous = forgetTail
        let secrets = secrets
        let task = Task { @MainActor in
            await previous?.value
            let left = await Task.detached { () -> Int in
                guard let list = Self.readForgets(secrets) else { return 1 }
                let next = await step(list)
                if next != list { Self.writeForgets(next, secrets) }
                return next.count
            }.value
            done(left)
        }
        forgetTail = task
    }

    /// The list in the Keychain, empty when there is none, nil when the Keychain would not answer or the item is not a list.
    private nonisolated static func readForgets(_ secrets: any SecretStore) -> [PendingForget]? {
        do {
            guard let data = try secrets.get(service: forgetService, account: forgetAccount, allowingPrompt: true) else { return [] }
            return try JSONDecoder().decode([PendingForget].self, from: data)
        } catch {
            NSLog("ironpet: could not read the Macs still to tell about a removal: %@", error.localizedDescription)
            return nil
        }
    }

    private nonisolated static func writeForgets(_ list: [PendingForget], _ secrets: any SecretStore) {
        do {
            if list.isEmpty {
                try secrets.delete(service: forgetService, account: forgetAccount)
            } else {
                try secrets.set(try JSONEncoder().encode(list), service: forgetService, account: forgetAccount)
            }
        } catch {
            NSLog("ironpet: could not keep the Macs still to tell about a removal: %@", error.localizedDescription)
        }
    }

    // MARK: Loops

    private func run(_ record: SyncPeerRecord, token: String) {
        guard let url = record.endpoint else { return }
        loops.removeValue(forKey: record.nodeID)?.stop()
        tokens[record.nodeID] = token
        let node = record.nodeID
        let local = MacSyncLocal(database: database) { [weak self] in
            Task { @MainActor in self?.applied(from: node) }
        }
        let peer = connect(ServerEndpoint(baseURL: url, pin: record.pin), token, local.nodeID)
        // A run that ends after `remove` must not add the peer back.
        let registration = SyncLoop.Registration(store: peers, nodeID: node, existingOnly: true) { found in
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
