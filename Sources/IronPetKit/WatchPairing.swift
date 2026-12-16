import Foundation
#if canImport(Darwin)
import Observation
#endif

/// `POST /v1/devices/watch` request body sent by a paired iPhone to mint a separate device token for an Apple Watch.
public struct WatchDeviceRequest: Codable, Equatable, Sendable {
    public var deviceName: String

    enum CodingKeys: String, CodingKey {
        case deviceName = "device_name"
    }

    public init(deviceName: String = "Apple Watch") {
        self.deviceName = deviceName
    }
}

/// `POST /v1/devices/watch` response body: the watch's own device id, bearer token, and stored name.
public struct WatchDeviceIssued: Codable, Equatable, Sendable {
    public var deviceID: String
    public var token: String
    public var name: String

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case token
        case name
    }

    public init(deviceID: String, token: String, name: String) {
        self.deviceID = deviceID
        self.token = token
        self.name = name
    }
}

/// Credentials handed off from the companion iPhone to the Apple Watch over WatchConnectivity.
/// `description` and `debugDescription` redact the bearer token so it is never accidentally logged.
public struct WatchPairingPayload: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let messageKind = "watch_pairing"
    public static let messageVersion = 1

    public var endpoint: ServerEndpoint
    public var token: String
    public var deviceID: String
    public var macName: String?
    public var nodeID: String?

    public init(
        endpoint: ServerEndpoint,
        token: String,
        deviceID: String,
        macName: String? = nil,
        nodeID: String? = nil
    ) {
        self.endpoint = endpoint
        self.token = token
        self.deviceID = deviceID
        self.macName = macName
        self.nodeID = nodeID
    }

    public var description: String {
        "WatchPairingPayload(deviceID: \(deviceID), baseURL: \(endpoint.baseURL.absoluteString), macName: \(macName ?? "nil"), token: <redacted>)"
    }

    public var debugDescription: String { description }

    /// Encodes this payload into a property-list-safe `[String: Any]` dictionary for `WCSession.sendMessage`.
    public func encodeMessage() -> [String: Any] {
        var message: [String: Any] = [
            "kind": Self.messageKind,
            "version": Self.messageVersion,
            "base_url": endpoint.baseURL.absoluteString,
            "token": token,
            "device_id": deviceID,
        ]
        if let pin = endpoint.pin, !pin.isEmpty {
            message["pin"] = pin
        }
        if let macName, !macName.isEmpty {
            message["mac_name"] = macName
        }
        if let nodeID, !nodeID.isEmpty {
            message["node_id"] = nodeID
        }
        return message
    }

    /// Decodes a WatchConnectivity message dictionary into a `WatchPairingPayload`, returning `nil` if any required field is missing or invalid.
    public static func decodeMessage(_ message: [String: Any]) -> WatchPairingPayload? {
        guard message["kind"] as? String == Self.messageKind else { return nil }
        if let version = message["version"] as? Int, version != Self.messageVersion { return nil }
        guard let urlString = message["base_url"] as? String,
              let baseURL = URL(string: urlString),
              let scheme = baseURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = baseURL.host, !host.isEmpty else {
            return nil
        }
        guard let token = (message["token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            return nil
        }
        guard let deviceID = (message["device_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !deviceID.isEmpty else {
            return nil
        }
        let pin = (message["pin"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let macName = (message["mac_name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let nodeID = (message["node_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return WatchPairingPayload(
            endpoint: ServerEndpoint(baseURL: baseURL, pin: pin),
            token: token,
            deviceID: deviceID,
            macName: macName,
            nodeID: nodeID
        )
    }
}

public enum WatchPairingError: Error, Equatable, LocalizedError {
    case watchNotReachable
    case handoffFailed(String)

    public var errorDescription: String? {
        switch self {
        case .watchNotReachable:
            return "Apple Watch is not reachable. Wake your watch and open IronPet on it, then try again."
        case .handoffFailed(let reason):
            return reason
        }
    }
}

public enum WatchPairingStatus: Equatable, Sendable {
    case idle
    case pairing
    case paired(deviceName: String)
    case failed(String)
}

/// Issues a separate watch device token from the paired Mac.
public protocol WatchTokenIssuer: Sendable {
    func issueWatchDevice(deviceName: String) async throws -> WatchDeviceIssued
}

extension IronPetClient: WatchTokenIssuer {}

/// Sends the watch pairing handoff message over WatchConnectivity.
public protocol WatchHandoffSession: AnyObject {
    var isReachable: Bool { get }
    func sendPairingMessage(_ message: [String: Any]) async throws
}

#if canImport(Darwin)
/// Coordinates iPhone-side Apple Watch setup: requests a watch token from the Mac and hands it off to the watch.
@MainActor
@Observable
public final class WatchPairingModel {
    public private(set) var status: WatchPairingStatus = .idle

    private let issuer: any WatchTokenIssuer
    private let session: any WatchHandoffSession
    private let endpoint: ServerEndpoint
    private let macName: String?
    private let nodeID: String?

    public init(
        endpoint: ServerEndpoint,
        macName: String? = nil,
        nodeID: String? = nil,
        issuer: any WatchTokenIssuer,
        session: any WatchHandoffSession
    ) {
        self.endpoint = endpoint
        self.macName = macName
        self.nodeID = nodeID
        self.issuer = issuer
        self.session = session
    }

    public convenience init(pairedDevice: PairedDevice, session: any WatchHandoffSession) {
        self.init(
            endpoint: pairedDevice.endpoint,
            macName: pairedDevice.name,
            nodeID: pairedDevice.nodeID,
            issuer: IronPetClient(endpoint: pairedDevice.endpoint, token: pairedDevice.token),
            session: session
        )
    }

    @discardableResult
    public func pairWatch(deviceName: String = "Apple Watch") async -> Bool {
        guard session.isReachable else {
            status = .failed(WatchPairingError.watchNotReachable.localizedDescription)
            return false
        }
        status = .pairing
        do {
            let issued = try await issuer.issueWatchDevice(deviceName: deviceName)
            let payload = WatchPairingPayload(
                endpoint: endpoint,
                token: issued.token,
                deviceID: issued.deviceID,
                macName: macName,
                nodeID: nodeID
            )
            try await session.sendPairingMessage(payload.encodeMessage())
            status = .paired(deviceName: issued.name)
            return true
        } catch {
            status = .failed(error.localizedDescription)
            return false
        }
    }
}

/// Stores the watch's pairing credentials (Keychain in production, in-memory in tests).
public protocol WatchCredentialStore: AnyObject {
    func load() -> WatchPairingPayload?
    func save(_ payload: WatchPairingPayload) throws
    func delete()
}

/// Verifies that the watch's stored device token is still accepted by the Mac.
public protocol WatchConnectionVerifier: Sendable {
    func verify(payload: WatchPairingPayload) async throws -> RemoteDevice
}

public struct ClientWatchConnectionVerifier: WatchConnectionVerifier {
    public init() {}

    public func verify(payload: WatchPairingPayload) async throws -> RemoteDevice {
        try await IronPetClient(endpoint: payload.endpoint, token: payload.token).device()
    }
}

/// Watch-side connection and authentication state.
@MainActor
@Observable
public final class WatchConnectionModel {
    public private(set) var launchState: WatchLaunchState
    public private(set) var payload: WatchPairingPayload?
    public private(set) var isConnecting = false
    public private(set) var lastError: String?

    private let store: any WatchCredentialStore
    private let verifier: any WatchConnectionVerifier

    public init(
        store: any WatchCredentialStore,
        verifier: any WatchConnectionVerifier = ClientWatchConnectionVerifier()
    ) {
        self.store = store
        self.verifier = verifier
        let existing = store.load()
        self.payload = existing
        self.launchState = WatchLaunchState.resolve(token: existing?.token)
    }

    /// Decodes and stores a handoff message received from the companion iPhone.
    @discardableResult
    public func receiveHandoff(_ message: [String: Any]) -> Bool {
        guard let decoded = WatchPairingPayload.decodeMessage(message) else {
            lastError = "Invalid pairing payload from iPhone."
            return false
        }
        return receivePayload(decoded)
    }

    /// Stores a decoded `WatchPairingPayload` and updates `launchState`.
    @discardableResult
    public func receivePayload(_ newPayload: WatchPairingPayload) -> Bool {
        do {
            try store.save(newPayload)
            payload = newPayload
            launchState = WatchLaunchState.resolve(token: newPayload.token)
            lastError = nil
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    /// Connects to the Mac using the stored device token.
    /// If the Mac returns 401 (`ClientError.unauthorized`), clears stored credentials and transitions to `.notPaired`.
    public func connect() async {
        guard let current = payload ?? store.load() else {
            launchState = .notPaired
            return
        }
        payload = current
        isConnecting = true
        defer { isConnecting = false }
        do {
            _ = try await verifier.verify(payload: current)
            launchState = .paired
            lastError = nil
        } catch ClientError.unauthorized {
            store.delete()
            payload = nil
            launchState = .notPaired
            lastError = ClientError.unauthorized.localizedDescription
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Clears stored credentials locally without contacting the Mac.
    public func unpairLocally() {
        store.delete()
        payload = nil
        launchState = .notPaired
        lastError = nil
    }
}
#endif
