import Foundation
import IronPetCore
import IronPetServer
import NIOCore
import NIOPosix

/// The host's listeners: plain SwiftNIO sockets. The host serves HTTP on loopback only. HTTPS for a phone on the network needs a TLS
/// library, which the host leaves to a separate front, so `makeTLS` is nil.
package enum HostTransport {
    package static func make() -> RemoteTransport {
        RemoteTransport(
            eventLoopGroup: MultiThreadedEventLoopGroup.singleton,
            // Binding an address this machine lacks fails at once with NIO, so no interface list is needed to check it.
            hasAddress: { _ in true },
            bind: { host, port, initializer in
                ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                    .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                    .childChannelInitializer(initializer)
                    .bind(host: host, port: port)
            })
    }
}
