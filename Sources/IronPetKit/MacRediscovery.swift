import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A Mac announced on the local network as `_ironpet._tcp`, with the address it resolved to and the TXT key `node` it announced.
public struct FoundService: Equatable, Sendable {
    public var name: String
    public var baseURL: URL
    /// The TXT key `node`. Nil when the announcement has none, as the Swift app's does not.
    public var nodeID: String?

    public init(name: String, baseURL: URL, nodeID: String? = nil) {
        self.name = name; self.baseURL = baseURL; self.nodeID = nodeID
    }
}

/// Decides whether a paired Mac that stopped answering has moved to one of the addresses found on the network.
/// The phone takes a new address only when the announced node id equals the paired Mac's and the certificate at that address matches the
/// stored pin. In every other case it keeps the old address.
public enum MacRediscovery {
    public enum Decision: Equatable, Sendable {
        case keep
        case move(URL)
    }

    /// `fingerprint` reads the SHA-256 of the leaf certificate the service's address presents. `log` gets a line for a service with the
    /// right node id and a wrong pin or an unreadable certificate. The line holds the node id and never a token.
    public static func decide(paired: PairedDevice, found: [FoundService],
                              fingerprint: (FoundService) async throws -> String,
                              log: (String) -> Void = { _ in }) async -> Decision {
        // A pairing without a pin (a front URL such as `tailscale serve`) cannot say who answers, and one without a node id cannot say which Mac to look for.
        guard let pin = paired.endpoint.pin, let node = paired.nodeID else { return .keep }
        for service in found where service.nodeID == node && service.baseURL.scheme?.lowercased() == "https" {
            do {
                let seen = try await fingerprint(service)
                if seen == pin { return .move(service.baseURL) }
                log("Ignored a service for node \(node): its certificate is not the pinned one.")
            } catch {
                log("Ignored a service for node \(node): its certificate could not be read.")
            }
        }
        return .keep
    }
}

extension PairedDevices {
    /// Gives the Mac paired as `deviceID` a new base URL. The token, pin, node id, name and the other Macs stay as they are.
    /// Returns false when there is no such Mac or its address is already that one.
    @discardableResult
    public mutating func moveEndpoint(deviceID: String, to baseURL: URL) -> Bool {
        guard let index = devices.firstIndex(where: { $0.deviceID == deviceID }), devices[index].endpoint.baseURL != baseURL else { return false }
        devices[index].endpoint.baseURL = baseURL
        return true
    }
}

#if canImport(Security)
extension MacRediscovery {
    /// The SHA-256 of the leaf certificate `service` presents, read with the code the pairing uses (`SeenCertificate`). It sends one
    /// request without a token, so nothing secret goes to an address that is not proven yet.
    public static func presentedFingerprint(of service: FoundService) async throws -> String {
        let seen = SeenCertificate()
        let session = URLSession(configuration: .ephemeral, delegate: CapturingSessionDelegate(seen: seen), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: service.baseURL, timeoutInterval: 5)
        request.httpMethod = "HEAD"
        // Any answer, even an error status, has completed the handshake. A refused handshake throws.
        _ = try? await session.data(for: request)
        guard let fingerprint = seen.fingerprint else { throw ClientError.certificateMismatch }
        return fingerprint
    }
}
#endif
