import XCTest
import IronPetKit
@testable import IronPet
@testable import IronPetCore

/// The automation log window names the Mac that ran a synced line (#751).
@MainActor
final class AutomationLogRanOnTests: XCTestCase {
    private func entry(node: String?) -> AutomationLogEntry {
        AutomationLogEntry(id: 1, automation: "watch-ci", date: Date(), duration: 1, outcome: "ok", summary: "Polled", detail: "", node: node)
    }

    func testALineFromAnotherMacReadsRanOnItsName() async {
        let model = AutomationLogModel()
        model.devices = {
            SessionDevices(thisNode: "node-a", thisName: "MacBook Pro", devices: [], peers: [], tokens: [],
                           named: [SyncedDevice(node: "node-b", name: "Studio Mac", kind: .mac)], now: Date())
        }
        XCTAssertEqual(model.ranOn(entry(node: "node-b")), "Ran on Studio Mac")
        XCTAssertEqual(model.ranOn(entry(node: "node-z")), "Ran on Another device")
        XCTAssertNil(model.ranOn(entry(node: "node-a")), "this Mac's own node")
        XCTAssertNil(model.ranOn(entry(node: nil)), "a line this Mac wrote before sync")
    }
}
