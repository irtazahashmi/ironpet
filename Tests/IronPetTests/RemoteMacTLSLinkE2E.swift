import XCTest
@testable import IronPet
@testable import IronPetCore

/// The Mac side of `desktop/shell-core/tests/mac_tls_e2e.rs`. It runs only when `IRONPET_MAC_TLS_E2E=1`, so a plain `swift test` skips it.
/// It serves the Mac's own TLS listener (Network.framework) on 127.0.0.1, writes the pairing link to the file named by
/// `IRONPET_MAC_TLS_LINK`, allows the one pairing the Rust client asks for, and waits up to 60 seconds for the client to write
/// `<link file>.done`. The Rust test then proves that rustls accepts this listener's certificate and TLS settings with the pin.
@MainActor
final class RemoteMacTLSLinkE2E: XCTestCase {
    func testTheRustClientPairsWithTheMacTLSListener() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["IRONPET_MAC_TLS_E2E"] == "1", "set IRONPET_MAC_TLS_E2E=1 and IRONPET_MAC_TLS_LINK to run this")
        let linkPath = try XCTUnwrap(env["IRONPET_MAC_TLS_LINK"], "IRONPET_MAC_TLS_LINK names the file that receives the link")
        let h = RemoteServerHarness()
        try await h.startSecure(RemoteServerHarness.loopbackInterface.ip)
        let code = h.service.newPairingCode()
        let link = try XCTUnwrap(RemoteController.pairingLink(baseURL: "https://127.0.0.1:\(h.port)", code: code))
        try link.write(toFile: linkPath, atomically: true, encoding: .utf8)
        let done = URL(fileURLWithPath: linkPath + ".done")
        let deadline = Date().addingTimeInterval(60)
        var allowed = false
        while Date() < deadline {
            if !allowed, let bubble = h.api.bubbles.list().first(where: { $0.id.hasPrefix("remote-pairing:") }),
               let action = bubble.actions.first(where: { $0.title == "Allow" }) {
                try h.api.bubbles.press(PressBubbleRequest(bubble: bubble.id, action: action.id))
                allowed = true
            }
            if FileManager.default.fileExists(atPath: done.path) { break }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        XCTAssertTrue(allowed, "the Rust client never asked to pair")
        XCTAssertTrue(FileManager.default.fileExists(atPath: done.path), "the Rust client did not finish within 60 seconds")
        await h.stop()
    }
}
