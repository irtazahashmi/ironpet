import XCTest
import IronPetKit
@testable import IronPetCore

/// A valid pairing code is the only check for a phone or a desktop app: the device is in at once, with no Allow. A desktop app holds Full
/// control from the start. A Mac and a request without a code still wait for Allow. The code stays random, single use, short and guarded.
final class RemoteCodePairingTests: XCTestCase {
    private final class Box<T>: @unchecked Sendable {
        var value: T
        init(_ value: T) { self.value = value }
    }

    private var clock = Date(timeIntervalSince1970: 1_800_000_000)

    private func service(_ database: Database? = nil) throws -> RemoteService {
        let database = try database ?? Database(path: nil, migrations: AppMigrations.all)
        return RemoteService(store: RemoteStore(database: database), identity: RemoteIdentity(storage: MemoryKeyStorage()), now: { [unowned self] in clock })
    }

    private func pair(_ service: RemoteService, kind: String? = nil, name: String = "Test device", local: Bool = false, code: String? = nil) -> RemotePairResult {
        service.pair(code: code ?? service.newPairingCode().code, deviceName: name, publicKey: nil, kind: kind, local: local)
    }

    private func accepted(_ result: RemotePairResult, file: StaticString = #filePath, line: UInt = #line) throws -> RemotePairAccepted {
        guard case .accepted(let accepted) = result else {
            XCTFail("not accepted: \(result)", file: file, line: line)
            throw CancellationError()
        }
        return accepted
    }

    // MARK: Admission

    func testAPhoneWithAValidCodeIsAllowedByTheFirstPollWithNoRequestAndNoScope() throws {
        let service = try service()
        let requests = Box<[RemotePairingRequest]>([]), paired = Box<[(IronPetCore.RemoteDevice, Bool)]>([])
        service.onPairingRequest = { requests.value.append($0) }
        service.onDevicePaired = { paired.value.append(($0, $1)) }
        let accepted = try accepted(pair(service, name: "Ana's iPhone"))
        guard case .allowed(let token, let deviceID, _, _) = service.poll(id: accepted.pairingID, secret: accepted.secret) else { return XCTFail("the first poll must answer allowed") }
        XCTAssertTrue(token.hasPrefix("ipt_"))
        XCTAssertTrue(requests.value.isEmpty, "no Allow bubble")
        XCTAssertEqual(paired.value.map(\.0.id), [deviceID])
        XCTAssertEqual(paired.value.map(\.1), [false])
        let device = try XCTUnwrap(service.devices.first)
        XCTAssertEqual(device.kind, .phone)
        XCTAssertEqual(device.scopes, [], "a phone holds no scope")
        XCTAssertEqual(service.poll(id: accepted.pairingID, secret: accepted.secret), .gone, "the token comes out once")
        guard case .device(let found) = service.authenticate(authorization: "Bearer \(token)", origin: nil) else { return XCTFail("the token works") }
        XCTAssertEqual(found.id, deviceID)
    }

    func testADesktopAppWithAValidCodeHoldsFullControlAndKeepsItsLocalPairing() throws {
        let service = try service()
        let paired = Box<[(IronPetCore.RemoteDevice, Bool)]>([])
        service.onDevicePaired = { paired.value.append(($0, $1)) }
        let far = try accepted(pair(service, kind: "windows", name: "Far PC"))
        let near = try accepted(pair(service, kind: "windows", name: "Near PC", local: true))
        for pairing in [far, near] {
            guard case .allowed = service.poll(id: pairing.pairingID, secret: pairing.secret) else { return XCTFail("allowed at once") }
        }
        let devices = service.devices
        XCTAssertEqual(devices.first { $0.name == "Far PC" }?.scopes, [RemoteScope.desktop], "the scope is stored with the row")
        XCTAssertEqual(devices.first { $0.name == "Far PC" }?.localPairing, false)
        XCTAssertEqual(devices.first { $0.name == "Near PC" }?.localPairing, true, "the same-computer rule survives")
        XCTAssertEqual(paired.value.map(\.1), [false, true], "the callback says which one paired on this computer")
        let reread = RemoteStore(database: service.store.database).devices()
        XCTAssertTrue(reread.allSatisfy { $0.has(RemoteScope.desktop) })
    }

