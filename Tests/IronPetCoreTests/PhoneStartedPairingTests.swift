import XCTest
import IronPetKit
@testable import IronPetCore

/// Pairing that starts on the phone (issue 704): the ask request, the six digits, the fallback code and what the Mac refuses.
final class PhoneStartedPairingTests: XCTestCase {
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private let nonce = String(repeating: "ab", count: 16)

    private func service(requests: Box<[RemotePairingRequest]> = Box([])) throws -> RemoteService {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        let service = RemoteService(store: RemoteStore(database: database), identity: RemoteIdentity(storage: MemoryKeyStorage()), now: { [unowned self] in clock })
        service.onPairingRequest = { request in requests.value.append(request) }
        return service
    }

    final class Box<T>: @unchecked Sendable {
        var value: T
        init(_ value: T) { self.value = value }
    }

    private func accepted(_ result: RemoteAskResult, file: StaticString = #filePath, line: UInt = #line) throws -> RemoteAskAccepted {
        guard case .accepted(let accepted) = result else {
            XCTFail("not accepted: \(result)", file: file, line: line)
            throw CancellationError()
        }
        return accepted
    }

    /// What the phone does: commit, take the Mac's nonce, then reveal. Returns the digits the phone shows.
    private func ask(_ service: RemoteService, name: String = "Ana's iPhone", code: String? = nil, nonce: String? = nil) throws -> (accepted: RemoteAskAccepted, nonce: String, phoneDigits: String) {
        let nonce = nonce ?? PairingComparison.nonce()
        let accepted = try accepted(service.askPairing(deviceName: name, nodeID: nil, nonceCommit: PairingComparison.commit(nonce), shortCode: code))
        let digits = PairingComparison.code(fingerprint: service.identity.fingerprint, phoneNonce: nonce, macNonce: accepted.macNonce)
        return (accepted, nonce, digits)
    }

    func testTheBubbleShowsAfterTheRevealWithDigitsThePhoneComputes() throws {
        let seen = Box<[RemotePairingRequest]>([])
        let service = try service(requests: seen)
        let started = try ask(service)
        XCTAssertTrue(seen.value.isEmpty, "no bubble before the phone reveals its nonce")
        XCTAssertEqual(service.revealPairing(id: started.accepted.pairingID, secret: started.accepted.secret, nonce: started.nonce), .revealed)
        XCTAssertEqual(seen.value.count, 1)
        XCTAssertEqual(seen.value.first?.comparison, started.phoneDigits, "the Mac shows the digits the phone derives from the certificate it saw")
        XCTAssertEqual(started.phoneDigits.count, 6)
    }

    func testAnotherNonceThanTheCommittedOneEndsTheRequest() throws {
        let seen = Box<[RemotePairingRequest]>([])
        let service = try service(requests: seen)
        let started = try ask(service)
        let other = PairingComparison.nonce()
        guard case .invalid = service.revealPairing(id: started.accepted.pairingID, secret: started.accepted.secret, nonce: other) else { return XCTFail("a nonce that was not committed is refused") }
        XCTAssertTrue(seen.value.isEmpty)
        XCTAssertEqual(service.poll(id: started.accepted.pairingID, secret: started.accepted.secret), .unauthorized, "the request is gone, so no second try")
    }

    func testARevealNeedsTheSecretAndWorksOnce() throws {
        let service = try service()
        let started = try ask(service)
        XCTAssertEqual(service.revealPairing(id: started.accepted.pairingID, secret: "wrong", nonce: started.nonce), .unauthorized)
        XCTAssertEqual(service.revealPairing(id: started.accepted.pairingID, secret: started.accepted.secret, nonce: started.nonce), .revealed)
        guard case .invalid = service.revealPairing(id: started.accepted.pairingID, secret: started.accepted.secret, nonce: started.nonce) else { return XCTFail("a second reveal is refused") }
    }

    func testARelayCannotChooseItsNonceAfterSeeingTheMacs() throws {
        // The relay talks to the Mac with a nonce of its own, committed before it sees the Mac's. It must then give the phone a Mac nonce
        // before the phone reveals, so the phone's digits depend on a value the relay did not know when it chose.
        let service = try service()
        let relayNonce = PairingComparison.nonce()
        let toMac = try accepted(service.askPairing(deviceName: "Ana's iPhone", nodeID: nil, nonceCommit: PairingComparison.commit(relayNonce), shortCode: nil))
        let macDigits = PairingComparison.code(fingerprint: service.identity.fingerprint, phoneNonce: relayNonce, macNonce: toMac.macNonce)
        let relayFingerprint = String(repeating: "d", count: 64)
        var matches = 0
        for _ in 0..<2000 {
            // For each nonce the relay could give the phone before the phone reveals, the phone's own random nonce decides the digits.
            let phoneNonce = PairingComparison.nonce()
            let macNonceForPhone = PairingComparison.nonce()
            if PairingComparison.code(fingerprint: relayFingerprint, phoneNonce: phoneNonce, macNonce: macNonceForPhone) == macDigits { matches += 1 }
        }
        XCTAssertLessThan(matches, 20, "about one in a million per try, so a few thousand guesses almost never match")
    }

