import Foundation
import IronPetKit

/// A pairing code on screen: what goes into the QR code.
package struct RemotePairingCode: Equatable {
    package init(code: String, fingerprint: String, expires: Date) {
        self.code = code
        self.fingerprint = fingerprint
        self.expires = expires
    }

    package var code: String
    /// SHA-256 of the Mac's TLS certificate, in hex.
    package var fingerprint: String
    package var expires: Date
}

/// A phone that sent a valid code and waits for the user to press Allow or Deny.
package struct RemotePairingRequest: Equatable, Identifiable {
    package init(id: String, deviceName: String, created: Date, kind: SyncPeerKind = .phone, comparison: String? = nil) {
        self.id = id
        self.deviceName = deviceName
        self.created = created
        self.kind = kind
        self.comparison = comparison
    }

    /// Six digits the user checks against the phone's screen. Set when the phone asked to pair (issue 704), nil for a QR or link pairing.
    package var comparison: String?

    package var id: String
    package var deviceName: String
    package var created: Date
    /// A Mac pastes the pairing link; a phone scans the code.
    package var kind: SyncPeerKind
}

/// What `POST /v1/pair` answers with when the code was good.
package struct RemotePairAccepted: Equatable {
    package init(pairingID: String, secret: String, expiresIn: Int) {
        self.pairingID = pairingID
        self.secret = secret
        self.expiresIn = expiresIn
    }

    package var pairingID: String
    package var secret: String
    package var expiresIn: Int
}

package enum RemotePairResult: Equatable {
    case accepted(RemotePairAccepted)
    case invalid(String)
    case unauthorized
    case limited(retryAfter: Int)
}

/// What `POST /v1/pair/ask` answers with: a phone asked to pair without a code from this Mac.
package enum RemoteRevealResult: Equatable {
    case revealed
    case invalid(String)
    case unauthorized
    case limited(retryAfter: Int)
}

package struct RemoteAskAccepted: Equatable {
    package var pairingID: String
    package var secret: String
    package var expiresIn: Int
    package var macNonce: String
    /// The kind the device gets when allowed, so a client can tell a server that ignores `device_kind` from one that took it.
    package var kind: SyncPeerKind = .phone
}

package enum RemoteAskResult: Equatable {
    case accepted(RemoteAskAccepted)
    case invalid(String)
    /// Too many requests, or an Allow bubble is already waiting.
    case limited(retryAfter: Int)
}

/// What typing a short code on the Mac did.
package enum RemoteShortCodeResult: Equatable {
    /// A waiting request had that code, and its Allow bubble shows now. The name is the phone's.
    case matched(deviceName: String)
    case wrong
    /// Too many wrong codes. Typing is closed for a while.
    case locked(retryAfter: Int)
}

package enum RemotePollResult: Equatable {
    case pending
    /// `nodeID` and `name` are this Mac's, for the device's list of peers.
    case allowed(token: String, deviceID: String, nodeID: String?, name: String)
    case denied
    case expired
    /// The token was already handed out once.
    case gone
    case unauthorized
    case limited(retryAfter: Int)
}

/// Whether a device may make a screen request now.
package enum RemoteScreenGate: Equatable {
    case allowed
    /// The device lacks the `screen` scope.
    case forbidden
    case limited(retryAfter: Int)
}

package enum RemoteAuthResult: Equatable {
    case device(RemoteDevice)
    case unauthorized
    case limited(retryAfter: Int)
    /// The device table could not be read. The server answers 503, never 401, since a device that syncs takes a 401 for a removal.
    case unavailable
}

/// What `POST /v1/devices/watch` returns when an already-paired device mints a separate token for an Apple Watch.
package struct RemoteWatchDeviceIssued: Equatable, Sendable {
    package var deviceID: String
    package var token: String
    package var name: String

    package init(deviceID: String, token: String, name: String) {
        self.deviceID = deviceID
        self.token = token
        self.name = name
    }
}

package enum RemoteWatchIssueResult: Equatable, Sendable {
    case issued(RemoteWatchDeviceIssued)
    case invalid(String)
    case forbidden(String)
    case failed(String)
}