    func testAMacWithAValidCodeStillWaitsForAllow() throws {
        let service = try service()
        let requests = Box<[RemotePairingRequest]>([]), paired = Box<Int>(0)
        service.onPairingRequest = { requests.value.append($0) }
        service.onDevicePaired = { _, _ in paired.value += 1 }
        let accepted = try accepted(pair(service, kind: "mac", name: "Studio"))
        XCTAssertEqual(service.poll(id: accepted.pairingID, secret: accepted.secret), .pending)
        XCTAssertEqual(requests.value.count, 1)
        XCTAssertTrue(service.devices.isEmpty)
        service.decide(accepted.pairingID, allow: true)
        guard case .allowed = service.poll(id: accepted.pairingID, secret: accepted.secret) else { return XCTFail("Allow lets it in") }
        XCTAssertEqual(service.devices.first?.scopes, [])
        XCTAssertEqual(paired.value, 0, "the paired notice is for a code admission only")
    }

    func testARequestWithoutACodeStillWaitsForAllowAndAnAllowedPhoneHoldsNoScope() throws {
        let service = try service()
        let requests = Box<[RemotePairingRequest]>([])
        service.onPairingRequest = { requests.value.append($0) }
        let nonce = PairingComparison.nonce()
        guard case .accepted(let ask) = service.askPairing(deviceName: "Ana", nodeID: nil, nonceCommit: PairingComparison.commit(nonce), shortCode: nil) else { return XCTFail("accepted") }
        XCTAssertEqual(service.poll(id: ask.pairingID, secret: ask.secret), .pending)
        XCTAssertEqual(service.revealPairing(id: ask.pairingID, secret: ask.secret, nonce: nonce), .revealed)
        XCTAssertEqual(requests.value.count, 1)
        XCTAssertTrue(service.devices.isEmpty)
        service.decide(ask.pairingID, allow: true)
        guard case .allowed = service.poll(id: ask.pairingID, secret: ask.secret) else { return XCTFail("allowed") }
        XCTAssertEqual(service.devices.first?.scopes, [])
    }

    func testAPhoneThatClaimsToBeADesktopAppWithAValidCodeGetsFullControl() throws {
        let service = try service()
        let accepted = try accepted(pair(service, kind: "windows", name: "Actually a phone"))
        guard case .allowed = service.poll(id: accepted.pairingID, secret: accepted.secret) else { return XCTFail("allowed") }
        XCTAssertTrue(RemoteDesktopHost.isLocalDesktop(service.devices.first, local: false), "the kind is self-declared, so the code is the whole check")
    }

    // MARK: The code

    func testACodeIs128RandomBitsAndNoTwoAreEqual() throws {
        let service = try service()
        let codes = (0..<20).map { _ in service.newPairingCode().code }
        XCTAssertEqual(Set(codes).count, 20)
        for code in codes {
            var base64 = code.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            while base64.count % 4 != 0 { base64 += "=" }
            XCTAssertEqual(Data(base64Encoded: base64)?.count, 16, code)
        }
        XCTAssertEqual(RemoteService.codeLifetime, 300)
        XCTAssertEqual(RemoteService.maxWrongCodes, 5)
        XCTAssertEqual(RemoteService.pairAttemptsPerMinute, 5)
    }

    func testAWrongCodeIsRefusedAndAddsNoDevice() throws {
        let service = try service()
        _ = service.newPairingCode()
        XCTAssertEqual(pair(service, code: "not-the-code"), .unauthorized)
        XCTAssertTrue(service.devices.isEmpty)
    }

    func testAUsedCodeIsRefusedAndAddsNoSecondDevice() throws {
        let service = try service()
        let code = service.newPairingCode().code
        _ = try accepted(pair(service, code: code))
        XCTAssertEqual(pair(service, name: "Second", code: code), .unauthorized)
        XCTAssertEqual(service.devices.count, 1)
    }

    func testACodeOlderThanFiveMinutesIsRefusedAndAddsNoDevice() throws {
        let service = try service()
        let code = service.newPairingCode().code
        clock = clock.addingTimeInterval(RemoteService.codeLifetime + 1)
        XCTAssertEqual(pair(service, code: code), .unauthorized)
        XCTAssertTrue(service.devices.isEmpty)
    }

    func testAFiveMinuteOldCodeStillWorksJustBeforeTheLimit() throws {
        let service = try service()
        let code = service.newPairingCode().code
        clock = clock.addingTimeInterval(RemoteService.codeLifetime - 1)
        _ = try accepted(pair(service, code: code))
        XCTAssertEqual(service.devices.count, 1)
    }

