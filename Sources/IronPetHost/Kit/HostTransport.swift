#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import Hummingbird
import HummingbirdCore
import HummingbirdTLS
import IronPetCore
import IronPetServer
import NIOCore
import NIOPosix
import NIOSSL

/// The host's listeners: SwiftNIO sockets, with BoringSSL for HTTPS. It presents the certificate `RemoteIdentity` made, the one a
/// phone pins by its SHA-256, so a phone pairs with the host the way it pairs with the Mac app.
package enum HostTransport {
    package static func make() -> RemoteTransport {
        RemoteTransport(
            eventLoopGroup: .shared(MultiThreadedEventLoopGroup.singleton),
            // Binding an address this machine lacks fails at once with NIO, so no interface list is needed to check it.
            hasAddress: { _ in true },
            makeTLS: { material in
                let certificate = try NIOSSLCertificate(bytes: Array(material.der), format: .der)
                let key = try NIOSSLPrivateKey(bytes: Array(material.key.pemRepresentation.utf8), format: .pem)
                var configuration = TLSConfiguration.makeServerConfiguration(certificateChain: [.certificate(certificate)], privateKey: .privateKey(key))
                configuration.minimumTLSVersion = .tlsv12
                return RemoteTLS(wrap: { try HTTPServerBuilder.tls($0, tlsConfiguration: configuration) })
            })
    }
}
