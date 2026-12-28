import Foundation
import HTTPTypes
import NIOCore
import NIOPosix
import XCTest
@testable import IronPetServer

/// A refused WebSocket upgrade is answered once, by the upgrade check. The REST route of the same path is not asked, because it reads the
/// same limits a moment later, and when a socket closed or the rate window moved in between it answered 426 where the check had said 429.
final class RefusedUpgradeTests: XCTestCase {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func hit() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    private func listener(router: Router) async throws -> HTTPListener {
        try await HTTPListener.start(host: "127.0.0.1", port: 0, router: router) { host, port, initializer in
            var bootstrap = ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .childChannelInitializer(initializer)
            #if os(Windows)
            bootstrap = bootstrap.childChannelOption(ChannelOptions.maxMessagesPerRead, value: 1) // see HostTransport
            #endif
            return bootstrap.bind(host: host, port: port)
        }
    }

    /// The REST route says 426 whenever it is asked, as `/v1/events` does when the limits read fine the second time.
    private func router(upgrade: @escaping @Sendable () -> ShouldUpgrade, rest: Counter) -> Router {
        let router = Router()
        router.ws("/events", shouldUpgrade: { _, _ in upgrade() }) { _, _, _ in }
        router.get("/events") { _, _ in
            rest.hit()
            return RemoteServer.error(426, "upgrade_required", "this route is a WebSocket")
        }
        return router
    }

    func testARefusedUpgradeIsAnsweredWithTheRefusalAndTheRestRouteIsNotAsked() async throws {
        let rest = Counter()
        let server = try await listener(router: router(upgrade: { .refuse(RemoteServer.limited(5)) }, rest: rest))
        let port = try XCTUnwrap(server.port)
        for _ in 0..<20 {
            do {
                let socket = try await TestSocket.connect(port: port, path: "/events", token: nil)
                socket.drop()
                XCTFail("a refused upgrade was upgraded")
            } catch let refused as TestSocket.Refused {
                XCTAssertEqual(refused.status, 429)
            }
        }
        XCTAssertEqual(rest.value, 0, "the REST route answered a request whose upgrade the check had refused")
        await server.stop()
    }

    func testAnUpgradeThatIsNotRefusedFallsThroughToTheRestRoute() async throws {
        let rest = Counter()
        let server = try await listener(router: router(upgrade: { .dontUpgrade }, rest: rest))
        let port = try XCTUnwrap(server.port)
        do {
            let socket = try await TestSocket.connect(port: port, path: "/events", token: nil)
            socket.drop()
            XCTFail("an upgrade that was not allowed was upgraded")
        } catch let refused as TestSocket.Refused {
            XCTAssertEqual(refused.status, 426)
        }
        XCTAssertEqual(rest.value, 1)
        await server.stop()
    }
}
