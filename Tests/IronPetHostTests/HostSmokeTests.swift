#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import HummingbirdCore
import HummingbirdWSClient
import HummingbirdWebSocket
import HTTPTypes
import IronPetKit
import Logging
import NIOCore
import NIOPosix
import NIOSSL
import NIOTLS
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit

/// Starts the host in this process, pairs IronPetKit's client with it the way the iPhone app does, and sends a chat message to an
/// agent CLI that is a stub on `PATH`. The same test runs on the Windows runner, which is the only Windows check there is.
@MainActor
final class HostSmokeTests: XCTestCase {
    private static var root: URL = {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-host-\(UUID().uuidString)")
        let bin = root.appendingPathComponent("bin")
        try? FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        // `Paths.root` reads these once, so they are set before anything touches it.
        setenv("IRONPET_ROOT", root.appendingPathComponent("data").path, 1)
        setenv("IRONPET_LOGIN_PATH", bin.path, 1)
        return root
    }()

    private var host: HostApp?

    override func setUp() async throws {
        let bin = Self.root.appendingPathComponent("bin")
        #if os(Windows)
        let name = "cursor-agent.exe", stubName = "IronPetStubAgent.exe"
        #else
        let name = "cursor-agent", stubName = "IronPetStubAgent"
        #endif
        let stub = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent(stubName)
        let target = bin.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: target.path) { try FileManager.default.copyItem(at: stub, to: target) }
    }

    override func tearDown() async throws {
        await host?.stop()
        host = nil
    }

    private func startHost(bind: String) async throws -> HostApp {
        // The chat starts the agent this preference names. `cursor` runs `cursor-agent acp`, which the stub stands in for.
        UserDefaults.standard.set("cursor", forKey: "chatAgent")
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: bind, name: "Smoke host", autoAllowPairing: true))
        try await app.start()
        host = app
        return app
    }

    private func pair(_ app: HostApp, network: Bool) async throws -> PairedDevice {
        let link = try XCTUnwrap(app.pairingLink(network: network))
        return try await PairingFlow(link: link, deviceName: "Smoke client", nodeID: nil, kind: .windows, pollInterval: .milliseconds(50)).run()
    }

    func testDataFolderIsCreatedAndTheHostListensOnLoopback() async throws {
        let app = try await startHost(bind: "none")
        XCTAssertTrue(FileManager.default.fileExists(atPath: Paths.root.appendingPathComponent("ironpet.db").path))
        XCTAssertTrue(Paths.root.path.hasPrefix(Self.root.path))
        XCTAssertNotNil(app.server.port)
        XCTAssertNil(app.server.secureAddress)
    }

    func testAutoAllowIsRefusedWhenTheHostListensOnTheNetwork() async throws {
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "192.0.2.5", autoAllowPairing: true))
        do {
            try await app.start()
            XCTFail("the host started with auto-allow on a network address")
        } catch {
            XCTAssertEqual(error as? HostError, .autoAllowOnNetwork("192.0.2.5"))
        }
        XCTAssertNil(app.server.port)
        // The same refusal when no address was named and the host would find its own network address.
        let found = try HostApp(settings: HostSettings(port: 0, autoAllowPairing: true))
        if await HostNetwork.primaryIPv4() != nil {
            do { try await found.start(); XCTFail("auto-allow started on the found network address") } catch { XCTAssertTrue(error is HostError) }
        }
    }

    /// S2: the pairing response has the shape the Mac app gives, and the host records the client as a Windows device.
    func testAClientPairsOverHTTPAndTheHostRecordsItsKind() async throws {
        let app = try await startHost(bind: "none")
        let paired = try await pair(app, network: false)
        XCTAssertFalse(paired.token.isEmpty)
        XCTAssertFalse(paired.deviceID.isEmpty)
        XCTAssertEqual(paired.name, "Smoke host")
        let device = try XCTUnwrap(app.service.devices.first { $0.id == paired.deviceID })
        XCTAssertEqual(device.kind, .windows)
        XCTAssertEqual(HostApp.kind, ClientKind.currentHost)
    }

    /// The HTTPS listener presents the certificate whose SHA-256 the pairing link carries, so a phone can pin it.
    func testTheHTTPSListenerPresentsThePinnedCertificate() async throws {
        let app = try await startHost(bind: "127.0.0.1")
        let link = try XCTUnwrap(app.pairingLink(network: true))
        let presented = try await Self.presentedFingerprint(host: "127.0.0.1", port: try XCTUnwrap(app.server.port))
        XCTAssertEqual(presented, link.fingerprint)
        XCTAssertEqual(link.baseURL.scheme, "https")
    }

    #if canImport(Darwin)
    /// IronPetKit's client pins the certificate only where Security exists, which is Apple platforms, so the pinned pairing runs there.
    func testAClientPairsOverHTTPSWithThePinnedCertificate() async throws {
        let app = try await startHost(bind: "127.0.0.1")
        let paired = try await pair(app, network: true)
        XCTAssertEqual(paired.endpoint.baseURL.scheme, "https")
        XCTAssertNotNil(paired.endpoint.pin)
        let snapshot = try await IronPetClient(endpoint: paired.endpoint, token: paired.token).chat()
        XCTAssertFalse(snapshot.agent.id.isEmpty)
    }
    #endif

    /// S3: a message sent through the API starts the agent CLI found on PATH, and its reply arrives on the event socket.
    func testAChatMessageRunsTheAgentAndTheReplyStreamsOverTheSocket() async throws {
        let app = try await startHost(bind: "none")
        let paired = try await pair(app, network: false)
        let client = IronPetClient(endpoint: paired.endpoint, token: paired.token)
        let port = try XCTUnwrap(app.server.port)

        let found = Box()
        let replies = Task {
            _ = try? await WebSocketClient.connect(url: "ws://127.0.0.1:\(port)/v1/events",
                                                   configuration: .init(additionalHeaders: [.authorization: "Bearer \(paired.token)"]),
                                                   logger: Logger(label: "smoke")) { inbound, _, _ in
                for try await message in inbound.messages(maxSize: 1 << 20) {
                    if case .text(let text) = message, text.contains("stub reply") {
                        found.text = text
                        return
                    }
                }
            }
        }
        defer { replies.cancel() }
        // The socket needs a moment to open before the message makes events.
        try await Task.sleep(for: .milliseconds(500))
        let sent = try await client.sendMessage(text: "hello from the smoke test", clientID: UUID().uuidString)
        XCTAssertFalse(sent.outcome.isEmpty)

        var waited = 0.0
        while found.text == nil, waited < 60 {
            try await Task.sleep(for: .milliseconds(200))
            waited += 0.2
        }
        // The reply arrives in two chunks, and the event for the first can come before the second is in the transcript.
        var snapshot = try await client.chat()
        for _ in 0..<50 where !snapshot.items.contains(where: { Self.isStubReply($0.text, to: "hello from the smoke test") }) {
            try await Task.sleep(for: .milliseconds(200))
            snapshot = try await client.chat()
        }
        XCTAssertNotNil(found.text, "no event carried the stub agent's reply")
        XCTAssertTrue(snapshot.items.contains { Self.isStubReply($0.text, to: "hello from the smoke test") },
                      "state \(snapshot.state), items \(snapshot.items.map { "\($0.kind): \($0.text ?? "")" })")
    }

    // MARK: Helpers

    /// The stub echoes the whole prompt, which the chat starts with its own instructions, so the reply holds the user's text last.
    private static func isStubReply(_ text: String?, to message: String) -> Bool {
        guard let text, text.hasPrefix("stub reply to: ") else { return false }
        return text.contains(message)
    }

    /// Connects with TLS and no verification, and returns the SHA-256 of the certificate the server presented.
    private static func presentedFingerprint(host: String, port: Int) async throws -> String {
        var configuration = TLSConfiguration.makeClientConfiguration()
        configuration.certificateVerification = .none
        let context = try NIOSSLContext(configuration: configuration)
        let group = MultiThreadedEventLoopGroup.singleton
        let result = group.next().makePromise(of: [UInt8].self)
        let channel = try await ClientBootstrap(group: group).channelInitializer { channel in
            do {
                let handler = try NIOSSLClientHandler(context: context, serverHostname: nil)
                return channel.pipeline.addHandler(handler).flatMap { channel.pipeline.addHandler(PeerCertificateReader(result)) }
            } catch { return channel.eventLoop.makeFailedFuture(error) }
        }.connect(host: host, port: port).get()
        defer { channel.close(promise: nil) }
        let der = try await result.futureResult.get()
        return RemoteHash.hex(Data(der))
    }
}

private final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    var text: String? {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

private extension ClientKind {
    static var currentHost: ClientKind { HostApp.kind }
}

/// Reads the server's certificate once the handshake completes.
private final class PeerCertificateReader: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    private let promise: EventLoopPromise<[UInt8]>

    init(_ promise: EventLoopPromise<[UInt8]>) { self.promise = promise }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case TLSUserEvent.handshakeCompleted = event {
            context.pipeline.handler(type: NIOSSLHandler.self).whenComplete { result in
                guard case .success(let handler) = result, let certificate = handler.peerCertificate,
                      let der = try? certificate.toDERBytes() else { return self.promise.fail(ChannelError.inappropriateOperationForState) }
                self.promise.succeed(der)
            }
        }
        context.fireUserInboundEventTriggered(event)
    }
}
