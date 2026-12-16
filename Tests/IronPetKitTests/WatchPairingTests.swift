import XCTest
@testable import IronPetKit

final class WatchPairingTests: XCTestCase {
    // MARK: - Handoff payload encoding (S3)

    func testPayloadRoundTripWithAllFields() throws {
        let endpoint = ServerEndpoint(baseURL: URL(string: "https://192.168.1.42:47322")!, pin: "a1b2c3d4e5f6")
        let payload = WatchPairingPayload(
            endpoint: endpoint,
            token: "ipt_watch_secret_token_123",
            deviceID: "dev-watch-1",
            macName: "Ada's MacBook Pro",
            nodeID: "node_0123456789abcdef"
        )

        let encoded = payload.encodeMessage()
        let decoded = try XCTUnwrap(WatchPairingPayload.decodeMessage(encoded))

        XCTAssertEqual(decoded, payload)
        XCTAssertFalse(payload.description.contains(payload.token), "token must never appear in description")
        XCTAssertFalse(payload.debugDescription.contains(payload.token), "token must never appear in debugDescription")
    }

    func testPayloadRoundTripWithoutOptionalFields() throws {
        let endpoint = ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:47322")!, pin: nil)
        let payload = WatchPairingPayload(
            endpoint: endpoint,
            token: "ipt_watch_token",
            deviceID: "dev-watch-2"
        )

        let encoded = payload.encodeMessage()
        XCTAssertNil(encoded["pin"])
        XCTAssertNil(encoded["mac_name"])
        XCTAssertNil(encoded["node_id"])

        let decoded = try XCTUnwrap(WatchPairingPayload.decodeMessage(encoded))
        XCTAssertEqual(decoded, payload)
    }

    func testDecodeRejectsInvalidPayloads() {
        let valid: [String: Any] = [
            "kind": WatchPairingPayload.messageKind,
            "version": WatchPairingPayload.messageVersion,
            "base_url": "https://10.0.0.5:47322",
            "token": "ipt_secret",
            "device_id": "dev-1",
        ]
        XCTAssertNotNil(WatchPairingPayload.decodeMessage(valid))

        var wrongKind = valid
        wrongKind["kind"] = "something_else"
        XCTAssertNil(WatchPairingPayload.decodeMessage(wrongKind))

        var wrongVersion = valid
        wrongVersion["version"] = 99
        XCTAssertNil(WatchPairingPayload.decodeMessage(wrongVersion))

        var badScheme = valid
        badScheme["base_url"] = "ftp://10.0.0.5:47322"
        XCTAssertNil(WatchPairingPayload.decodeMessage(badScheme))

        var blankToken = valid
        blankToken["token"] = "   \n "
        XCTAssertNil(WatchPairingPayload.decodeMessage(blankToken))

        var missingDeviceID = valid
        missingDeviceID.removeValue(forKey: "device_id")
        XCTAssertNil(WatchPairingPayload.decodeMessage(missingDeviceID))
    }

    // MARK: - iPhone WatchPairingModel (S3)

    @MainActor
    func testPairingModelIssuesTokenAndSendsHandoffWhenReachable() async throws {
        let endpoint = ServerEndpoint(baseURL: URL(string: "https://192.168.1.10:47322")!, pin: "deadbeef")
        let issued = WatchDeviceIssued(deviceID: "watch-id-1", token: "ipt_watch_tok_99", name: "Apple Watch")
        let issuer = FakeWatchTokenIssuer(result: .success(issued))
        let session = FakeWatchHandoffSession(isReachable: true)

        let model = WatchPairingModel(
            endpoint: endpoint,
            macName: "Studio Mac",
            nodeID: "node_aaaaaaaaaaaaaaaa",
            issuer: issuer,
            session: session
        )

        let ok = await model.pairWatch(deviceName: "Apple Watch")

        XCTAssertTrue(ok)
        XCTAssertEqual(model.status, .paired(deviceName: "Apple Watch"))
        XCTAssertEqual(issuer.requestedNames, ["Apple Watch"])
        XCTAssertEqual(session.sentMessages.count, 1)

        let sentPayload = try XCTUnwrap(WatchPairingPayload.decodeMessage(session.sentMessages[0]))
        XCTAssertEqual(sentPayload.endpoint, endpoint)
        XCTAssertEqual(sentPayload.token, "ipt_watch_tok_99")
        XCTAssertEqual(sentPayload.deviceID, "watch-id-1")
        XCTAssertEqual(sentPayload.macName, "Studio Mac")
        XCTAssertEqual(sentPayload.nodeID, "node_aaaaaaaaaaaaaaaa")
    }

    @MainActor
    func testPairingModelFailsWithoutIssuingTokenWhenWatchNotReachable() async {
        let endpoint = ServerEndpoint(baseURL: URL(string: "https://192.168.1.10:47322")!)
        let issuer = FakeWatchTokenIssuer(result: .success(WatchDeviceIssued(deviceID: "w1", token: "ipt_w1", name: "Apple Watch")))
        let session = FakeWatchHandoffSession(isReachable: false)

        let model = WatchPairingModel(endpoint: endpoint, issuer: issuer, session: session)
        let ok = await model.pairWatch()

        XCTAssertFalse(ok)
        XCTAssertTrue(issuer.requestedNames.isEmpty, "must not mint a watch token when the watch is unreachable")
        XCTAssertTrue(session.sentMessages.isEmpty)
        if case .failed(let message) = model.status {
            XCTAssertFalse(message.isEmpty)
        } else {
            XCTFail("expected failed status, got \(model.status)")
        }
    }

