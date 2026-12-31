#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import XCTest
@testable import IronPet
@testable import IronPetCore
@testable import IronPetKit
import IronPetMacServer

/// The Meetings state counts the voices that came from another computer, "Copy voice key" and "Enter voice key" go through desktop-only
/// routes, and a phone gets none of them (item 4 of #1377).
@MainActor
final class RemoteVoiceKeyTests: XCTestCase {
    private func embedding(_ axis: Int) -> [Float] {
        var vector = [Float](repeating: 0, count: 256)
        vector[axis] = 1
        return vector
    }

    private func text(_ key: SymmetricKey) -> String { key.withUnsafeBytes { Data($0).base64EncodedString() } }

    private func rig(desktop: Bool = true) -> (host: RemoteDesktopHost, old: SymmetricKey, current: SymmetricKey) {
        let db = APITestSupport.memoryDatabase()
        let old = SymmetricKey(size: .bits256), current = SymmetricKey(size: .bits256)
        VoiceStore(database: db, key: { old }).enroll(name: "Ana", embedding: embedding(0), seconds: 30)
        let controller = MeetingController()
        controller.voiceStore = VoiceStore(database: db, key: { current })
        let api = APITestSupport.makeAPI(database: db, meeting: controller)
        return (RemoteDesktopHost(api: api, desktop: desktop, sameMachine: true), old, current)
    }

    func testTheStateCountsUnreadableVoicesAndTheKeyRoutesOpenThem() throws {
        let (host, old, current) = rig()
        let before = try host.meetingSettingsState()
        XCTAssertEqual(before["unreadable_voices"] as? Int, 1)
        XCTAssertEqual((before["voices"] as? [Any])?.count, 0)
        XCTAssertEqual(before["has_voice_file"] as? Bool, true)
        XCTAssertEqual(try host.meetingVoiceKey()["key"] as? String, text(current))
        XCTAssertThrowsError(try host.meetingEnterVoiceKey(["key": text(SymmetricKey(size: .bits256))])) { XCTAssertEqual(($0 as? RemoteFailure)?.status, 400) }
        XCTAssertThrowsError(try host.meetingEnterVoiceKey(["key": "no"])) { XCTAssertEqual(($0 as? RemoteFailure)?.status, 400) }
        XCTAssertThrowsError(try host.meetingEnterVoiceKey([:])) { XCTAssertEqual(($0 as? RemoteFailure)?.status, 400) }
        let after = try host.meetingEnterVoiceKey(["key": text(old)])
        XCTAssertEqual(after["unreadable_voices"] as? Int, 0)
        XCTAssertEqual((after["voices"] as? [[String: Any]])?.first?["name"] as? String, "Ana")
        XCTAssertEqual((after["result"] as? [String: Int])?["opened"], 1)
    }

    func testAPhoneGetsNeitherRoute() throws {
        let (host, old, _) = rig(desktop: false)
        XCTAssertThrowsError(try host.meetingVoiceKey()) { XCTAssertEqual(($0 as? RemoteFailure)?.status, 403) }
        XCTAssertThrowsError(try host.meetingEnterVoiceKey(["key": text(old)])) { XCTAssertEqual(($0 as? RemoteFailure)?.status, 403) }
    }
}
