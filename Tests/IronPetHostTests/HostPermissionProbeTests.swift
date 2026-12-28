import XCTest
import IronPetCore
@testable import IronPetHostKit

final class HostPermissionProbeTests: XCTestCase {
    private func probe(_ disk: ServerPermissionState) -> HostServerPermissionProbe {
        var probe = HostServerPermissionProbe()
        probe.fullDiskAccess = { disk }
        return probe
    }

    func testFullDiskAccessGrantsTheThreeFolders() {
        let granted = probe(.granted)
        XCTAssertEqual(ServerPermission.allCases.map { granted.state(of: $0) }, [.granted, .granted, .granted, .granted])
    }

    func testWithoutFullDiskAccessTheFoldersAreUnknownAndNeverAsked() {
        let denied = probe(.denied)
        XCTAssertEqual(ServerPermission.allCases.map { denied.state(of: $0) }, [.denied, .unknown, .unknown, .unknown])
    }
}
