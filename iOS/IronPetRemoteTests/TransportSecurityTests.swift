import XCTest

/// The phone pairs over Tailscale with the Mac's self-signed certificate, which needs these App Transport Security exceptions (#1186).
final class TransportSecurityTests: XCTestCase {
    private func ats() throws -> [String: Any] {
        XCTAssertEqual(Bundle.main.bundleIdentifier, "dev.ironpet.app", "the tests run in the wrong host, so Info.plist is not the app's")
        return try XCTUnwrap(Bundle.main.infoDictionary?["NSAppTransportSecurity"] as? [String: Any])
    }

    func testTheAppAllowsLocalNetworking() throws {
        XCTAssertEqual(try ats()["NSAllowsLocalNetworking"] as? Bool, true)
    }

    func testTheAppAcceptsTheMacsCertificateOnMagicDNSNames() throws {
        let domains = try XCTUnwrap(try ats()["NSExceptionDomains"] as? [String: [String: Any]])
        let tsNet = try XCTUnwrap(domains["ts.net"])
        XCTAssertEqual(tsNet["NSIncludesSubdomains"] as? Bool, true)
        XCTAssertEqual(tsNet["NSExceptionAllowsInsecureHTTPLoads"] as? Bool, true)
    }

    func testTheAppAcceptsTheMacsCertificateOnTailscaleAddresses() throws {
        let domains = try XCTUnwrap(try ats()["NSExceptionDomains"] as? [String: [String: Any]])
        XCTAssertEqual(try XCTUnwrap(domains["100.64.0.0/10"])["NSExceptionAllowsInsecureHTTPLoads"] as? Bool, true)
    }
}
