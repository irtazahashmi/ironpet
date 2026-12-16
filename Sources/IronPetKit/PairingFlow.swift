import Foundation

/// What a finished pairing leaves on the phone: one Mac it is paired with.
public struct PairedDevice: Codable, Equatable, Sendable {
    public var endpoint: ServerEndpoint
    public var token: String
    /// The id the Mac gave this phone's token.
    public var deviceID: String
    /// The Mac's node id and name. Nil for a pairing made before sync step 3, until the Mac's first sync page names its node.
    public var nodeID: String?
    public var name: String?

    public init(endpoint: ServerEndpoint, token: String, deviceID: String, nodeID: String? = nil, name: String? = nil) {
        self.endpoint = endpoint; self.token = token; self.deviceID = deviceID; self.nodeID = nodeID; self.name = name
    }

    /// The Mac as an outbound peer in `sync_peers`, once its node id is known.
    public var peerRecord: SyncPeerRecord? {
        guard let nodeID else { return nil }
        return SyncPeerRecord(nodeID: nodeID, name: name ?? endpoint.baseURL.host ?? "Mac", kind: .mac, direction: .outbound, deviceID: deviceID,
                              endpoint: endpoint.baseURL, pin: endpoint.pin)
    }
}

/// The Macs the phone is paired with, as the Keychain keeps them. The phone talks to one of them, `current`, for the Mac's open chat and syncs
/// with each. A phone paired before this list existed had one `PairedDevice`, which becomes the only entry.
public struct PairedDevices: Codable, Equatable, Sendable {
    public var devices: [PairedDevice]
    /// The `deviceID` of the Mac the phone talks to. Nil or unknown means the first.
    public var currentID: String?

    public init(_ devices: [PairedDevice] = [], currentID: String? = nil) {
        self.devices = devices
        self.currentID = currentID
    }

    public var isEmpty: Bool { devices.isEmpty }

    /// The Mac the phone talks to: the one marked current, or the first.
    public var current: PairedDevice? { devices.first { $0.deviceID == currentID } ?? devices.first }

    /// Adds a new pairing. A pairing with the same Mac (the same node id, or the same address when either has no node id) replaces the
    /// old one in its place, since the Mac handed out a new token. `makeCurrent` marks it the Mac the phone talks to.
    public mutating func add(_ device: PairedDevice, makeCurrent: Bool = true) {
        if let index = devices.firstIndex(where: { Self.sameMac($0, device) }) {
            if currentID == devices[index].deviceID { currentID = device.deviceID }
            devices[index] = device
        } else {
            devices.append(device)
        }
        if makeCurrent { currentID = device.deviceID }
    }

    /// Replaces the entry with the same `deviceID`, as when the phone learns a Mac's node id. Returns false when there is none.
    @discardableResult
    public mutating func update(_ device: PairedDevice) -> Bool {
        guard let index = devices.firstIndex(where: { $0.deviceID == device.deviceID }) else { return false }
        devices[index] = device
        return true
    }

    public mutating func remove(deviceID: String) {
        devices.removeAll { $0.deviceID == deviceID }
        if currentID == deviceID { currentID = nil }
    }

    private static func sameMac(_ a: PairedDevice, _ b: PairedDevice) -> Bool {
        if let x = a.nodeID, let y = b.nodeID { return x == y }
        return a.endpoint.baseURL == b.endpoint.baseURL
    }
}

/// Pairs with a Mac from a link: asks with the code, checks who answered, then polls until the user presses Allow or Deny on the Mac.
public struct PairingFlow: Sendable {
    public var link: PairingLink
    public var deviceName: String
    /// This device's node id and kind, sent so the Mac can list it as a sync peer.
    public var nodeID: String?
    public var kind: SyncPeerKind
    /// A Mac's token for itself, given to the other Mac with the request (sync step 4).
    public var peer: PeerTokenOffer?
    public var pollInterval: Duration

    public init(link: PairingLink, deviceName: String, nodeID: String? = nil, kind: SyncPeerKind = .phone, peer: PeerTokenOffer? = nil,
                pollInterval: Duration = .seconds(1)) {
        self.link = link; self.deviceName = deviceName; self.nodeID = nodeID; self.kind = kind; self.peer = peer; self.pollInterval = pollInterval
    }

    /// The certificate pin applies to `https` links. An `http` link is the Mac's loopback listener, which carries no `f`.
    public var endpoint: ServerEndpoint {
        ServerEndpoint(baseURL: link.baseURL, pin: link.baseURL.scheme?.lowercased() == "https" ? link.fingerprint : nil)
    }

    /// `onWaiting` runs once the Mac has the request and shows its Allow bubble.
    public func run(onWaiting: @Sendable () -> Void = {}) async throws -> PairedDevice {
        let client = IronPetClient(endpoint: endpoint)
        let accepted = try await client.pair(PairRequest(code: link.code, deviceName: deviceName, nodeID: nodeID, deviceKind: kind.rawValue, peer: peer))
        onWaiting()
        let deadline = ContinuousClock.now + .seconds(max(accepted.expiresIn, 1))
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let poll = try await client.pollPairing(id: accepted.pairingID, secret: accepted.secret)
            switch poll.status {
            case .pending: try await Task.sleep(for: pollInterval)
            case .denied: throw ClientError.pairingDenied
            case .expired: throw ClientError.pairingExpired
            case .allowed:
                guard let token = poll.token, let id = poll.deviceID else { throw ClientError.invalidResponse }
                // A node id that is not one is dropped: the phone learns the Mac's at the first sync instead.
                let node = poll.nodeID.flatMap { SyncPeerStore.isValidNodeID($0) ? $0 : nil }
                let name = poll.name.map { String($0.prefix(60)) }.flatMap { $0.isEmpty ? nil : $0 }
                return PairedDevice(endpoint: endpoint, token: token, deviceID: id, nodeID: node, name: name)
            }
        }
        throw ClientError.pairingExpired
    }
}