    @MainActor
    func testPairingModelReportsHandoffFailure() async {
        let endpoint = ServerEndpoint(baseURL: URL(string: "https://192.168.1.10:47322")!)
        let issuer = FakeWatchTokenIssuer(result: .success(WatchDeviceIssued(deviceID: "w1", token: "ipt_w1", name: "Apple Watch")))
        let session = FakeWatchHandoffSession(isReachable: true, sendError: WatchPairingError.handoffFailed("Watch disconnected"))

        let model = WatchPairingModel(endpoint: endpoint, issuer: issuer, session: session)
        let ok = await model.pairWatch()

        XCTAssertFalse(ok)
        XCTAssertEqual(model.status, .failed("Watch disconnected"))
    }

    // MARK: - WatchConnectionModel (S3 & S4)

    @MainActor
    func testWatchConnectionStoresHandoffAndPairs() async {
        let store = InMemoryWatchCredentialStore()
        let verifier = FakeWatchConnectionVerifier(result: .success(RemoteDevice(id: "watch-id-1", name: "Apple Watch")))
        let model = WatchConnectionModel(store: store, verifier: verifier)

        XCTAssertEqual(model.launchState, .notPaired)

        let payload = WatchPairingPayload(
            endpoint: ServerEndpoint(baseURL: URL(string: "https://192.168.1.10:47322")!, pin: "abc123"),
            token: "ipt_watch_token",
            deviceID: "watch-id-1",
            macName: "Studio Mac"
        )
        let accepted = model.receiveHandoff(payload.encodeMessage())

        XCTAssertTrue(accepted)
        XCTAssertEqual(store.load(), payload)
        XCTAssertEqual(model.launchState, .paired)

        await model.connect()
        XCTAssertEqual(model.launchState, .paired)
        XCTAssertNil(model.lastError)
    }

    @MainActor
    func testWatchConnectionRejectsInvalidHandoff() {
        let store = InMemoryWatchCredentialStore()
        let verifier = FakeWatchConnectionVerifier(result: .success(RemoteDevice(id: "watch-id-1", name: "Apple Watch")))
        let model = WatchConnectionModel(store: store, verifier: verifier)

        XCTAssertFalse(model.receiveHandoff(["kind": "unknown"]))
        XCTAssertNil(store.load())
        XCTAssertEqual(model.launchState, .notPaired)
    }

    // S4: Watch revoked on Mac -> 401 -> clears token and shows "Not paired"
    @MainActor
    func testWatchConnectionClearsCredentialsAndShowsNotPairedOnUnauthorized() async {
        let payload = WatchPairingPayload(
            endpoint: ServerEndpoint(baseURL: URL(string: "https://192.168.1.10:47322")!, pin: "abc123"),
            token: "ipt_revoked_watch_token",
            deviceID: "watch-id-revoked",
            macName: "Studio Mac"
        )
        let store = InMemoryWatchCredentialStore(payload)
        let verifier = FakeWatchConnectionVerifier(result: .failure(ClientError.unauthorized))
        let model = WatchConnectionModel(store: store, verifier: verifier)

        XCTAssertEqual(model.launchState, .paired)

        await model.connect()

        XCTAssertNil(store.load(), "revoked watch token must be deleted from storage")
        XCTAssertNil(model.payload)
        XCTAssertEqual(model.launchState, .notPaired)
        XCTAssertEqual(model.launchState.title, "Not paired")
    }

    @MainActor
    func testWatchConnectionKeepsCredentialsOnTransientNetworkError() async {
        let payload = WatchPairingPayload(
            endpoint: ServerEndpoint(baseURL: URL(string: "https://192.168.1.10:47322")!),
            token: "ipt_watch_token",
            deviceID: "watch-id-1"
        )
        let store = InMemoryWatchCredentialStore(payload)
        let verifier = FakeWatchConnectionVerifier(result: .failure(ClientError.transport("offline")))
        let model = WatchConnectionModel(store: store, verifier: verifier)

        await model.connect()

        XCTAssertEqual(store.load(), payload, "network error must not wipe stored pairing")
        XCTAssertEqual(model.launchState, .paired)
        XCTAssertNotNil(model.lastError)
    }
}

// MARK: - Test Doubles

private final class FakeWatchTokenIssuer: WatchTokenIssuer, @unchecked Sendable {
    let result: Result<WatchDeviceIssued, Error>
    private let lock = NSLock()
    private var _requestedNames: [String] = []

    var requestedNames: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _requestedNames
    }

    init(result: Result<WatchDeviceIssued, Error>) {
        self.result = result
    }

    func issueWatchDevice(deviceName: String) async throws -> WatchDeviceIssued {
        lock.lock()
        _requestedNames.append(deviceName)
        lock.unlock()
        return try result.get()
    }
}

private final class FakeWatchHandoffSession: WatchHandoffSession {
    var isReachable: Bool
    var sendError: Error?
    private(set) var sentMessages: [[String: Any]] = []

    init(isReachable: Bool, sendError: Error? = nil) {
        self.isReachable = isReachable
        self.sendError = sendError
    }

    func sendPairingMessage(_ message: [String: Any]) async throws {
        if let sendError { throw sendError }
        sentMessages.append(message)
    }
}

private final class InMemoryWatchCredentialStore: WatchCredentialStore {
    private var stored: WatchPairingPayload?

    init(_ initial: WatchPairingPayload? = nil) {
        self.stored = initial
    }

    func load() -> WatchPairingPayload? { stored }

    func save(_ payload: WatchPairingPayload) throws { stored = payload }

    func delete() { stored = nil }
}

private final class FakeWatchConnectionVerifier: WatchConnectionVerifier, @unchecked Sendable {
    let result: Result<RemoteDevice, Error>

    init(result: Result<RemoteDevice, Error>) {
        self.result = result
    }

    func verify(payload: WatchPairingPayload) async throws -> RemoteDevice {
        try result.get()
    }
}
