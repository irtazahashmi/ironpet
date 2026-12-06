import Foundation
import IronPetKit

/// The tokens other Macs gave this Mac for themselves (sync step 4, decision 4). In a pair, the Mac that pasted the link holds a token
/// for the Mac that served it since step 3. With these, the Mac that served the link holds one for the other Mac too, so each can send
/// into the other's chat sessions. The sync loop still runs one way.
///
/// Each token is in the Keychain under `SyncClients.tokenService`, account `peer.<node id>`, as JSON with the other Mac's endpoint and
/// certificate pin. The accounts of the tokens this Mac got by pairing out are device ids, so the two never meet.
package struct PeerTokens: Sendable {
    package static let accountPrefix = "peer."

    private let secrets: any SecretStore

    package init(secrets: any SecretStore) { self.secrets = secrets }

    package static func account(_ nodeID: String) -> String { accountPrefix + nodeID }

    /// Keeps the token `nodeID` gave this Mac, replacing an earlier one.
    package func save(_ offer: PeerTokenOffer, nodeID: String) throws {
        try secrets.set(try JSONEncoder().encode(offer), service: SyncClients.tokenService, account: Self.account(nodeID))
    }

    /// The token `nodeID` gave this Mac, or nil when it gave none or the Keychain needs the user.
    package func token(nodeID: String, allowingPrompt: Bool = false) -> PeerTokenOffer? {
        try? read(nodeID: nodeID, allowingPrompt: allowingPrompt)
    }

    /// As `token`, but a Keychain that needs the user throws `SecretStoreError.interactionNeeded` (with `allowingPrompt` false), so
    /// the caller can show Allow Keychain access. A stored value that is not a token reads as none.
    package func read(nodeID: String, allowingPrompt: Bool = false) throws -> PeerTokenOffer? {
        guard let data = try secrets.get(service: SyncClients.tokenService, account: Self.account(nodeID), allowingPrompt: allowingPrompt) else { return nil }
        return try? JSONDecoder().decode(PeerTokenOffer.self, from: data)
    }

    package func delete(nodeID: String) {
        try? secrets.delete(service: SyncClients.tokenService, account: Self.account(nodeID))
    }
}

/// What this Mac needs to give a Mac it pairs to a token for itself: its own server's rules (`RemoteService`) and where it listens.
/// The app passes the address the Devices page shows; without one this Mac gives no token, and the other Mac can only read its sessions.
package struct PeerTokenIssuer: Sendable {
    package let service: RemoteService
    /// Where this Mac listens for other Macs, nil while the remote server is off or has no address.
    package let endpoint: @Sendable () -> ServerEndpoint?

    package init(service: RemoteService, endpoint: @escaping @Sendable () -> ServerEndpoint?) {
        self.service = service
        self.endpoint = endpoint
    }

    /// A new token for the other Mac. Nothing is stored: `register` stores it once the pairing went through. Nil when this Mac's address
    /// is one the other Mac refuses (`PeerTokenOffer.isValid`), such as a plain `http` front, so the pairing itself still goes through.
    package func offer() -> PeerTokenOffer? {
        guard let endpoint = endpoint() else { return nil }
        let offer = PeerTokenOffer(token: "ipt_" + RemoteHash.random(32), deviceID: UUID().uuidString.lowercased(), endpoint: endpoint.baseURL, pin: endpoint.pin)
        return offer.isValid ? offer : nil
    }

    /// Makes the token work on this Mac, for the Mac `nodeID` named `name`.
    package func register(_ offer: PeerTokenOffer, nodeID: String, name: String) throws {
        try service.addPeerDevice(id: offer.deviceID, token: offer.token, nodeID: nodeID, name: name)
    }

    /// Whether this Mac gave `nodeID` a token that still works.
    package func hasToken(for nodeID: String) -> Bool { service.peerDevice(nodeID: nodeID) != nil }

    /// Where a token's Mac reaches this one, as stored for a confirmed token.
    package static func key(endpoint: URL, pin: String?) -> String { "\(endpoint.absoluteString) \(pin ?? "")" }

    /// Whether `nodeID` confirmed it holds a token of this Mac that still works and names where this Mac listens now. A token given
    /// with the pairing request is not confirmed: the other Mac may be older than step 4, or may have failed to keep it. While this
    /// Mac listens nowhere it has nothing better to give, so the token counts as current.
    package func isCurrent(for nodeID: String) -> Bool {
        guard let device = service.peerDevice(nodeID: nodeID) else { return false }
        guard let endpoint = endpoint() else { return true }
        return service.store.confirmedEndpoint(device: device.id) == Self.key(endpoint: endpoint.baseURL, pin: endpoint.pin)
    }

    /// The Mac `nodeID` took `offer` (`PUT /v1/sync/peer-token` answered): the token works from now on and is confirmed with its
    /// endpoint, and the tokens this Mac gave that Mac before are revoked, since the other Mac keeps only the newest.
    package func confirm(_ offer: PeerTokenOffer, nodeID: String, name: String) throws {
        let older = service.store.devices().filter { $0.kind == .mac && $0.nodeID == nodeID }.map(\.id)
        try register(offer, nodeID: nodeID, name: name)
        try service.store.setConfirmedEndpoint(Self.key(endpoint: offer.endpoint, pin: offer.pin), device: offer.deviceID)
        for id in older where id != offer.deviceID { _ = service.revoke(id) }
    }

    /// The Mac `nodeID` said it cannot read the token this Mac gave it (`SyncPage.peerTokenMissing`): the token no longer counts as
    /// confirmed, so the next offer gives a new one. The token itself still works until the new one replaces it.
    package func unconfirm(nodeID: String) {
        for device in service.store.devices() where device.kind == .mac && device.nodeID == nodeID {
            try? service.store.setConfirmedEndpoint(nil, device: device.id)
        }
    }

    /// Revokes the token this Mac gave `nodeID`, as when the pair is removed.
    package func revoke(nodeID: String) {
        while let device = service.peerDevice(nodeID: nodeID) {
            guard service.revoke(device.id) else { return }
        }
    }
}

/// The peer that takes this Mac's token for itself after a sync. `IronPetClient` sends it with `PUT /v1/sync/peer-token`.
package protocol PeerTokenReceiver: Sendable {
    func offerPeerToken(_ offer: PeerTokenOffer) async throws
}

extension IronPetClient: PeerTokenReceiver {}
