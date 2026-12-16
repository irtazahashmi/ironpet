import IronPetKit
import XCTest
@testable import IronPet
@testable import IronPetCore

@MainActor
final class WatchDeviceAPITests: XCTestCase {
    private var h: RemoteServerHarness!

    override func setUp() async throws {
        h = RemoteServerHarness()
        try await h.start()
    }

    override func tearDown() async throws {
        await h.stop()
    }

    // S3 & S4 (Mac side): paired iPhone mints a separate watch token, Mac lists the watch, revoking returns 401 for the watch while keeping iPhone paired.
    func testIssueWatchDeviceListsAndRevokesIndependently() async throws {
        let phone = try await h.pairDevice(name: "Ada's iPhone")
        let port = try XCTUnwrap(h.controller.server?.port)
        let endpoint = ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:\(port)")!)

        // Unauthenticated requests cannot mint a watch token.
        let unauth = try await h.request("POST", "/v1/devices/watch", body: ["device_name": "Apple Watch"])
        XCTAssertEqual(unauth.status, 401)

        // Paired iPhone requests a separate watch token.
        let phoneClient = IronPetClient(endpoint: endpoint, token: phone.token)
        let issued = try await phoneClient.issueWatchDevice(deviceName: "Apple Watch")

        XCTAssertTrue(issued.token.hasPrefix("ipt_"))
        XCTAssertNotEqual(issued.token, phone.token)
        XCTAssertNotEqual(issued.deviceID, phone.deviceID)
        XCTAssertEqual(issued.name, "Apple Watch")

        // Only the SHA-256 hash of the watch token is stored in SQLite; plaintext never hits the DB.
        let dump = try h.database.read { try $0.rows("SELECT * FROM remote_devices") }.flatMap { $0 }.compactMap { $0 as? String }
        XCTAssertFalse(dump.contains(issued.token))
        XCTAssertTrue(dump.contains(RemoteHash.hex(issued.token)))

        // Mac's PairedDevices list includes both the iPhone and the Apple Watch with kind == .watch.
        let rows = IronPetCore.PairedDevices.rows(devices: h.service.devices, peers: h.service.store.peers.all(), now: h.clock.now)
        XCTAssertEqual(rows.count, 2)
        let watchRow = try XCTUnwrap(rows.first { $0.id == issued.deviceID })
        XCTAssertEqual(watchRow.name, "Apple Watch")
        if case .inbound(let watchDevice) = watchRow.link {
            XCTAssertEqual(watchDevice.kind, SyncPeerKind.watch)
        } else {
            XCTFail("expected watch to be an inbound device")
        }

        // The watch's token authenticates GET /v1/devices/me.
        let watchClient = IronPetClient(endpoint: endpoint, token: issued.token)
        let me = try await watchClient.device()
        XCTAssertEqual(me.id, issued.deviceID)
        XCTAssertEqual(me.name, "Apple Watch")

        // A watch cannot mint a token for another watch.
        let nested = try await h.request("POST", "/v1/devices/watch", token: issued.token, body: ["device_name": "Second Watch"])
        XCTAssertEqual(nested.status, 403)

        // Revoking the watch on the Mac makes the watch receive 401 while the iPhone stays paired.
        XCTAssertTrue(h.service.revoke(issued.deviceID))
        let rowsAfterRevoke = IronPetCore.PairedDevices.rows(devices: h.service.devices, peers: h.service.store.peers.all(), now: h.clock.now)
        XCTAssertEqual(rowsAfterRevoke.map(\.id), [phone.deviceID])

        do {
            _ = try await watchClient.device()
            XCTFail("revoked watch token must be rejected with 401")
        } catch ClientError.unauthorized {
            // Expected (S4)
        }

        let phoneMe = try await phoneClient.device()
        XCTAssertEqual(phoneMe.id, phone.deviceID)
    }

    func testIssueWatchDeviceRejectsEmptyName() async throws {
        let phone = try await h.pairDevice(name: "Ada's iPhone")
        let reply = try await h.request("POST", "/v1/devices/watch", token: phone.token, body: ["device_name": "   "])
        XCTAssertEqual(reply.status, 400)
    }
}
