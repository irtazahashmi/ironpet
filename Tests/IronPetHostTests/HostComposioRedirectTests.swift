import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import IronPetHostKit

/// The loopback listener of the host's Composio browser sign-in.
final class HostComposioRedirectTests: XCTestCase {
    private func get(_ address: String) async throws -> (String, Int) {
        let (data, response) = try await URLSession.shared.data(from: try XCTUnwrap(URL(string: address)))
        return (String(decoding: data, as: UTF8.self), (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    func testTheRedirectIsHandedToTheSignInAndTheTabGetsAClosePage() async throws {
        let listener = HostComposioRedirect()
        let address = try await listener.start()
        XCTAssertTrue(address.hasPrefix("http://127.0.0.1:"))
        XCTAssertTrue(address.hasSuffix("/callback"))
        async let url = listener.result()
        let (page, status) = try await get(address + "?code=abc&state=xyz")
        XCTAssertEqual(status, 200)
        XCTAssertTrue(page.contains("You can close this tab"))
        let back = try await url
        XCTAssertEqual(back.path, "/callback")
        XCTAssertEqual(URLComponents(url: back, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "code" }?.value, "abc")
        XCTAssertEqual(back.host, "127.0.0.1")
    }

    func testAnotherPathIsRefusedAndTheSignInStillWaits() async throws {
        let listener = HostComposioRedirect()
        let address = try await listener.start()
        let base = address.replacingOccurrences(of: "/callback", with: "")
        let (_, status) = try await get(base + "/other")
        XCTAssertEqual(status, 404)
        async let url = listener.result()
        _ = try await get(address + "?code=late&state=s")
        let back = try await url
        XCTAssertEqual(URLComponents(url: back, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "code" }?.value, "late")
    }

    func testAnUnansweredSignInEndsWithTheTimeoutText() async throws {
        let listener = HostComposioRedirect(timeout: 1)
        _ = try await listener.start()
        do {
            _ = try await listener.result()
            XCTFail("no redirect came")
        } catch {
            XCTAssertEqual(error.localizedDescription, "The Composio sign-in was not finished in time.")
        }
    }
}
