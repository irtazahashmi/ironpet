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
/// Both Macs in a pair hold a token for each other (sync step 4, decision 4). With `issuer` set, this Mac gives the other Mac a token
/// for itself with the pairing request and keeps it working once the pairing went through. A pair made before step 4, or whose token
/// did not arrive, gets one after its next sync (`PUT /v1/sync/peer-token`). Remove and a revoke by the other Mac revoke it too.
///
/// `remove` stops a loop and drops the peer and its token at once, and asks the other Mac to forget this one (decision 6). Until
/// that Mac answers, the request waits in the Keychain under `forgetService`, token included, and is sent again at launch and
/// every `interval`. Data the two already synced stays on both. When the other Mac removes this one, its next answer is 401, and this
/// Mac forgets it the same way, with no request to send.
@MainActor
package final class SyncClients {
    package nonisolated static let tokenService = "ironpet.sync-peer"
    /// The Keychain item of the requests to forget this Mac that the other Macs have not answered yet: one JSON list.
    package nonisolated static let forgetService = "ironpet.sync-peer.forget"
    package nonisolated static let forgetAccount = "pending"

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
    /// The last send of the forget requests. Sends run one after another, outside the queue.
    private var sendTail: Task<Void, Never>?
    private var forgetTimer: Task<Void, Never>?
    /// Gives the Macs this one pairs to a token for this Mac. Nil gives none: they can only read this Mac's sessions.
    package var issuer: PeerTokenIssuer?
    /// The meeting audio exchange each loop runs after its records (sync step 7c). Set before `start`.
    package var audio: MeetingAudioSync?
    /// The peers whose token for this Mac is being given now, so two runs do not give two.
    private var offering: Set<String> = []
    /// When each peer that did not take a token is asked again, the wait before that (`offerWait`), and the address and pin the
    /// token named (`PeerTokenIssuer.key`). A new address or pin is offered at once, whatever the wait.
    private var offerRetry: [String: (after: Date, wait: TimeInterval, endpoint: String)] = [:]
    /// The clock of `offerRetry`. Tests set it.
    package var now: () -> Date = Date.init
    package static let offerRetryFirst: TimeInterval = 60
    package static let offerRetryMost: TimeInterval = 3600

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

    /// The tokens other Macs gave this one for themselves, in the same Keychain service as the tokens of the Macs this one paired to.
    package var peerTokens: PeerTokens { PeerTokens(secrets: secrets) }

    /// This Mac's node id. Nil when `ironpet.db` has no change log.
    package var nodeID: String? { NodeIdentity.nodeID(in: database) }

    /// The node ids of the peers with a loop, in order.
    package var running: [String] { loops.keys.sorted() }

    package func loop(for nodeID: String) -> SyncLoop? { loops[nodeID] }

    /// A client for the Mac `nodeID` with a token this Mac holds for it: the one it got by pairing to that Mac, or the one that Mac
    /// gave this one when it paired here (sync step 4). Nil when this Mac holds neither, or the Keychain needs the user.
    package func client(for nodeID: String) -> IronPetClient? {
        guard let record = peers.peer(nodeID: nodeID) else { return nil }
        switch record.direction {
        case .outbound:
            guard let url = record.endpoint, let token = tokens[nodeID] else { return nil }
            return IronPetClient(endpoint: ServerEndpoint(baseURL: url, pin: record.pin), token: token, node: self.nodeID)
        case .inbound:
            do {
                guard let offer = try peerTokens.read(nodeID: nodeID) else { return nil }
                return IronPetClient(endpoint: offer.serverEndpoint, token: offer.token, node: self.nodeID)
            } catch SecretStoreError.interactionNeeded {
                // After an update changed the app's signature: the Devices page offers Allow Keychain access.
                keychainAccessNeeded = true
                return nil
            } catch {
                return nil
            }
        }
    }

    /// True when a token of a Mac this Mac paired to, a token a Mac that paired here gave this one, or a waiting forget request is in
    /// the Keychain but reading it needs the user,
    /// as after an update changed the app's signature. Those loops wait until the user presses Allow Keychain access on the Devices
    /// page (`grantKeychainAccess`).
    package private(set) var keychainAccessNeeded = false {
        didSet { if keychainAccessNeeded != oldValue { onChange?() } }
    }
    /// Runs on the main actor when `keychainAccessNeeded` changes and when a peer that revoked this Mac is dropped. The Devices page
    /// sets it.
    package var onChange: (@MainActor () -> Void)?

    /// Starts a loop for every outbound peer whose token the Keychain holds, as at launch. The tokens are read off the main actor and
    /// without a Keychain dialog: a peer whose token needs the user waits for `grantKeychainAccess`. A peer without a token is left
    /// alone: the user pairs it again.
    package func start() {
        guard !started else { return }
        started = true
        sendForgets()
        startLoops(allowingPrompt: false)
        checkPeerTokens(allowingPrompt: false)
    }

    /// A token another Mac gave this one cannot be read without the Keychain dialog (`RemoteService.onPeerTokenLocked`, on a sync
    /// request of that Mac): the Devices page offers Allow Keychain access.
    package func peerTokenLocked() {
        keychainAccessNeeded = true
    }

    /// Allow Keychain access on the Devices page: reads the tokens and the waiting forget requests with the Keychain dialog allowed,
    /// then starts the loops that waited. Returns when that is done.
    package func grantKeychainAccess() async {
        started = true
        keychainAccessNeeded = false
        await startLoops(allowingPrompt: true).value
        await checkPeerTokens(allowingPrompt: true).value
        sendForgets(allowingPrompt: true)
        await forgetsSettled()
    }

    @discardableResult
    private func startLoops(allowingPrompt: Bool) -> Task<Void, Never> {
        let outbound = peers.all().filter { $0.direction == .outbound && $0.endpoint != nil && $0.deviceID != nil && loops[$0.nodeID] == nil }
        guard !outbound.isEmpty else { return Task {} }
        let secrets = secrets, service = Self.tokenService
        return Task { [weak self] in
            let (found, locked) = await Task.detached { () -> ([(SyncPeerRecord, String)], Bool) in
                var found: [(SyncPeerRecord, String)] = []
                var locked = false
                for record in outbound {
                    guard let device = record.deviceID else { continue }
                    do {
                        guard let token = try secrets.text(service: service, account: device, allowingPrompt: allowingPrompt) else {
                            NSLog("ironpet: no token for sync peer %@ in the Keychain; pair it again", record.name)
                            continue
                        }
                        found.append((record, token))
                    } catch SecretStoreError.interactionNeeded {
                        locked = true
                    } catch {
                        NSLog("ironpet: could not read the token of sync peer %@: %@", record.name, error.localizedDescription)
                        // After a press of Allow Keychain access, a denied dialog keeps the button so the user can try again.
                        if allowingPrompt { locked = true }
                    }
                }
                return (found, locked)
            }.value
            guard let self, self.started else { return }
            if locked { self.keychainAccessNeeded = true }
            // A Remove during the Keychain read dropped the row, so that peer gets no loop.
            for (record, token) in found where self.loops[record.nodeID] == nil && self.peers.peer(nodeID: record.nodeID)?.direction == .outbound {
                self.run(record, token: token)
            }
        }
    }

    /// Reads the tokens that Macs which paired to this one gave it (`PeerTokens`, accounts `peer.<node>`), off the main actor. Nothing
    /// is kept: a read with the dialog allowed lets later reads pass without it, and one that needs the user shows Allow Keychain
    /// access. A missing token is no error here: that Mac learns it at its next sync (`SyncPage.peerTokenMissing`) and gives a new one.
    @discardableResult
    private func checkPeerTokens(allowingPrompt: Bool) -> Task<Void, Never> {
        let nodes = peers.all().filter { $0.direction == .inbound && $0.kind == .mac }.map(\.nodeID)
        guard !nodes.isEmpty else { return Task {} }
        let tokens = peerTokens
        return Task { [weak self] in
            let locked = await Task.detached { () -> Bool in
                var locked = false
                for node in nodes {
                    do { _ = try tokens.read(nodeID: node, allowingPrompt: allowingPrompt) } catch SecretStoreError.interactionNeeded {
                        locked = true
                    } catch {
                        NSLog("ironpet: could not read the token of a Mac that paired to this one: %@", error.localizedDescription)
                        // After a press of Allow Keychain access, a denied dialog keeps the button so the user can try again.
                        if allowingPrompt { locked = true }
                    }
                }
                return locked
            }.value
            guard let self, self.started, locked else { return }
            self.keychainAccessNeeded = true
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
        let offer = issuer?.offer()
        let flow = PairingFlow(link: link, deviceName: deviceName, nodeID: nodeID, kind: .mac, peer: offer)
        let device: PairedDevice
        do { device = try await flow.run(onWaiting: onWaiting) } catch ClientError.pairingDenied {
            // The other Mac also refuses an Allow when it paired to this Mac while its bubble waited (`RemoteService.decide`).
            throw Refused("The other Mac did not allow the pairing. If it paired to this Mac meanwhile, the two already sync.")
        }
        let record = try add(device)
        // The other Mac kept the token when the user allowed it; from now on it works here. When this fails, the next sync gives a new one.
        if let offer, let issuer {
            issuer.revoke(nodeID: record.nodeID)
            do { try issuer.register(offer, nodeID: record.nodeID, name: record.name) } catch {
                NSLog("ironpet: the token for %@ could not be kept; it gets another after the next sync: %@", record.name, error.localizedDescription)
            }
        }
        return record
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
        offerRetry[node] = nil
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
        offerRetry[nodeID] = nil
        let token = tokens.removeValue(forKey: nodeID)
        // Before the row goes: the issuer finds this Mac's token for the other one through it.
        issuer?.revoke(nodeID: nodeID)
        peers.remove(nodeID: nodeID)
        if let device = record.deviceID {
            let secrets = secrets, name = record.name, endpoint = record.endpoint, pin = record.pin, forget = forget
            // Remove is a press of the user, so the Keychain dialog is allowed.
            enqueueForget(allowingPrompt: true) { list in
                // A peer whose loop never started (no token at launch) may still have one in the Keychain.
                let token = token ?? (try? secrets.text(service: Self.tokenService, account: device, allowingPrompt: true))
                // The token leaves `ironpet.sync-peer` even when the list cannot be read, so no row-less token stays behind.
                try? secrets.delete(service: Self.tokenService, account: device)
                guard var list else {
                    // The request cannot wait in the Keychain, so it gets one try now.
                    NSLog("ironpet: could not keep the request for %@ to forget this Mac; trying it once", name)
                    if let token, let endpoint {
                        Task.detached { try? await forget(ServerEndpoint(baseURL: endpoint, pin: pin), token) }
                    }
                    return nil
                }
                list.removeAll { $0.deviceID == device }
                if let token, let endpoint {
                    list.append(PendingForget(deviceID: device, name: name, endpoint: endpoint, pin: pin, token: token))
                }
                return list
            }
        }
        sendForgets()
        return true
    }

    /// The Mac `nodeID` answered 401: it revoked this Mac's token, because the user removed this Mac there. This Mac forgets it as
    /// `remove` does, without asking it to forget this one, which it already did. Data the two synced stays.
    private func revoked(nodeID: String) {
        loops.removeValue(forKey: nodeID)?.stop()
        tokens.removeValue(forKey: nodeID)
        offerRetry[nodeID] = nil
        guard let record = peers.peer(nodeID: nodeID), record.direction == .outbound else { return }
        NSLog("ironpet: %@ no longer accepts this Mac; removing it", record.name)
        issuer?.revoke(nodeID: nodeID)
        peers.remove(nodeID: nodeID)
        if let device = record.deviceID {
            let secrets = secrets
            Task.detached { try? secrets.delete(service: Self.tokenService, account: device) }
        }
        onChange?()
    }

    /// The forget requests not answered yet, read without a Keychain dialog. Empty when the Keychain needs the user.
    package nonisolated func pendingForgets() -> [PendingForget] {
        (try? Self.readForgets(secrets, allowingPrompt: false)) ?? []
    }

    /// Returns when the forget requests queued and sent so far are done. Tests wait on it.
    package func forgetsSettled() async {
        while true {
            let send = sendTail, tail = forgetTail
            await send?.value
            await tail?.value
            if sendTail == send, forgetTail == tail { return }
        }
    }

    /// Sends every waiting forget request. One the other Mac answers, or answers that it no longer knows the token, is done; one it
    /// cannot answer stays for the next try. While any stays, a timer tries again every `interval`. The requests go out between two
    /// steps of the queue, not inside one, so a Remove never waits on the network. Sends run one after another.
    private func sendForgets(allowingPrompt: Bool = false) {
        let previous = sendTail
        let forget = forget
        sendTail = Task { [weak self] in
            await previous?.value
            // Read after the previous send dropped what it got answered, so no request goes out twice.
            guard let read = self?.enqueueForget(allowingPrompt: allowingPrompt, change: { $0 }) else { return }
            let (outcome, list) = await read.value
            guard let self else { return }
            switch outcome {
            case .locked:
                // Tried again after Allow Keychain access, not by the timer.
                keychainAccessNeeded = true
                scheduleForgets(false)
                return
            case .unreadable:
                // After a press of Allow Keychain access, a denied dialog keeps the button so the user can try again.
                if allowingPrompt { keychainAccessNeeded = true }
                scheduleForgets(true)
                return
            case .done:
                break
            }
            guard !list.isEmpty else { return scheduleForgets(false) }
            let answered = await Self.send(list, forget)
            // The same answer as the read: after Allow Keychain access the item may still need the user for each read.
            let (after, left) = await enqueueForget(allowingPrompt: allowingPrompt) { current in
                current.map { $0.filter { !answered.contains($0) } }
            }.value
            scheduleForgets(after != .done || !left.isEmpty)
        }
    }

    /// The requests the other Macs answered, or answered that they no longer know the token.
    private nonisolated static func send(_ list: [PendingForget], _ forget: Forget) async -> [PendingForget] {
        var answered: [PendingForget] = []
        for entry in list {
            do {
                try await forget(ServerEndpoint(baseURL: entry.endpoint, pin: entry.pin), entry.token)
                answered.append(entry)
            } catch ClientError.unauthorized {
                // The other Mac already revoked the token, so it forgot this one.
                answered.append(entry)
            } catch {}
        }
        return answered
    }

    private func scheduleForgets(_ needed: Bool) {
        // A send that ends after `stop` starts no timer; `start` sends again.
        guard needed, started else {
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

    private enum ForgetOutcome: Sendable {
        /// The list was read and `change` ran on it.
        case done
        /// Reading the list needs the user.
        case locked
        /// The Keychain failed.
        case unreadable
    }

    /// One step of the queue, after the steps queued before: reads the list off the main actor, runs `change` on it (nil when it
    /// could not be read) and writes what `change` returns when that is a list that differs. A list that could not be read is never
    /// written over. The task returns the outcome and the list after the step.
    @discardableResult
    private func enqueueForget(allowingPrompt: Bool, change: @escaping @Sendable ([PendingForget]?) -> [PendingForget]?)
        -> Task<(ForgetOutcome, [PendingForget]), Never> {
        let previous = forgetTail
        let secrets = secrets
        let task = Task { @MainActor () -> (ForgetOutcome, [PendingForget]) in
            await previous?.value
            return await Task.detached { () -> (ForgetOutcome, [PendingForget]) in
                let list: [PendingForget]
                do { list = try Self.readForgets(secrets, allowingPrompt: allowingPrompt) } catch {
                    let locked = (error as? SecretStoreError) == .interactionNeeded
                    if !locked { NSLog("ironpet: could not read the Macs still to tell about a removal: %@", error.localizedDescription) }
                    _ = change(nil)
                    return (locked ? .locked : .unreadable, [])
                }
                guard let next = change(list) else { return (.done, list) }
                if next != list { Self.writeForgets(next, secrets) }
                return (.done, next)
            }.value
        }
        forgetTail = Task { _ = await task.value }
        return task
    }

    /// The list in the Keychain, empty when there is none. A list that no longer decodes is dropped with a log line, so it cannot
    /// block every later Remove; the next write replaces it.
    private nonisolated static func readForgets(_ secrets: any SecretStore, allowingPrompt: Bool) throws -> [PendingForget] {
        guard let data = try secrets.get(service: forgetService, account: forgetAccount, allowingPrompt: allowingPrompt) else { return [] }
        do { return try JSONDecoder().decode([PendingForget].self, from: data) } catch {
            NSLog("ironpet: the list of Macs still to tell about a removal does not decode; starting a new one: %@", error.localizedDescription)
            return []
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
        loop.audio = audio
        loop.onUnauthorized = { [weak self, weak loop] in
            guard let self, let loop, self.loops[node] === loop else { return }
            self.revoked(nodeID: node)
        }
        loop.onSynced = { [weak self, weak loop] report in
            let missing = report.peerTokenMissing
            Task { @MainActor in
                guard let self, let loop, self.loops[node] === loop else { return }
                // The other Mac cannot read the token this Mac gave it, so it no longer counts as confirmed and a new one goes.
                if missing { self.issuer?.unconfirm(nodeID: node) }
                self.offerToken(to: node, peer: peer)
            }
        }
        loops[node] = loop
        loop.start()
    }

    /// After a sync with `node`: until that Mac confirmed it holds a token of this Mac that names where this Mac listens now, this Mac
    /// makes one and gives it with `PUT /v1/sync/peer-token`. That covers a pair from step 3, a token given with the pairing request
    /// that the other Mac did not keep (before step 4, or a failed Keychain write), and a changed address or certificate pin. A Mac
    /// that does not take it is asked again after `offerRetry`'s wait, not after every sync.
    private func offerToken(to node: String, peer: any SyncPeer) {
        guard let issuer, !offering.contains(node), !issuer.isCurrent(for: node), let record = peers.peer(nodeID: node),
              record.direction == .outbound, let offer = issuer.offer(), let client = peer as? any PeerTokenReceiver else { return }
        let endpoint = PeerTokenIssuer.key(endpoint: offer.endpoint, pin: offer.pin)
        if let retry = offerRetry[node], now() < retry.after, retry.endpoint == endpoint { return }
        offering.insert(node)
        Task { [weak self] in
            var refusal: Error?
            do { try await client.offerPeerToken(offer) } catch { refusal = error }
            guard let self else { return }
            offering.remove(node)
            if let refusal {
                NSLog("ironpet: %@ did not take a token for this Mac: %@", record.name, refusal.localizedDescription)
                retryOffer(to: node, endpoint: endpoint, after: refusal)
                return
            }
            // Removed while the request ran: the token is not made to work.
            guard peers.peer(nodeID: node)?.direction == .outbound else { return }
            do {
                try issuer.confirm(offer, nodeID: node, name: record.name)
                offerRetry[node] = nil
            } catch {
                NSLog("ironpet: the token for %@ could not be kept: %@", record.name, error.localizedDescription)
                retryOffer(to: node, endpoint: endpoint, after: error)
            }
        }
    }

    private func retryOffer(to node: String, endpoint: String, after error: Error) {
        let wait = Self.offerWait(after: error, previous: offerRetry[node]?.wait)
        offerRetry[node] = (now().addingTimeInterval(wait), wait, endpoint)
    }

    /// How long this Mac waits before it offers a token again after `error`. A Mac before step 4 answers 404 and is asked again after
    /// `offerRetryMost`, since it may have updated meanwhile. Any other failure doubles `previous`, from `offerRetryFirst` up to
    /// `offerRetryMost`.
    package static func offerWait(after error: Error, previous: TimeInterval?) -> TimeInterval {
        if case ClientError.api(404, _, _) = error { return offerRetryMost }
        return min(max((previous ?? 0) * 2, offerRetryFirst), offerRetryMost)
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
