import Foundation
import IronPetCore
import IronPetServer
import Network
import NIOCore
import NIOTransportServices
import Security
import IronPetRemoteNetwork

/// The listeners of the Mac server: Network.framework for both, and a temporary keychain that holds the certificate it needs as a
/// `SecIdentity`. The Mac app and `IronPetHost` on macOS share it.
package enum MacRemoteTransport {
    package static let transport = RemoteTransport(
        eventLoopGroup: NIOTSEventLoopGroup.singleton,
        hasAddress: { address in RemoteNetwork.interfaces().contains { $0.ip == address } },
        bind: { host, port, initializer in
            NIOTSListenerBootstrap(group: NIOTSEventLoopGroup.singleton)
                .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .childChannelInitializer(initializer)
                .bind(host: host, port: port)
        },
        makeTLS: { material in
            RemoteTLSKeychain.removeStale()
            let keychain = try RemoteTLSKeychain(material)
            keychain.keepUnlocked()
            let options = NWProtocolTLS.Options()
            guard let identity = sec_identity_create(keychain.identity) else { throw RemoteTLSKeychain.Failure.identity(0) }
            sec_protocol_options_set_local_identity(options.securityProtocolOptions, identity)
            let tls = TLSBox(options)
            return RemoteTLS(bind: { host, port, initializer in
                NIOTSListenerBootstrap(group: NIOTSEventLoopGroup.singleton)
                    .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                    .tlsOptions(tls.options)
                    .childChannelInitializer(initializer)
                    .bind(host: host, port: port)
            }, close: { keychain.close() }, handle: keychain)
        })
}

/// `NWProtocolTLS.Options` is not `Sendable`. The listener reads it from the bind closure only, after it is set up.
private struct TLSBox: @unchecked Sendable {
    let options: NWProtocolTLS.Options
    init(_ options: NWProtocolTLS.Options) { self.options = options }
}
