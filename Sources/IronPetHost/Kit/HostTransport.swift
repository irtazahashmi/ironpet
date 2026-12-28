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
                // Known bug, not worked around here: SwiftNIO 2.105's Windows poll selector removes the poll entry of a closed socket at the
                // next poll that returns events. If a new socket takes the same handle number before that, the cleanup deletes the new
                // socket's registration. Its events are dropped (a connection that never answers) and the event loop later spins on the
                // stale entry. A close and an accept in one loop tick can trigger it. Upstream: https://github.com/apple/swift-nio/issues/3832,
                // fixes proposed in https://github.com/apple/swift-nio/pull/3835 and https://github.com/apple/swift-nio/pull/3706. Update
                // SwiftNIO once one is released. The test clients wait after a close, see `TestSocket.closeAndSettle`.
                return bootstrap.bind(host: host, port: port)
            })
    }
}
