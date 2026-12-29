import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Pairing that starts on the phone (issue 704). The phone asks a Mac to pair, the Mac shows Allow, and the user checks that both screens
/// show the same six digits first. The digits come from the certificate the phone actually saw and two random values, so a device that
/// sits between them, with a certificate of its own, makes the phone show other digits than the Mac.
public enum PairingComparison {
    /// Six digits from `SHA-256("ironpet-pair|" + fingerprint + "|" + phoneNonce + "|" + macNonce)`.
    public static func code(fingerprint: String, phoneNonce: String, macNonce: String) -> String {
        let text = "ironpet-pair|\(fingerprint.lowercased())|\(phoneNonce)|\(macNonce)"
        let digest = SHA256.hash(data: Data(text.utf8))
        let value = digest.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return String(format: "%06d", value % 1_000_000)
    }

    /// The commitment the phone sends before it sees the Mac's nonce: `SHA-256` of the nonce text, in lowercase hex.
    public static func commit(_ nonce: String) -> String {
        SHA256.hash(data: Data(nonce.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// A random value of `bytes` bytes as lowercase hex.
    public static func nonce(bytes: Int = 16) -> String {
        (0..<bytes).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
    }

    /// The most the phone sends and the Mac accepts for a nonce, so a request cannot carry a large body.
    public static let nonceRange = 16...64
}

/// The short code of the fallback, for a Mac the phone cannot find on the network. The phone shows it, and the user types it (or pastes
/// the link that holds it) on the Mac before the Mac shows Allow. Eight characters from an alphabet without look-alikes.
public enum ShortPairingCode {
    static let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
    public static let length = 8

    public static func generate() -> String { String((0..<length).map { _ in alphabet.randomElement()! }) }

    /// "ABCD-EFGH", for reading aloud and typing.
    public static func display(_ code: String) -> String {
        guard code.count == length else { return code }
        return "\(code.prefix(4))-\(code.suffix(4))"
    }

    /// The link a phone shows with its code: `ironpet://pair-request?h=<host:port>&n=<code>`. Pasting it on the Mac enters the code.
    public static func link(address: String, code: String) -> String {
        var parts = URLComponents()
        parts.scheme = "ironpet"
        parts.host = "pair-request"
        parts.queryItems = [URLQueryItem(name: "h", value: address), URLQueryItem(name: "n", value: code)]
        return parts.string ?? ""
    }

    /// A typed code or a pasted link, as the code in capitals. Nil unless it is `length` characters of the alphabet.
    public static func normalize(_ input: String) -> String? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("ironpet://"), let parts = URLComponents(string: text), let value = parts.queryItems?.first(where: { $0.name == "n" })?.value {
            text = value
        }
        let clean = String(text.uppercased().filter { $0 != "-" && $0 != " " })
        guard clean.count == length, clean.allSatisfy({ alphabet.contains($0) }) else { return nil }
        return clean
    }
}

/// What the phone sends to ask a Mac to pair, `POST /v1/pair/ask`. No code from the Mac is needed, so nothing here is secret. A Mac
/// holds the request until the user allows it, and hands out no token before.
public struct PairAskRequest: Codable, Equatable, Sendable {
    public var deviceName: String
    public var nodeID: String?
    /// SHA-256 of the phone's random value for the comparison digits. The phone reveals the value after the Mac answered, so a device in
    /// between cannot choose its own value after it has seen the Mac's.
    public var nonceCommit: String
    /// Set by the fallback. The Mac shows Allow only once the user typed the same code on the Mac.
    public var shortCode: String?
    /// `windows` for a desktop app. Left out for a phone, so an older phone encodes the same JSON.
    public var deviceKind: String?

    enum CodingKeys: String, CodingKey {
        case deviceName = "device_name"
        case nodeID = "node_id"
        case nonceCommit = "nonce_commit"
        case shortCode = "short_code"
        case deviceKind = "device_kind"
    }

    public init(deviceName: String, nodeID: String? = nil, nonceCommit: String, shortCode: String? = nil, deviceKind: String? = nil) {
        self.deviceName = deviceName; self.nodeID = nodeID; self.nonceCommit = nonceCommit; self.shortCode = shortCode; self.deviceKind = deviceKind
    }
}

/// `POST /v1/pair/:id/reveal`: the value the ask committed to.
public struct PairRevealRequest: Codable, Equatable, Sendable {
    public var nonce: String
    public init(nonce: String) { self.nonce = nonce }
}

public struct PairAskAccepted: Codable, Equatable, Sendable {
    public var pairingID: String
    public var secret: String
    public var expiresIn: Int
    /// The Mac's random value for the comparison digits.
    public var macNonce: String

    enum CodingKeys: String, CodingKey {
        case secret
        case pairingID = "pairing_id"
        case expiresIn = "expires_in"
        case macNonce = "mac_nonce"
    }

    public init(pairingID: String, secret: String, expiresIn: Int, macNonce: String) {
        self.pairingID = pairingID; self.secret = secret; self.expiresIn = expiresIn; self.macNonce = macNonce
    }
}

/// Keeps the SHA-256 of the certificate a server presented. The ask request goes over a connection that accepts any certificate, because
/// the Mac's is self-signed and nothing is known about it yet. What protects the user is the comparison digits, which bind the pairing to
/// the certificate seen here, and the pin the token is used with afterwards.
public final class SeenCertificate: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?
    public init() {}
    public var fingerprint: String? { lock.lock(); defer { lock.unlock() }; return stored }
    func record(_ value: String) { lock.lock(); stored = value; lock.unlock() }
}

#if canImport(Security)
final class CapturingSessionDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    let seen: SeenCertificate
    init(seen: SeenCertificate) { self.seen = seen }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = challenge.protectionSpace.serverTrust,
              let leaf = PinnedSessionDelegate.leaf(of: trust) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        seen.record(PinnedSessionDelegate.fingerprint(of: leaf))
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

extension IronPetClient {
    /// A client for the ask request: it accepts any certificate and records the one it saw in `seen`. It sends no token, and the only
    /// route it is for is `POST /v1/pair/ask`.
    public static func asking(baseURL: URL, seen: SeenCertificate) -> IronPetClient {
        IronPetClient(endpoint: ServerEndpoint(baseURL: baseURL), capture: seen)
    }
}
#endif

extension IronPetClient {
    public func askPairing(_ body: PairAskRequest) async throws -> PairAskAccepted {
        let data = try JSONEncoder().encode(body)
        return try decode(PairAskAccepted.self, from: try await perform(request("POST", APIPath.pairAsk, body: data)))
    }

