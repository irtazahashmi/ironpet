import XCTest
@testable import IronPetKit

final class TailnetHostTests: XCTestCase {
    func testMagicDNSNamesMatch() {
        for host in ["mac.tail1234.ts.net", "MAC.TAIL1234.TS.NET.", "ts.net"] {
            XCTAssertTrue(TailnetHost.contains(host), host)
        }
    }

    func testTailscaleIPv4RangeMatches() {
        for host in ["100.101.102.103", "100.64.0.0", "100.127.255.255"] {
            XCTAssertTrue(TailnetHost.contains(host), host)
        }
    }

    func testOtherHostsDoNotMatch() {
        for host in ["100.63.0.1", "100.128.0.1", "100.64.0.256", "100.64.0", "100.64.0.1.2", "notts.net", "ts.net.evil.com",
                     "mymac.local", "127.0.0.1", "::1", "fd7a:115c:a1e0::1", ""] {
            XCTAssertFalse(TailnetHost.contains(host), host)
        }
    }
}