    func testDenyHandsOutNothing() throws {
        let service = try service()
        let started = try ask(service)
        _ = service.revealPairing(id: started.accepted.pairingID, secret: started.accepted.secret, nonce: started.nonce)
        service.decide(started.accepted.pairingID, allow: false)
        XCTAssertEqual(service.poll(id: started.accepted.pairingID, secret: started.accepted.secret), .denied)
    }

    func testNoTokenExistsBeforeAllow() throws {
        let service = try service()
        let started = try ask(service)
        XCTAssertEqual(service.poll(id: started.accepted.pairingID, secret: started.accepted.secret), .pending)
        service.decide(started.accepted.pairingID, allow: true)
        XCTAssertEqual(service.poll(id: started.accepted.pairingID, secret: started.accepted.secret), .pending, "Allow before the reveal does nothing")
        _ = service.revealPairing(id: started.accepted.pairingID, secret: started.accepted.secret, nonce: started.nonce)
        service.decide(started.accepted.pairingID, allow: true)
        guard case .allowed(let token, _, _, _) = service.poll(id: started.accepted.pairingID, secret: started.accepted.secret) else { return XCTFail("not allowed") }
        XCTAssertTrue(token.hasPrefix("ipt_"))
        XCTAssertEqual(service.poll(id: started.accepted.pairingID, secret: started.accepted.secret), .gone, "a token is handed out once")
    }

    func testARequestExpiresAfterTwoMinutes() throws {
        let service = try service()
        let started = try ask(service)
        _ = service.revealPairing(id: started.accepted.pairingID, secret: started.accepted.secret, nonce: started.nonce)
        clock = clock.addingTimeInterval(RemoteService.askLifetime + 1)
        XCTAssertEqual(service.poll(id: started.accepted.pairingID, secret: started.accepted.secret), .expired)
        service.decide(started.accepted.pairingID, allow: true)
        XCTAssertEqual(service.poll(id: started.accepted.pairingID, secret: started.accepted.secret), .expired, "Allow after the lifetime does nothing")
    }

    func testAskRequestsAreRateLimited() throws {
        let service = try service()
        for index in 0..<RemoteService.asksPerMinute {
            _ = service.askPairing(deviceName: "Phone \(index)", nodeID: nil, nonceCommit: PairingComparison.commit(nonce), shortCode: ShortPairingCode.generate())
            clock = clock.addingTimeInterval(1)
        }
        XCTAssertEqual(service.askPairing(deviceName: "One more", nodeID: nil, nonceCommit: PairingComparison.commit(nonce), shortCode: ShortPairingCode.generate()), .limited(retryAfter: 60))
        clock = clock.addingTimeInterval(61)
        XCTAssertNotEqual(service.askPairing(deviceName: "Later", nodeID: nil, nonceCommit: PairingComparison.commit(nonce), shortCode: ShortPairingCode.generate()), .limited(retryAfter: 60))
    }

    func testOnlyOneAllowBubbleWaitsAtATime() throws {
        let seen = Box<[RemotePairingRequest]>([])
        let service = try service(requests: seen)
        let first = try ask(service, name: "First")
        _ = service.revealPairing(id: first.accepted.pairingID, secret: first.accepted.secret, nonce: first.nonce)
        XCTAssertEqual(service.askPairing(deviceName: "Second", nodeID: nil, nonceCommit: PairingComparison.commit(nonce), shortCode: nil), .limited(retryAfter: 30))
        XCTAssertEqual(seen.value.count, 1)
    }

    func testBadInputIsRefused() throws {
        let service = try service()
        let commit = PairingComparison.commit(nonce)
        XCTAssertEqual(service.askPairing(deviceName: "  ", nodeID: nil, nonceCommit: commit, shortCode: nil), .invalid("device_name is required"))
        guard case .invalid = service.askPairing(deviceName: "Phone", nodeID: nil, nonceCommit: "short", shortCode: nil) else { return XCTFail("a short commitment is refused") }
        guard case .invalid = service.askPairing(deviceName: "Phone", nodeID: nil, nonceCommit: String(repeating: "z", count: 64), shortCode: nil) else { return XCTFail("a non-hex commitment is refused") }
        guard case .invalid = service.askPairing(deviceName: "Phone", nodeID: "not-a-node", nonceCommit: commit, shortCode: nil) else { return XCTFail("a bad node id is refused") }
        guard case .invalid = service.askPairing(deviceName: "Phone", nodeID: nil, nonceCommit: commit, shortCode: "123") else { return XCTFail("a bad short code is refused") }
    }

    // MARK: The fallback