/// The rules of the remote API that do not depend on HTTP: pairing, device tokens, rate limits and open sockets. The server calls it from
/// its own threads, so all state sits behind one lock. Nothing here reads a store of the app: the Mac side sets the closures below.
package final class RemoteService: @unchecked Sendable {
    package static let codeLifetime: TimeInterval = 300
    package static let maxWrongCodes = 5
    package static let pairAttemptsPerMinute = 5
    /// Requests that start on a phone (issue 704). Nothing authenticates them, so each limit is small and a request lives briefly.
    package static let asksPerMinute = 5
    package static let askLifetime: TimeInterval = 120
    package static let openAsks = 3
    package static let shortCodeTriesPerMinute = 5
    package static let unauthenticatedPerMinute = 10
    package static let lockout: TimeInterval = 300
    package static let socketsPerDevice = 3
    package static let burst = 20.0
    package static let sustained = 5.0
    /// Written to `last_seen` at most this often per device, so a chatty client does not write on every request.
    package static let touchInterval: TimeInterval = 30
    /// Screen requests one device may make in an hour. The next one gets 429.
    package static let screenPerHour = 200
    /// Batches of captures one desktop app may post in an hour. They count apart from the reads above, so a client that keeps history
    /// does not use up the reads of its own Screen page. The next one gets 429.
    package static let screenIngestPerHour = 720

    package let store: RemoteStore
    package let identity: RemoteIdentity
    /// Called after the certificate was replaced, from whatever thread rotated it. A host that serves TLS restarts its listener here,
    /// since the listener still presents the old certificate and the next pairing link would carry the new hash.
    package var onIdentityRotated: (() -> Void)?
    private let now: () -> Date
    private let lock = NSLock()

    /// The service's clock, which the access log uses too, so a test that moves the clock moves the log with it.
    package var currentTime: Date { now() }

    /// A valid code arrived. The Mac shows Allow and Deny and calls `decide`.
    package var onPairingRequest: (@Sendable (RemotePairingRequest) -> Void)?
    /// A phone or a desktop app paired with a valid code and was admitted at once, with no Allow. `local` is true when it paired on this
    /// computer's loopback listener, so the Mac shows no notice for its own desktop app. A Mac pairing and a request that starts on a
    /// phone still go through `onPairingRequest`.
    package var onDevicePaired: (@Sendable (RemoteDevice, _ local: Bool) -> Void)?
    /// A request was decided or expired, so its bubble can go.
    package var onPairingResolved: (@Sendable (String) -> Void)?
    /// Five wrong codes closed the pairing screen.
    package var onPairingClosed: (@Sendable () -> Void)?
    /// Too many unauthenticated requests: shown once per lockout.
    package var onAuthBurst: (@Sendable () -> Void)?
    /// The device list changed.
    package var onDevicesChanged: (@Sendable () -> Void)?
    /// This Mac's name, handed to a device at pairing for its list of peers. The Mac app sets the computer name.
    package var hostName: @Sendable () -> String = { ProcessInfo.processInfo.hostName }
    package var activity: (@Sendable (ActivityEvent) -> Void)?
    /// Where this Mac keeps the tokens other Macs gave it for themselves (sync step 4, decision 4). Nil keeps none: a Mac that pairs
    /// to this one can then only be read from here.
    package var peerTokens: PeerTokens?
    /// Called when a token another Mac gave this one cannot be read without the Keychain dialog. `RemoteController` points it at
    /// `SyncClients`, which shows Allow Keychain access.
    package var onPeerTokenLocked: (@Sendable () -> Void)?
    /// Asks another Mac to revoke the token it gave this one, `DELETE /v1/devices/me`. Tests pass their own.
    package var forgetPeer: @Sendable (ServerEndpoint, String) async throws -> Void = { try await IronPetClient(endpoint: $0, token: $1).revokeSelf() }

    private struct Pending {
        /// `hidden` is a request that started on a phone and shows no Allow bubble yet: it waits for the phone to reveal its nonce and, in the
        /// fallback, for its short code to be typed on this Mac.
        enum State { case hidden, waiting, allowed(token: String, deviceID: String), denied, delivered }
        var id: String
        var name: String
        var secretHash: String
        var publicKey: String?
        var nodeID: String?
        var kind: SyncPeerKind
        /// The token a Mac gave this one for itself with its request, kept when the user allows it.
        var peer: PeerTokenOffer?
        var created: Date
        var state: State
        /// The six digits of a request that started on the phone.
        var comparison: String?
        var phoneStarted = false
        /// The pairing request came straight in on the loopback listener, with no forwarded origin.
        var local = false
        /// SHA-256 of the phone's nonce, which it sent before it saw `macNonce`. The phone reveals the nonce afterwards.
        var phoneCommit: String?
        var macNonce: String?
        var revealed = false
        /// The fallback's short code, hashed, and whether it was typed on this Mac.
        var codeHash: String?
        var codeTyped = false
    }

    private struct Window {
        var hits: [Date] = []
        /// Records a hit and says whether it is within `limit` for the last `span` seconds.
        mutating func hit(at now: Date, limit: Int, span: TimeInterval) -> Bool {
            hits.removeAll { now.timeIntervalSince($0) >= span }
            guard hits.count < limit else { return false }
            hits.append(now)
            return true
        }
    }

    private struct Bucket {
        var tokens: Double
        var updated: Date
    }

    private var pending: [String: Pending] = [:]
    private var wrongCodes = 0
    private var pairWindow = Window()
    private var askWindow = Window()
    private var shortCodeWindow = Window()
    private var unauthWindow = Window()
    private var lockedUntil: Date?
    private var buckets: [String: Bucket] = [:]
    private var touched: [String: Date] = [:]
    private var screenWindows: [String: Window] = [:]
    private var screenIngestWindows: [String: Window] = [:]
    private var sockets: [UUID: (device: String, kind: String, close: @Sendable () -> Void)] = [:]
    private var lastPrune = Date.distantPast

    package init(store: RemoteStore, identity: RemoteIdentity, now: @escaping () -> Date = Date.init) {
        self.store = store
        self.identity = identity
        self.now = now
    }

    // MARK: Pairing codes

    /// Makes a code that works once for five minutes. Only its hash is stored.
    package func newPairingCode() -> RemotePairingCode {
        identity.ensure()
        let code = RemoteHash.random(16)
        let at = now()
        store.addCode(hash: RemoteHash.hex(code), now: at, ttl: Self.codeLifetime)
        lock.lock()
        wrongCodes = 0
        lock.unlock()
        prune(at)
        return RemotePairingCode(code: code, fingerprint: identity.fingerprint, expires: at.addingTimeInterval(Self.codeLifetime))
    }

    /// Stops every code that is still unused.
    package func closePairing() { store.closeCodes() }

    /// `nodeID` and `kind` are what the device says of itself; a device before sync step 3 sends neither and counts as a phone.
    /// `peer` is the token a Mac gives this one for itself (sync step 4). Only a Mac that names its node may give one.
    package func pair(code: String, deviceName: String, publicKey: String?, nodeID: String? = nil, kind: String? = nil,
                      peer: PeerTokenOffer? = nil, local: Bool = false) -> RemotePairResult {
        let at = now()
        lock.lock()
        let allowed = pairWindow.hit(at: at, limit: Self.pairAttemptsPerMinute, span: 60)
        lock.unlock()
        guard allowed else { return .limited(retryAfter: 60) }
        let name = Self.cleanName(deviceName)
        guard !code.isEmpty, code.count <= 128 else { return .unauthorized }
        guard !name.isEmpty else { return .invalid("device_name is required") }
        if let nodeID, !SyncPeerStore.isValidNodeID(nodeID) { return .invalid("node_id must be a node id") }
        guard let deviceKind = kind.map(SyncPeerKind.init(rawValue:)) ?? .phone, deviceKind != .watch else { return .invalid("device_kind must be phone, mac or windows") }
        if let peer, !(peer.isValid && deviceKind == .mac && nodeID != nil) { return .invalid("peer must be a token of a Mac that names its node") }
        // This Mac's own link pasted into itself: refused before a device and a peer row for this Mac's own node are made.
        if let nodeID, nodeID == store.nodeID { return .invalid("That is this Mac's own pairing link. Copy the link from the other Mac.") }
        // One connection per pair: a Mac this Mac already connects to syncs through that loop, so it does not also connect here.
        if let nodeID, store.peers.peer(nodeID: nodeID)?.direction == .outbound {
            return .invalid("That Mac already syncs with this one, because it paired to this one.")
        }
        guard store.consumeCode(hash: RemoteHash.hex(code), now: at) else {
            lock.lock()
            wrongCodes += 1
            let close = wrongCodes >= Self.maxWrongCodes
            if close { wrongCodes = 0 }
            lock.unlock()
            if close {
                store.closeCodes()
                onPairingClosed?()
            }
            return .unauthorized
        }
        let id = UUID().uuidString.lowercased()
        let secret = RemoteHash.random(32)
        var request = Pending(id: id, name: name, secretHash: RemoteHash.hex(secret), publicKey: publicKey.map { String($0.prefix(256)) }, nodeID: nodeID,
                              kind: deviceKind, peer: peer, created: at, state: .waiting)
        request.local = local
        // The code is the only check for a phone or a desktop app, so a valid one admits it at once. A Mac still waits for Allow.
        if deviceKind != .mac {
            lock.lock()
            let device = admitLocked(&request, at: at, scopes: deviceKind == .windows ? [RemoteScope.desktop] : [])
            pending[id] = request
            lock.unlock()
            activity?(ActivityEvent(at: at, kind: ActivityEvent.Kind(device != nil ? "remote.paired" : "remote.denied"), ref: id,
                                    title: device != nil ? "Paired \(name)" : "Refused pairing with \(name)"))
            onDevicesChanged?()
            if let device { onDevicePaired?(device, local) }
            return .accepted(RemotePairAccepted(pairingID: id, secret: secret, expiresIn: Int(Self.codeLifetime)))
        }
        lock.lock()
        pending[id] = request
        lock.unlock()
        onPairingRequest?(RemotePairingRequest(id: id, deviceName: name, created: at, kind: deviceKind))
        return .accepted(RemotePairAccepted(pairingID: id, secret: secret, expiresIn: Int(Self.codeLifetime)))
    }


    // MARK: Pairing that starts on the phone

    /// A phone asks to pair without a code from this Mac. No token or data exists before the user presses Allow, and the Allow bubble shows
    /// six digits from this Mac's certificate and both sides' random values, so the user can tell a device in the middle.
    ///
    /// The digits are committed before they can be ground. The phone sends the SHA-256 of its nonce here (`nonceCommit`), this Mac answers
    /// with its own nonce, and only then does the phone reveal its nonce (`revealPairing`). A device in the middle that relays the
    /// exchange has to give the phone this Mac's nonce, or one of its own, before it learns the phone's nonce, so it cannot pick a nonce
    /// that makes both screens show the same digits.
    ///
    /// The bubble shows after the reveal. With `shortCode` (the fallback) it also waits until the same code is typed on this Mac
    /// (`submitShortCode`). A request nobody finishes is dropped after `askLifetime`. Only a phone or a desktop app asks: a Mac pairs with a link.
    package func askPairing(deviceName: String, nodeID: String?, nonceCommit: String, shortCode: String?, kind: SyncPeerKind = .phone) -> RemoteAskResult {
        let at = now()
        // The kind is the client's word. Only a phone or a desktop app asks: a Mac pairs with a link, and a watch pairs through its phone.
        guard kind == .phone || kind == .windows else { return .invalid("device_kind must be phone or windows") }
        lock.lock()
        let allowed = askWindow.hit(at: at, limit: Self.asksPerMinute, span: 60)
        lock.unlock()
        guard allowed else { return .limited(retryAfter: 60) }
        let name = Self.cleanName(deviceName)
        guard !name.isEmpty else { return .invalid("device_name is required") }
        guard nonceCommit.count == 64, nonceCommit.allSatisfy({ $0.isHexDigit }) else { return .invalid("nonce_commit must be a SHA-256 in hex") }
        if let nodeID, !SyncPeerStore.isValidNodeID(nodeID) { return .invalid("node_id must be a node id") }
        if let nodeID, nodeID == store.nodeID { return .invalid("That is this Mac's own node.") }
        var hash: String?
        if let shortCode {
            guard let code = ShortPairingCode.normalize(shortCode) else { return .invalid("short_code must be \(ShortPairingCode.length) letters and digits") }
            hash = RemoteHash.hex(code)
        }
        identity.ensure()
        let macNonce = PairingComparison.nonce()
        let id = UUID().uuidString.lowercased()
        let secret = RemoteHash.random(32)
        lock.lock()
        pruneAsks(at)
        let open = pending.values.filter { $0.phoneStarted && Self.isOpen($0.state) }
        // One Allow bubble at a time, and a few requests in preparation, so a device on the network cannot fill the screen.
        let bubbleWaiting = open.contains { if case .waiting = $0.state { return true } else { return false } }
        guard open.count < Self.openAsks, !bubbleWaiting else {
            lock.unlock()
            return .limited(retryAfter: 30)
        }
        var request = Pending(id: id, name: name, secretHash: RemoteHash.hex(secret), publicKey: nil, nodeID: nodeID, kind: kind, peer: nil, created: at,
                              state: .hidden, comparison: nil, phoneStarted: true)
        request.phoneCommit = nonceCommit.lowercased()
        request.macNonce = macNonce
        request.codeHash = hash
        pending[id] = request
        lock.unlock()
        return .accepted(RemoteAskAccepted(pairingID: id, secret: secret, expiresIn: Int(Self.askLifetime), macNonce: macNonce, kind: kind))
    }

    /// The phone reveals the nonce it committed to. A nonce that does not match the commitment ends the request, so only one try exists.
    package func revealPairing(id: String, secret: String, nonce: String) -> RemoteRevealResult {
        let at = now()
        lock.lock()
        guard let request = pending[id], request.phoneStarted, RemoteHash.equal(request.secretHash, RemoteHash.hex(secret)) else {
            lock.unlock()
            if case .limited(let seconds) = failedAuthentication() { return .limited(retryAfter: seconds) }
            return .unauthorized
        }
        guard case .hidden = request.state, !request.revealed, at.timeIntervalSince(request.created) < Self.askLifetime else {
            lock.unlock()
            return .invalid("this request is not waiting for a nonce")
        }
        guard PairingComparison.nonceRange.contains(nonce.count), nonce.allSatisfy({ $0.isHexDigit }),
              let commit = request.phoneCommit, RemoteHash.equal(commit, RemoteHash.hex(nonce)), let macNonce = request.macNonce else {
            pending[id] = nil
            lock.unlock()
            return .invalid("the nonce does not match its commitment")
        }
        var next = request
        next.revealed = true
        next.comparison = PairingComparison.code(fingerprint: identity.fingerprint, phoneNonce: nonce, macNonce: macNonce)
        let shown = showIfReady(&next, at: at)
        pending[id] = next
        lock.unlock()
        if shown { onPairingRequest?(RemotePairingRequest(id: next.id, deviceName: next.name, created: at, kind: next.kind, comparison: next.comparison)) }
        return .revealed
    }

    /// Moves a request that has everything it needs to the state with the Allow bubble. The lock is held.
    private func showIfReady(_ request: inout Pending, at: Date) -> Bool {
        guard case .hidden = request.state, request.revealed, request.codeHash == nil || request.codeTyped else { return false }
        request.state = .waiting
        request.created = at
        return true
    }

    private static func isOpen(_ state: Pending.State) -> Bool {
        switch state {
        case .hidden, .waiting: return true
        default: return false
        }
    }

    /// Drops requests nobody answered. The lock is held.
    private func pruneAsks(_ at: Date) {
        for (id, request) in pending where request.phoneStarted && Self.isOpen(request.state) && at.timeIntervalSince(request.created) >= Self.askLifetime {
            if case .waiting = request.state { onPairingResolved?(id) }
            pending[id] = nil
        }
    }

    /// The user typed a short code, or pasted the link that holds it, on this Mac. A request with that code is ready for its Allow bubble,
    /// which shows once the phone has revealed its nonce (at once when it already has). Wrong codes are counted, and after
    /// `shortCodeTriesPerMinute` in a minute typing is locked for the rest of it.
    package func submitShortCode(_ input: String) -> RemoteShortCodeResult {
        let at = now()
        lock.lock()
        guard shortCodeWindow.hit(at: at, limit: Self.shortCodeTriesPerMinute, span: 60) else {
            lock.unlock()
            return .locked(retryAfter: 60)
        }
        pruneAsks(at)
        guard let code = ShortPairingCode.normalize(input) else {
            lock.unlock()
            return .wrong
        }
        let hash = RemoteHash.hex(code)
        var matched: Pending?
        var shown = false
        for (id, request) in pending {
            guard case .hidden = request.state, !request.codeTyped, let expected = request.codeHash, RemoteHash.equal(expected, hash) else { continue }
            var next = request
            next.codeTyped = true
            shown = showIfReady(&next, at: at)
            pending[id] = next
            matched = next
            break
        }
        lock.unlock()
        guard let matched else { return .wrong }
        if shown { onPairingRequest?(RemotePairingRequest(id: matched.id, deviceName: matched.name, created: at, kind: matched.kind, comparison: matched.comparison)) }
        return .matched(deviceName: matched.name)
    }

    /// The name goes into a bubble, so it is one line of printable text and at most 60 characters.
    package static func cleanName(_ raw: String) -> String {
        let printable = raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }
        return String(String.UnicodeScalarView(printable)).trimmingCharacters(in: .whitespaces).prefix(60).description
    }

    /// Makes the token, the device row and the peer record of an allowed request, and sets its state to `.allowed`, or to `.denied` when
    /// the row cannot be saved. Call it with the lock held. Returns the device when it was saved.
    @discardableResult
    private func admitLocked(_ request: inout Pending, at: Date, scopes: Set<String> = []) -> RemoteDevice? {
        let token = "ipt_" + RemoteHash.random(32)
        var device = RemoteDevice(id: UUID().uuidString.lowercased(), name: request.name, created: at, lastSeen: nil, origin: nil, publicKey: request.publicKey,
                                  nodeID: request.nodeID, kind: request.kind, localPairing: request.local)
        device.scopes = scopes
        do {
            try store.add(device, tokenHash: RemoteHash.hex(token))
            request.state = .allowed(token: token, deviceID: device.id)
            // The device connects to this Mac, so it is an inbound peer. One paired before sync step 3 is added at its first sync.
            if let record = Self.peerRecord(device) {
                do { try store.peers.upsert(record, now: at) } catch { NSLog("ironpet: the paired device could not be added to the peers: \(error.localizedDescription)") }
            }
            // A Mac's token for itself: this Mac can now send into its sessions too.
            if let peer = request.peer, let node = request.nodeID {
                do { try peerTokens?.save(peer, nodeID: node) } catch { NSLog("ironpet: the token of %@ could not be kept: %@", request.name, error.localizedDescription) }
            }
            return device
        } catch {
            NSLog("ironpet: remote device could not be saved: \(error.localizedDescription)")
            request.state = .denied
            return nil
        }
    }

    /// The user pressed Allow or Deny. A request that is not waiting any more is ignored.
    package func decide(_ id: String, allow: Bool) {
        let at = now()
        lock.lock()
        guard var request = pending[id], case .waiting = request.state,
              at.timeIntervalSince(request.created) < (request.phoneStarted ? Self.askLifetime : Self.codeLifetime) else {
            lock.unlock()
            return
        }
        // Two Macs that paste each other's links at once: this Mac paired out to that node while its Allow bubble waited, so allowing
        // it too would make a second connection for the pair (decision 3).
        let pairedOut = request.nodeID.map { store.peers.peer(nodeID: $0)?.direction == .outbound } ?? false
        if allow && !pairedOut {
            // A desktop app that asked gets Full control, as one that paired with a code does. Allow on a connected device is the check.
            admitLocked(&request, at: at, scopes: request.kind == .windows ? [RemoteScope.desktop] : [])
        } else {
            request.state = .denied
        }
        pending[id] = request
        let allowed: Bool = { if case .allowed = request.state { return true } else { return false } }()
        lock.unlock()
        activity?(ActivityEvent(at: at, kind: ActivityEvent.Kind(allowed ? "remote.paired" : "remote.denied"), ref: id,
                                title: allowed ? "Paired \(request.name)" : "Refused pairing with \(request.name)"))
        onPairingResolved?(id)
        onDevicesChanged?()
    }

    package func poll(id: String, secret: String) -> RemotePollResult {
        let at = now()
        lock.lock()
        guard var request = pending[id], RemoteHash.equal(request.secretHash, RemoteHash.hex(secret)) else {
            lock.unlock()
            return failedAuthentication()
        }
        let handedOut: (token: String, deviceID: String)?
        switch request.state {
        case .hidden:
            lock.unlock()
            return at.timeIntervalSince(request.created) >= Self.askLifetime ? .expired : .pending
        case .waiting:
            lock.unlock()
            return at.timeIntervalSince(request.created) >= (request.phoneStarted ? Self.askLifetime : Self.codeLifetime) ? .expired : .pending
        case .allowed(let token, let deviceID):
            request.state = .delivered
            pending[id] = request
            handedOut = (token, deviceID)
        case .denied:
            handedOut = nil
        case .delivered:
            lock.unlock()
            return .gone
        }
        lock.unlock()
        guard let handedOut else { return .denied }
        // Read outside the lock: the computer name can take a moment, and every request's authentication waits on the lock.
        return .allowed(token: handedOut.token, deviceID: handedOut.deviceID, nodeID: store.nodeID, name: Self.cleanName(hostName()))
    }

    // MARK: Authentication

    /// Reads a bearer token and finds its device. With `count` false nothing is recorded, for a check that another request repeats.
    package func authenticate(authorization: String?, origin: String?, count: Bool = true) -> RemoteAuthResult {
        let at = now()
        let found: RemoteDevice?
        do { found = try Self.bearer(authorization).flatMap { try store.device(tokenHash: RemoteHash.hex($0)) } } catch {
            NSLog("ironpet: could not read the paired devices to check a token: %@", error.localizedDescription)
            return .unavailable
        }
        if let device = found {
            guard count else { return .device(device) }
            lock.lock()
            var bucket = buckets[device.id] ?? Bucket(tokens: Self.burst, updated: at)
            bucket.tokens = min(Self.burst, bucket.tokens + max(0, at.timeIntervalSince(bucket.updated)) * Self.sustained)
            bucket.updated = at
            let ok = bucket.tokens >= 1
            if ok { bucket.tokens -= 1 }
            buckets[device.id] = bucket
            let due = touched[device.id].map { at.timeIntervalSince($0) >= Self.touchInterval } ?? true
            if ok, due { touched[device.id] = at }
            lock.unlock()
            guard ok else { return .limited(retryAfter: 1) }
            if due { store.touch(device.id, at: at, origin: origin.map { String($0.prefix(200)) }) }
            return .device(device)
        }
        guard count else { return .unauthorized }
        switch failedAuthentication() {
        case .limited(let seconds): return .limited(retryAfter: seconds)
        default: return .unauthorized
        }
    }

    /// Counts one request that carried no valid token. The eleventh in a minute starts a lockout of five minutes.
    private func failedAuthentication() -> RemotePollResult {
        let at = now()
        lock.lock()
        if let until = lockedUntil, until > at {
            lock.unlock()
            return .limited(retryAfter: max(1, Int(until.timeIntervalSince(at).rounded(.up))))
        }
        lockedUntil = nil
        let within = unauthWindow.hit(at: at, limit: Self.unauthenticatedPerMinute, span: 60)
        if !within { lockedUntil = at.addingTimeInterval(Self.lockout) }
        lock.unlock()
        guard !within else { return .unauthorized }
        onAuthBurst?()
        activity?(ActivityEvent(at: at, kind: ActivityEvent.Kind("remote.blocked"), ref: "auth", title: "Blocked requests to the remote API without a valid token"))
        return .limited(retryAfter: Int(Self.lockout))
    }

    package static func bearer(_ header: String?) -> String? {
        guard let header else { return nil }
        let parts = header.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
        let token = parts[1].trimmingCharacters(in: .whitespaces)
        return token.isEmpty || token.count > 256 ? nil : token
    }

    // MARK: Devices

    package var devices: [RemoteDevice] { store.devices() }

    /// Issues a separate device token for an Apple Watch on behalf of an already-paired device (such as the user's iPhone).
    /// Only the token's SHA-256 hash is stored in `remote_devices`; the plaintext token is returned once and never logged.
    package func issueWatchDevice(deviceName: String, requestedBy caller: RemoteDevice) -> RemoteWatchIssueResult {
        guard caller.kind != .watch else {
            return .forbidden("a watch cannot issue a token for another watch")
        }
        let name = Self.cleanName(deviceName)
        guard !name.isEmpty else { return .invalid("device_name is required") }
        let at = now()
        let token = "ipt_" + RemoteHash.random(32)
        let device = RemoteDevice(id: UUID().uuidString.lowercased(), name: name, created: at, kind: .watch)
        do {
            try store.add(device, tokenHash: RemoteHash.hex(token))
        } catch {
            NSLog("ironpet: watch device could not be saved: \(error.localizedDescription)")
            return .failed("the watch device could not be saved")
        }
        activity?(ActivityEvent(at: at, kind: ActivityEvent.Kind("remote.paired"), ref: device.id, title: "Paired \(name)"))
        onDevicesChanged?()
        return .issued(RemoteWatchDeviceIssued(deviceID: device.id, token: token, name: device.name))
    }

    /// Called with the device id when a device is removed, one call for each device Revoke all removes, so what it started here can stop.
    package var onDeviceRemoved: (@Sendable (String) -> Void)?

    @discardableResult
    package func revoke(_ id: String) -> Bool {
        let device = store.devices().first { $0.id == id }
        let name = device?.name
        guard store.remove(id) else { return false }
        onDeviceRemoved?(id)
        store.peers.remove(deviceID: id)
        if let device { dropPeerToken(of: device) }
        closeSockets(device: id)
        lock.lock()
        buckets[id] = nil
        touched[id] = nil
        screenWindows[id] = nil
        screenIngestWindows[id] = nil
        lock.unlock()
        activity?(ActivityEvent(at: now(), kind: ActivityEvent.Kind("remote.revoked"), ref: id, title: "Revoked \(name ?? "a device")"))
        onDevicesChanged?()
        return true
    }

    /// Removes every device and makes a new certificate, so tokens and fingerprints handed out so far stop working.
    /// `keeping` names a device that stays paired, which the desktop app asks for so it does not cut off its own token.
    package func revokeAllAndRotate(keeping: String? = nil) {
        let devices = store.devices().filter { $0.id != keeping }
        let count = devices.count
        if keeping == nil { store.removeAll() } else { for device in devices { store.remove(device.id) } }
        for device in devices {
            store.peers.remove(deviceID: device.id)
            dropPeerToken(of: device)
            onDeviceRemoved?(device.id)
        }
        store.closeCodes()
        identity.rotate()
        onIdentityRotated?()
        closeAllSockets()
        lock.lock()
        pending = [:]
        buckets = [:]
        touched = [:]
        screenWindows = [:]
        screenIngestWindows = [:]
        lock.unlock()
        activity?(ActivityEvent(at: now(), kind: ActivityEvent.Kind("remote.revoked_all"), ref: "all", title: "Revoked \(count) device\(count == 1 ? "" : "s") and made a new certificate"))
        onDevicesChanged?()
    }

    // MARK: Tokens between Macs (sync step 4)

    /// A Mac that paired to this one was revoked: the token it gave this Mac goes from the Keychain, and that Mac is asked to revoke it
    /// too, once, in the background. A Mac that cannot be reached keeps a token nobody holds any more.
    private func dropPeerToken(of device: RemoteDevice) {
        guard device.kind == .mac, let node = device.nodeID, let tokens = peerTokens else { return }
        // A leftover row of a Mac that paired here again: the token belongs to the newer pairing, which stays.
        guard !store.devices().contains(where: { $0.kind == .mac && $0.nodeID == node }) else { return }
        // Deleted even when it cannot be read without the Keychain dialog, so no token of a revoked Mac stays behind.
        let offer = tokens.token(nodeID: node)
        tokens.delete(nodeID: node)
        guard let offer else { return }
        let forget = forgetPeer
        Task.detached { try? await forget(offer.serverEndpoint, offer.token) }
    }

    /// Whether this Mac should tell `device`, a Mac that syncs to it, that it holds no token for it that it can read now: none was
    /// given, it was lost, or the Keychain needs the user (sync step 4, decision 4). `device` then gives a new one. False for a phone,
    /// for the token this Mac gave a Mac it paired to, and while this Mac keeps no tokens of other Macs. A Keychain that needs the user
    /// also calls `onPeerTokenLocked`, so the Devices page offers Allow Keychain access.
    package func peerTokenMissing(for device: RemoteDevice) -> Bool {
        guard device.kind == .mac, let node = device.nodeID, !isPeerDevice(device), let tokens = peerTokens else { return false }
        do {
            return try tokens.read(nodeID: node) == nil
        } catch SecretStoreError.interactionNeeded {
            onPeerTokenLocked?()
            return true
        } catch {
            return true
        }
    }

    /// `PUT /v1/sync/peer-token`: the Mac `device` paired to this one before sync step 4, or its token changed, and it gives this Mac a
    /// token for itself. Throws `RemoteFailure` for a phone, a device whose node is unknown, or a malformed offer.
    package func acceptPeerToken(_ offer: PeerTokenOffer, from device: RemoteDevice) throws {
        // The token this Mac gave a Mac it paired to is not one of a Mac that syncs to this one, so it cannot give a token back.
        guard device.kind == .mac, let node = device.nodeID, !isPeerDevice(device) else {
            throw RemoteFailure(status: 403, code: "forbidden", message: "only a Mac that syncs with this one can give it a token")
        }
        guard offer.isValid else { throw RemoteFailure.invalid("the token, its id or its endpoint is not valid") }
        guard let tokens = peerTokens else { throw RemoteFailure(status: 503, code: "unavailable", message: "this Mac keeps no tokens of other Macs") }
        do { try tokens.save(offer, nodeID: node) } catch {
            throw RemoteFailure(status: 503, code: "unavailable", message: "the token could not be kept: \(error.localizedDescription)")
        }
    }

    /// Adds the token this Mac gives the Mac `nodeID` for itself, as a device of kind `mac`. It is no inbound peer: this Mac paired to
    /// that one, and the sync runs from here.
    package func addPeerDevice(id: String, token: String, nodeID: String, name: String) throws {
        let device = RemoteDevice(id: id, name: Self.cleanName(name), created: now(), nodeID: nodeID, kind: .mac)
        try store.add(device, tokenHash: RemoteHash.hex(token))
        onDevicesChanged?()
    }

    /// The token this Mac gave the Mac `nodeID`, a Mac it paired to.
    package func peerDevice(nodeID: String) -> RemoteDevice? {
        guard store.peers.peer(nodeID: nodeID)?.direction == .outbound else { return nil }
        return store.devices().first { $0.kind == .mac && $0.nodeID == nodeID }
    }

    /// True for the token this Mac gave a Mac it paired to. That Mac calls the chat with it, never the sync routes.
    package func isPeerDevice(_ device: RemoteDevice) -> Bool {
        guard device.kind == .mac, let node = device.nodeID else { return false }
        return store.peers.peer(nodeID: node)?.direction == .outbound
    }

    // MARK: Sync peers

    /// A sync route is about to answer `device`. The first time it does, the summary of the pairing starts, so the pushes and pulls of
    /// the first sync join it (#796). The route runs before `syncSucceeded`, which sets the first success.
    package func syncStarting(device: RemoteDevice, reportedNode: String?) {
        guard !isPeerDevice(device), let node = reportedNode ?? device.nodeID, store.peers.peer(nodeID: node)?.lastSuccess == nil else { return }
        store.peers.openSummary(nodeID: node, at: now())
    }

    /// A sync route answered `device`. `reportedNode` is the `X-IronPet-Node` header, already checked with `SyncPeerStore.isValidNodeID`.
    /// A device paired before sync step 3 gets its node id here. The success goes into `sync_peers`; a device whose node id is still
    /// unknown records nothing.
    package func syncSucceeded(device: RemoteDevice, reportedNode: String?) {
        // The sync with a Mac this Mac paired to runs from here; its token for this Mac never makes it an inbound peer.
        guard !isPeerDevice(device) else { return }
        let at = now()
        var device = device
        if let node = reportedNode, node != device.nodeID {
            guard store.setNodeID(node, device: device.id) else { return }
            device.nodeID = node
        }
        guard let record = Self.peerRecord(device) else { return }
        // Checked in the same write, so a sync that finishes after Revoke does not add the device back.
        let id = device.id
        do {
            try store.peers.recordSuccess(record, at: at) { db in !(try db.rows("SELECT 1 FROM remote_devices WHERE id = ?", [id])).isEmpty }
        } catch {
            NSLog("ironpet: the sync with \(device.name) could not be recorded: \(error.localizedDescription)")
        }
    }

    /// A device as an inbound peer, once its node id is known.
    private static func peerRecord(_ device: RemoteDevice) -> SyncPeerRecord? {
        guard let node = device.nodeID else { return nil }
        return SyncPeerRecord(nodeID: node, name: device.name, kind: device.kind, direction: .inbound, deviceID: device.id)
    }

    // MARK: Screen scope

    /// Checks the scope first, then counts the request against the hourly limit. A refused request does not count.
    /// `implicit` is true for the desktop app on the server's own computer and for one that holds Full control (`RemoteDesktopHost.isLocalDesktop`),
    /// which need no grant. A phone needs the Screen text scope. The hourly limit applies to all of them.
    package func authorizeScreen(_ device: RemoteDevice, implicit: Bool = false) -> RemoteScreenGate {
        guard implicit || device.has(RemoteScope.screen) else { return .forbidden }
        let at = now()
        lock.lock()
        defer { lock.unlock() }
        var window = screenWindows[device.id] ?? Window()
        let allowed = window.hit(at: at, limit: Self.screenPerHour, span: 3600)
        let wait = window.hits.first.map { max(1, Int((3600 - at.timeIntervalSince($0)).rounded(.up))) } ?? 1
        screenWindows[device.id] = window
        return allowed ? .allowed : .limited(retryAfter: wait)
    }

    /// Counts a batch of captures a desktop app posts against its hourly limit. The caller has already checked Full control.
    package func authorizeScreenIngest(_ device: RemoteDevice) -> RemoteScreenGate {
        let at = now()
        lock.lock()
        defer { lock.unlock() }
        var window = screenIngestWindows[device.id] ?? Window()
        let allowed = window.hit(at: at, limit: Self.screenIngestPerHour, span: 3600)
        let wait = window.hits.first.map { max(1, Int((3600 - at.timeIntervalSince($0)).rounded(.up))) } ?? 1
        screenIngestWindows[device.id] = window
        return allowed ? .allowed : .limited(retryAfter: wait)
    }

    /// Grants or takes back the screen scope of a device on the Mac.
    @discardableResult
    package func setScreenAccess(_ id: String, granted: Bool) -> Bool {
        let name = store.devices().first { $0.id == id }?.name
        guard store.setScope(RemoteScope.screen, granted: granted, device: id) else { return false }
        lock.lock()
        screenWindows[id] = nil
        lock.unlock()
        activity?(ActivityEvent(at: now(), kind: ActivityEvent.Kind(granted ? "remote.screen_granted" : "remote.screen_revoked"), ref: id,
                                title: "\(granted ? "Allowed" : "Stopped") screen text for \(name ?? "a device")"))
        onDevicesChanged?()
        return true
    }

    /// Called with the device id when the control scope is taken back, so a long call that device started can stop.
    package var onControlRevoked: (@Sendable (String) -> Void)?

    /// Grants or takes back "Run commands and change files on this Mac" for a device. Only a Mac or a phone can hold it: this returns
    /// false for a watch, and for a device that is gone.
    @discardableResult
    package func setControlAccess(_ id: String, granted: Bool) -> Bool {
        guard let device = store.devices().first(where: { $0.id == id }), device.kind == .mac || device.kind == .phone else { return false }
        guard store.setScope(RemoteScope.control, granted: granted, device: id) else { return false }
        activity?(ActivityEvent(at: now(), kind: ActivityEvent.Kind(granted ? "remote.control_granted" : "remote.control_revoked"), ref: id,
                                title: "\(granted ? "Allowed" : "Stopped") commands and files for \(device.name)"))
        if !granted { onControlRevoked?(id) }
        onDevicesChanged?()
        return true
    }

    /// Grants or takes back Full control for a device: the desktop-only routes, for a desktop app on another computer. Only a device of kind
    /// `.windows` can hold it. This returns false for a phone, a watch or a Mac, and for a device that is gone. The caller is the Mac's
    /// Settings → Devices, or `PUT /v1/devices/:id/full-control` from a desktop app that has Full control. Taking it back also clears the
    /// screen and control scopes and stops what the device started, since Full control included both.
    @discardableResult
    package func setFullControlAccess(_ id: String, granted: Bool) -> Bool {
        guard let device = store.devices().first(where: { $0.id == id }), device.kind == .windows else { return false }
        guard store.setScope(RemoteScope.desktop, granted: granted, device: id) else { return false }
        if !granted {
            _ = store.setScope(RemoteScope.screen, granted: false, device: id)
            _ = store.setScope(RemoteScope.control, granted: false, device: id)
            lock.lock()
            screenWindows[id] = nil
            lock.unlock()
            onControlRevoked?(id)
        }
        activity?(ActivityEvent(at: now(), kind: ActivityEvent.Kind(granted ? "remote.full_control_granted" : "remote.full_control_revoked"), ref: id,
                                title: "\(granted ? "Allowed" : "Stopped") full control for \(device.name)"))
        onDevicesChanged?()
        return true
    }

    /// Successful screen reads by the device since the start of the local day.
    package func screenReadsToday(_ id: String) -> Int {
        store.reads(device: id, routePrefix: "/v1/screen/", since: Calendar.current.startOfDay(for: now()))
    }

    // MARK: Sockets

    /// The kind of the event socket, `/v1/events`. The voice socket has its own kind, so it does not use up a device's event sockets.
    package static let eventsSocket = "events"
    package static let voiceSocket = "voice"
    /// The phone's tool channel, `/v1/phone-tools`, has its own kind too.
    package static let toolSocket = "tools"
    /// The terminal socket, `/v1/terminal`, has its own kind too.
    package static let terminalSocket = "terminal"

    /// Registers an open socket, or returns nil when the device already has three of this `kind`. `close` ends the socket.
    package func openSocket(device: String, kind: String = RemoteService.eventsSocket, close: @escaping @Sendable () -> Void) -> UUID? {
        lock.lock()
        defer { lock.unlock() }
        guard sockets.values.filter({ $0.device == device && $0.kind == kind }).count < Self.socketsPerDevice else { return nil }
        let id = UUID()
        sockets[id] = (device, kind, close)
        return id
    }

    package func socketClosed(_ id: UUID) {
        lock.lock()
        sockets[id] = nil
        lock.unlock()
    }

    package func socketCount(device: String, kind: String = RemoteService.eventsSocket) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return sockets.values.filter { $0.device == device && $0.kind == kind }.count
    }

    package func closeSockets(device: String) {
        lock.lock()
        let victims = sockets.filter { $0.value.device == device }.map(\.value.close)
        lock.unlock()
        victims.forEach { $0() }
    }

    package func closeAllSockets() {
        lock.lock()
        let victims = sockets.map(\.value.close)
        lock.unlock()
        victims.forEach { $0() }
    }

    // MARK: Log

    package func log(_ row: RemoteAccessRow) {
        store.log(row)
        prune(row.at)
    }

    private func prune(_ at: Date) {
        lock.lock()
        let due = at.timeIntervalSince(lastPrune) > 86_400
        if due { lastPrune = at }
        lock.unlock()
        if due {
            store.pruneLog(now: at)
            store.pruneToolLog(now: at)
            store.pruneCodes(now: at)
        }
    }
}