    public func revealPairing(id: String, secret: String, nonce: String) async throws {
        let data = try JSONEncoder().encode(PairRevealRequest(nonce: nonce))
        _ = try await perform(request("POST", APIPath.pairReveal(id), body: data, headers: ["X-Pairing-Secret": secret]))
    }
}

/// Pairs with a Mac the phone asked: it asks, shows the digits for the user to compare, and polls until the user presses Allow or Deny on
/// the Mac. The token is then used with the certificate fingerprint seen when asking, as a pairing from a link uses its pin.
public struct AskPairingFlow: Sendable {
    public var baseURL: URL
    public var deviceName: String
    public var nodeID: String?
    /// Set by the fallback; the Mac waits for the same code to be typed on it.
    public var shortCode: String?
    public var pollInterval: Duration

    public init(baseURL: URL, deviceName: String, nodeID: String? = nil, shortCode: String? = nil, pollInterval: Duration = .seconds(1)) {
        self.baseURL = baseURL; self.deviceName = deviceName; self.nodeID = nodeID; self.shortCode = shortCode; self.pollInterval = pollInterval
    }

    /// `onCode` runs with the six digits once the Mac has the request. They must match the Mac's.
    #if canImport(Security)
    public func run(onCode: @Sendable (String) -> Void) async throws -> PairedDevice {
        guard baseURL.scheme?.lowercased() == "https" else { throw ClientError.invalidResponse }
        let seen = SeenCertificate()
        let asker = IronPetClient.asking(baseURL: baseURL, seen: seen)
        let nonce = PairingComparison.nonce()
        // Commit first, reveal after the Mac's nonce is in: a device in between cannot pick a nonce that makes the digits match.
        let accepted = try await asker.askPairing(PairAskRequest(deviceName: deviceName, nodeID: nodeID, nonceCommit: PairingComparison.commit(nonce), shortCode: shortCode))
        guard let fingerprint = seen.fingerprint, PairingComparison.nonceRange.contains(accepted.macNonce.count) else { throw ClientError.invalidResponse }
        // From here on only the certificate seen when asking is accepted, so a server that is swapped in is refused.
        let endpoint = ServerEndpoint(baseURL: baseURL, pin: fingerprint)
        let client = IronPetClient(endpoint: endpoint)
        try await client.revealPairing(id: accepted.pairingID, secret: accepted.secret, nonce: nonce)
        onCode(PairingComparison.code(fingerprint: fingerprint, phoneNonce: nonce, macNonce: accepted.macNonce))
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
                let node = poll.nodeID.flatMap { SyncPeerStore.isValidNodeID($0) ? $0 : nil }
                let name = poll.name.map { String($0.prefix(60)) }.flatMap { $0.isEmpty ? nil : $0 }
                return PairedDevice(endpoint: endpoint, token: token, deviceID: id, nodeID: node, name: name)
            }
        }
        throw ClientError.pairingExpired
    }
    #endif
}


/// A Mac's address as a person types it in the fallback: `host`, `host:port`, or an `https://` URL. The port defaults to the Mac's own.
public enum MacAddress {
    public static let defaultPort = 47380

    /// The `https` base URL, or nil when the text is not an address. An `http` address is refused, since the pairing would cross the network unencrypted.
    public static func baseURL(_ input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(" ") else { return nil }
        let withScheme = text.contains("://") ? text : "https://\(text)"
        guard var parts = URLComponents(string: withScheme), parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty else { return nil }
        if parts.port == nil { parts.port = defaultPort }
        parts.path = ""; parts.query = nil; parts.fragment = nil
        return parts.url
    }

    /// `host:port`, for the link the phone shows.
    public static func display(_ url: URL) -> String {
        guard let host = url.host else { return url.absoluteString }
        return "\(host):\(url.port ?? defaultPort)"
    }
}
