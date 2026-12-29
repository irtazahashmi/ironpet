import XCTest
@testable import IronPetCore

/// What `claude auth login --claudeai` prints is read for the one address a desktop app on another computer can use. Only an address
/// whose return is a loopback address is relayed. The outputs here are made up.
final class ClaudeSignInAddressTests: XCTestCase {
    private func address(_ query: String) -> String { "https://claude.example.test/oauth/authorize?client_id=c1&\(query)&state=s1" }

    func testALoopbackReturnGivesTheAddressThePortAndThePath() {
        let url = address("redirect_uri=http%3A%2F%2Flocalhost%3A54321%2Fcallback")
        let output = "\u{1B}[2mOpening browser to sign in\u{2026}\u{1B}[0m\nIf the browser did not open, visit: \(url)\nWaiting\n"
        XCTAssertEqual(ClaudeAuth.signInAddress(in: output), .relayable(url: URL(string: url)!, port: 54321, path: "/callback"))
        let numeric = address("redirect_uri=http%3A%2F%2F127.0.0.1%3A4000%2Fcb")
        XCTAssertEqual(ClaudeAuth.signInAddress(in: numeric), .relayable(url: URL(string: numeric)!, port: 4000, path: "/cb"))
    }

    func testAnythingElseIsNotRelayableAndNothingYetIsNil() {
        XCTAssertNil(ClaudeAuth.signInAddress(in: ""))
        XCTAssertNil(ClaudeAuth.signInAddress(in: "Opening browser to sign in...\nPaste code here if prompted >"))
        XCTAssertNil(ClaudeAuth.signInAddress(in: "see https://claude.example.test/docs for help"), "an address with no return is not a sign-in address")
        for query in ["redirect_uri=https%3A%2F%2Fplatform.example.test%2Foauth%2Fcode%2Fcallback", "redirect_uri=http%3A%2F%2Fexample.com%3A4000%2Fcallback",
                      "redirect_uri=http%3A%2F%2Flocalhost%2Fcallback", "redirect_uri=http%3A%2F%2Flocalhost%3A80%2Fcallback"] {
            guard case .notRelayable(let reason)? = ClaudeAuth.signInAddress(in: address(query)) else { return XCTFail(query) }
            XCTAssertFalse(reason.contains("example"), "a reason holds no address: \(reason)")
        }
    }

    func testATerminalEscapeAfterTheAddressIsNotPartOfIt() {
        let url = address("redirect_uri=http%3A%2F%2Flocalhost%3A54321%2Fcallback")
        let output = "\u{1B}]8;;\(url)\u{1B}\\\(url)\u{1B}]8;;\u{1B}\\\n"
        XCTAssertEqual(ClaudeAuth.signInAddress(in: output), .relayable(url: URL(string: url)!, port: 54321, path: "/callback"))
    }
}