    func testFiveWrongCodesCloseAValidCodeAndASixthAttemptInAMinuteIsLimited() throws {
        let service = try service()
        let closed = Box<Int>(0)
        service.onPairingClosed = { closed.value += 1 }
        let valid = service.newPairingCode().code
        for attempt in 0..<5 { XCTAssertEqual(pair(service, code: "wrong-\(attempt)"), .unauthorized) }
        XCTAssertEqual(closed.value, 1)
        XCTAssertEqual(pair(service, code: valid), .limited(retryAfter: 60), "a sixth attempt within a minute")
        clock = clock.addingTimeInterval(61)
        XCTAssertEqual(pair(service, code: valid), .unauthorized, "the code that was valid stopped working")
        XCTAssertTrue(service.devices.isEmpty)
    }

    // MARK: Taking Full control back

    func testTakingFullControlBackAlsoClearsScreenAndControlAndStopsWhatTheDeviceStarted() throws {
        let service = try service()
        let revoked = Box<[String]>([])
        service.onControlRevoked = { revoked.value.append($0) }
        let accepted = try accepted(pair(service, kind: "windows"))
        guard case .allowed(_, let id, _, _) = service.poll(id: accepted.pairingID, secret: accepted.secret) else { return XCTFail("allowed") }
        XCTAssertTrue(service.setScreenAccess(id, granted: true))
        XCTAssertTrue(service.store.setScope(RemoteScope.control, granted: true, device: id))
        XCTAssertTrue(service.setFullControlAccess(id, granted: false))
        XCTAssertEqual(service.devices.first?.scopes, [])
        XCTAssertEqual(revoked.value, [id])
        XCTAssertTrue(service.setFullControlAccess(id, granted: true))
        XCTAssertEqual(service.devices.first?.scopes, [RemoteScope.desktop])
        XCTAssertEqual(revoked.value, [id], "granting stops nothing")
    }

    func testRemovingADeviceMakesItsTokenFail() throws {
        let service = try service()
        let accepted = try accepted(pair(service, kind: "windows"))
        guard case .allowed(let token, let id, _, _) = service.poll(id: accepted.pairingID, secret: accepted.secret) else { return XCTFail("allowed") }
        XCTAssertTrue(service.revoke(id))
        XCTAssertEqual(service.authenticate(authorization: "Bearer \(token)", origin: nil), .unauthorized)
    }

    // MARK: Devices paired before this rule

    func testDevicesPairedByAnOlderBuildKeepExactlyWhatTheyHad() throws {
        let service = try service()
        func row(_ name: String, _ kind: SyncPeerKind, _ scopes: Set<String>, local: Bool = false) throws -> (IronPetCore.RemoteDevice, String) {
            let token = "ipt_" + RemoteHash.random(32)
            let device = IronPetCore.RemoteDevice(id: UUID().uuidString.lowercased(), name: name, created: clock, lastSeen: nil, origin: nil, publicKey: nil, scopes: scopes, nodeID: nil, kind: kind, localPairing: local)
            try service.store.add(device, tokenHash: RemoteHash.hex(token))
            return (device, token)
        }
        let bare = try row("Old PC", .windows, [])
        let screenOnly = try row("Screen PC", .windows, [RemoteScope.screen])
        let phone = try row("Old phone", .phone, [RemoteScope.screen, RemoteScope.control])
        let owner = try row("Owner PC", .windows, [], local: true)
        for (device, token) in [bare, screenOnly, phone, owner] {
            guard case .device(let found) = service.authenticate(authorization: "Bearer \(token)", origin: nil) else { return XCTFail("\(device.name) still has its token") }
            XCTAssertEqual(found.scopes, device.scopes, device.name)
        }
        XCTAssertFalse(RemoteDesktopHost.isLocalDesktop(service.devices.first { $0.name == "Old PC" }, local: false), "a desktop app without the scope stays a stranger")
        XCTAssertFalse(RemoteDesktopHost.isLocalDesktop(service.devices.first { $0.name == "Screen PC" }, local: false))
        XCTAssertFalse(RemoteDesktopHost.isLocalDesktop(service.devices.first { $0.name == "Old phone" }, local: false))
        XCTAssertTrue(RemoteDesktopHost.isLocalDesktop(service.devices.first { $0.name == "Owner PC" }, local: true), "the owner's desktop app on this computer still counts")
        XCTAssertFalse(RemoteDesktopHost.isLocalDesktop(service.devices.first { $0.name == "Owner PC" }, local: false))
    }
}
