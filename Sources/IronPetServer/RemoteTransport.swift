import Foundation
import IronPetCore
import NIOCore

/// What a listener needs from the platform, so the server's routes and gate run the same on the Mac app and on `IronPetHost`.
/// The Mac app supplies Network.framework and the Keychain. The host supplies a plain NIO socket and no TLS.
package struct RemoteTransport: @unchecked Sendable {
    /// `bind` opens a plain listening socket. `makeTLS` is nil where the platform has no TLS listener.
    package init(eventLoopGroup: EventLoopGroup, hasAddress: @escaping @Sendable (String) -> Bool,
                 bind: @escaping @Sendable (_ host: String, _ port: Int, _ initializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>) -> EventLoopFuture<Channel>,
                 makeTLS: (@Sendable (RemoteIdentity.Material) throws -> RemoteTLS)? = nil) {
        self.eventLoopGroup = eventLoopGroup
        self.hasAddress = hasAddress
        self.bind = bind
        self.makeTLS = makeTLS
    }

    package var eventLoopGroup: EventLoopGroup
    /// Whether this machine has the address. A listener on one it lacks would wait for it or fail late, so `start` checks first.
    package var hasAddress: @Sendable (String) -> Bool
    package var bind: @Sendable (String, Int, @escaping @Sendable (Channel) -> EventLoopFuture<Void>) -> EventLoopFuture<Channel>
    /// Turns the certificate and key of `RemoteIdentity` into the HTTPS listener's socket.
    package var makeTLS: (@Sendable (RemoteIdentity.Material) throws -> RemoteTLS)?
}

/// The HTTPS half of a listener. `bind` opens a listening socket that presents the certificate, and `close` releases what holds it
/// (the Mac's temporary keychain) when the listener stops.
package struct RemoteTLS: @unchecked Sendable {
    package init(bind: @escaping @Sendable (String, Int, @escaping @Sendable (Channel) -> EventLoopFuture<Void>) -> EventLoopFuture<Channel>,
                 close: @escaping @Sendable () -> Void = {}, handle: AnyObject? = nil) {
        self.bind = bind
        self.close = close
        self.handle = handle
    }

    /// What the platform keeps alive for the listener, for a test to reach. The Mac's is its `RemoteTLSKeychain`.
    package var handle: AnyObject?
    package var bind: @Sendable (String, Int, @escaping @Sendable (Channel) -> EventLoopFuture<Void>) -> EventLoopFuture<Channel>
    package var close: @Sendable () -> Void
}
