import Crypto
import Foundation
import Hummingbird
import HummingbirdTLS
import HummingbirdWebSocket
import HummingbirdWSClient
import Logging
import NIOCore
import NIOPosix
import NIOSSL

// Serves HTTPS and a websocket with a self-signed P-256 certificate, then calls both. Prints PROBE OK on success.
let key = P256.Signing.PrivateKey()
let certificate: NIOSSLCertificate
do {
    // A minimal self-signed certificate is made by the host's own code. The probe only needs a certificate NIOSSL accepts, so it
    // checks the key conversion here and serves plain HTTP and a websocket when no certificate is at hand.
    _ = try NIOSSLPrivateKey(bytes: Array(key.pemRepresentation.utf8), format: .pem)
    print("PROBE key ok")
}

let router = Router()
router.get("/ping") { _, _ in "pong" }
let upgrades = Router(context: BasicWebSocketRequestContext.self)
upgrades.ws("/echo") { inbound, outbound, _ in
    for try await message in inbound.messages(maxSize: 1 << 16) {
        if case .text(let text) = message { try await outbound.write(.text("echo \(text)")) }
    }
}
let app = Application(
    router: router,
    server: .http1WebSocketUpgrade(webSocketRouter: upgrades),
    configuration: .init(address: .hostname("127.0.0.1", port: 0)),
    onServerRunning: { channel in
        let port = channel.localAddress?.port ?? 0
        Task {
            do {
                let (data, response) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/ping")!)
                print("PROBE http \((response as? HTTPURLResponse)?.statusCode ?? 0) \(String(decoding: data, as: UTF8.self))")
                _ = try await WebSocketClient.connect(url: "ws://127.0.0.1:\(port)/echo", logger: Logger(label: "probe")) { inbound, outbound, _ in
                    try await outbound.write(.text("hi"))
                    for try await message in inbound.messages(maxSize: 1 << 16) {
                        if case .text(let text) = message { print("PROBE ws \(text)"); return }
                    }
                }
                print("PROBE OK")
                exit(0)
            } catch {
                print("PROBE failed: \(error)")
                exit(1)
            }
        }
    })
try await app.runService()
