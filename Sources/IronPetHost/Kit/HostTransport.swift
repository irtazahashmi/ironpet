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
                var bootstrap = ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                    .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                    .childChannelInitializer(initializer)
                #if os(Windows)
                // SwiftNIO 2.105's Windows `recv` throws WSAEWOULDBLOCK where POSIX `read` reports "no more data". NIO reads again right
                // after a read that filled its buffer, and with a request that arrives in pieces (a TLS front sends 16 KiB at a time)
                // that second read can find nothing and closes the connection. One read per readiness event never reads blind.
                bootstrap = bootstrap.childChannelOption(ChannelOptions.maxMessagesPerRead, value: 1)
                #endif
                return bootstrap.bind(host: host, port: port)
            })
    }
}
