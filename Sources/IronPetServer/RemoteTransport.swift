import Foundation
import Hummingbird
import HummingbirdCore
import IronPetCore
import NIOCore

/// What a listener needs from the platform, so the server's routes and gate run the same on the Mac app and on `IronPetHost`.
/// The Mac app supplies Network.framework and the Keychain. The host supplies BoringSSL on a plain NIO event loop group.
package struct RemoteTransport: @unchecked Sendable {
    package init(eventLoopGroup: EventLoopGroupProvider, hasAddress: @escaping @Sendable (String) -> Bool,
                 makeTLS: @escaping @Sendable (RemoteIdentity.Material) throws -> RemoteTLS) {
        self.eventLoopGroup = eventLoopGroup
        self.hasAddress = hasAddress
        self.makeTLS = makeTLS
    }

    /// The event loop group both listeners run on.
    package var eventLoopGroup: EventLoopGroupProvider
    /// Whether this machine has the address. A listener on one it lacks would wait for it or fail late, so `start` checks first.
    package var hasAddress: @Sendable (String) -> Bool
    /// Turns the certificate and key of `RemoteIdentity` into what the HTTPS listener presents.
    package var makeTLS: @Sendable (RemoteIdentity.Material) throws -> RemoteTLS
}

/// The HTTPS half of a listener. `wrap` and `configure` put the certificate on the listener, and `close` releases what holds it
/// (the Mac's temporary keychain) when the listener stops.
package struct RemoteTLS: @unchecked Sendable {
    package init(wrap: @escaping @Sendable (HTTPServerBuilder) throws -> HTTPServerBuilder = { $0 },
                 configure: @escaping @Sendable (inout ApplicationConfiguration) -> Void = { _ in },
                 close: @escaping @Sendable () -> Void = {}, handle: AnyObject? = nil) {
        self.handle = handle
        self.wrap = wrap
        self.configure = configure
        self.close = close
    }

    /// What the platform keeps alive for the listener, for a test to reach. The Mac's is its `RemoteTLSKeychain`.
    package var handle: AnyObject?
    package var wrap: @Sendable (HTTPServerBuilder) throws -> HTTPServerBuilder
    package var configure: @Sendable (inout ApplicationConfiguration) -> Void
    package var close: @Sendable () -> Void
}
