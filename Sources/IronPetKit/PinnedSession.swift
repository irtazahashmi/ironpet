#if canImport(Security)
import CryptoKit
import Foundation
import Security

/// Accepts a server certificate only when its SHA-256 matches the pin from the pairing link. A self-signed certificate on a LAN address
/// has no chain to check, so the pin is the whole trust decision. A mismatch cancels the challenge, so the request never leaves the device.
public final class PinnedSessionDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    public let pin: String
    private let lock = NSLock()
    private var rejected = false

    /// True when the latest challenge was cancelled because the certificate did not match the pin. URLSession reports that as a plain
    /// `.cancelled`, so this flag is the only way to tell a pin rejection from any other cancellation.
    public var lastChallengeWasRejected: Bool {
        lock.lock(); defer { lock.unlock() }
        return rejected
    }

    private func record(rejected value: Bool) {
        lock.lock(); rejected = value; lock.unlock()
    }

    /// Clears the flag before a request starts, so an old rejection cannot explain a later, unrelated cancellation.
    func clearRejection() { record(rejected: false) }

    public init(pin: String) { self.pin = Fingerprint.normalize(pin) ?? pin.lowercased() }

    /// Lowercase hex SHA-256 of the leaf certificate's DER.
    public static func fingerprint(of certificate: SecCertificate) -> String {
        SHA256.hash(data: SecCertificateCopyData(certificate) as Data).map { String(format: "%02x", $0) }.joined()
    }

    public static func leaf(of trust: SecTrust) -> SecCertificate? {
        (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first
    }

    public func accepts(_ trust: SecTrust) -> Bool {
        guard let leaf = Self.leaf(of: trust) else { return false }
        return Self.fingerprint(of: leaf) == pin
    }

    public func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                           completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust, accepts(trust) else {
            record(rejected: challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust)
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        record(rejected: false)
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}
#endif