    func testAFallbackRequestShowsNoAllowUntilRevealedAndTheCodeIsTyped() throws {
        let seen = Box<[RemotePairingRequest]>([])
        let service = try service(requests: seen)
        let code = ShortPairingCode.generate()
        let started = try ask(service, code: code)
        let id = started.accepted.pairingID, secret = started.accepted.secret
        XCTAssertEqual(service.revealPairing(id: id, secret: secret, nonce: started.nonce), .revealed)
        XCTAssertTrue(seen.value.isEmpty, "nobody typed the code, so no bubble")
        service.decide(id, allow: true)
        XCTAssertEqual(service.poll(id: id, secret: secret), .pending, "Allow on a request without a typed code does nothing")

        XCTAssertEqual(service.submitShortCode(ShortPairingCode.display(code).lowercased()), .matched(deviceName: "Ana's iPhone"))
        XCTAssertEqual(seen.value.count, 1)
        XCTAssertEqual(seen.value.first?.comparison, started.phoneDigits)
        service.decide(id, allow: true)
        guard case .allowed = service.poll(id: id, secret: secret) else { return XCTFail("not allowed") }
    }

    func testACodeTypedBeforeTheRevealShowsTheBubbleAfterIt() throws {
        let seen = Box<[RemotePairingRequest]>([])
        let service = try service(requests: seen)
        let code = ShortPairingCode.generate()
        let started = try ask(service, code: code)
        XCTAssertEqual(service.submitShortCode(code), .matched(deviceName: "Ana's iPhone"))
        XCTAssertTrue(seen.value.isEmpty, "the digits do not exist before the reveal")
        _ = service.revealPairing(id: started.accepted.pairingID, secret: started.accepted.secret, nonce: started.nonce)
        XCTAssertEqual(seen.value.count, 1)
    }

    func testAPastedLinkEntersTheCode() throws {
        let service = try service()
        let code = ShortPairingCode.generate()
        _ = try ask(service, code: code)
        let link = ShortPairingCode.link(address: "mac.tailnet.ts.net:47380", code: code)
        XCTAssertEqual(service.submitShortCode(link), .matched(deviceName: "Ana's iPhone"))
    }

    func testAWrongCodeMatchesNothingAndTypingLocksAfterFiveTries() throws {
        let service = try service()
        _ = try ask(service, code: "ABCDEFGH")
        for _ in 0..<RemoteService.shortCodeTriesPerMinute { XCTAssertEqual(service.submitShortCode("ZZZZZZZZ"), .wrong) }
        XCTAssertEqual(service.submitShortCode("ABCDEFGH"), .locked(retryAfter: 60), "the right code is refused while locked")
        clock = clock.addingTimeInterval(61)
        XCTAssertEqual(service.submitShortCode("ABCDEFGH"), .matched(deviceName: "Ana's iPhone"))
    }

    func testAnExpiredFallbackRequestCannotBeCompleted() throws {
        let service = try service()
        let code = ShortPairingCode.generate()
        _ = try ask(service, code: code)
        clock = clock.addingTimeInterval(RemoteService.askLifetime + 1)
        XCTAssertEqual(service.submitShortCode(code), .wrong)
    }
}

final class PairingHelpersTests: XCTestCase {
    func testShortCodesUseAnAlphabetWithoutLookAlikes() {
        for _ in 0..<50 {
            let code = ShortPairingCode.generate()
            XCTAssertEqual(code.count, ShortPairingCode.length)
            XCTAssertFalse(code.contains(where: { "01OI".contains($0) }))
            XCTAssertEqual(ShortPairingCode.normalize(ShortPairingCode.display(code)), code)
        }
        XCTAssertNil(ShortPairingCode.normalize("ABC"))
        XCTAssertNil(ShortPairingCode.normalize("ABCDEFG0"))
    }

    func testTheComparisonDependsOnEveryInput() {
        let base = PairingComparison.code(fingerprint: "a", phoneNonce: "b", macNonce: "c")
        XCTAssertEqual(base, PairingComparison.code(fingerprint: "A", phoneNonce: "b", macNonce: "c"), "the fingerprint's case does not matter")
        XCTAssertNotEqual(base, PairingComparison.code(fingerprint: "x", phoneNonce: "b", macNonce: "c"))
        XCTAssertNotEqual(base, PairingComparison.code(fingerprint: "a", phoneNonce: "x", macNonce: "c"))
        XCTAssertNotEqual(base, PairingComparison.code(fingerprint: "a", phoneNonce: "b", macNonce: "x"))
    }

    func testAddressesAreHttpsWithTheDefaultPort() {
        XCTAssertEqual(MacAddress.baseURL("mac.tailnet.ts.net")?.absoluteString, "https://mac.tailnet.ts.net:47380")
        XCTAssertEqual(MacAddress.baseURL(" 100.64.0.7:5000 ")?.absoluteString, "https://100.64.0.7:5000")
        XCTAssertEqual(MacAddress.baseURL("https://mac.local:47380/x?y=1")?.absoluteString, "https://mac.local:47380")
        XCTAssertNil(MacAddress.baseURL("http://mac.local:47380"), "plain http is refused")
        XCTAssertNil(MacAddress.baseURL(""))
        XCTAssertNil(MacAddress.baseURL("two words"))
    }
}
