import WebKit
import XCTest
@testable import IronPetRemote

/// An HTML file from the Mac is untrusted: no script runs and no request leaves the phone.
@MainActor
final class HTMLPreviewTests: XCTestCase {
    func testConfigurationTurnsJavaScriptOff() {
        let configuration = HTMLPreviewPolicy.configuration(rules: nil)
        XCTAssertFalse(configuration.defaultWebpagePreferences.allowsContentJavaScript)
        XCTAssertFalse(configuration.websiteDataStore.isPersistent)
    }

    func testBlockRulesCompileAndNameTheNetworkSchemes() async throws {
        let rules = try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "test-html-rules", encodedContentRuleList: HTMLPreviewPolicy.blockRules)
        XCTAssertNotNil(rules)
        for scheme in ["https?", "ftp", "wss?"] { XCTAssertTrue(HTMLPreviewPolicy.blockRules.contains(scheme)) }
    }

    func testOnlyThePagesOwnLoadIsAllowed() {
        XCTAssertTrue(HTMLPreviewPolicy.allowsNavigation(type: .other, url: URL(string: "about:blank")))
        XCTAssertFalse(HTMLPreviewPolicy.allowsNavigation(type: .linkActivated, url: URL(string: "https://example.com")))
        XCTAssertFalse(HTMLPreviewPolicy.allowsNavigation(type: .other, url: URL(string: "https://example.com/redirect")))
        XCTAssertFalse(HTMLPreviewPolicy.allowsNavigation(type: .formSubmitted, url: nil))
    }

    func testAScriptInThePageDoesNotRun() async throws {
        try await WebKitWarmUp.ready()
        let view = WKWebView(frame: .zero, configuration: HTMLPreviewPolicy.configuration(rules: nil))
        let loaded = expectation(description: "loaded")
        let delegate = LoadDelegate { loaded.fulfill() }
        view.navigationDelegate = delegate
        view.loadHTMLString("<html><body><script>document.title = 'ran'</script><img src=\"https://example.invalid/a.png\"></body></html>", baseURL: nil)
        await fulfillment(of: [loaded], timeout: 10)
        let title = try await view.evaluateJavaScript("document.title") as? String
        XCTAssertEqual(title, "")
    }

    private final class LoadDelegate: NSObject, WKNavigationDelegate {
        let done: () -> Void
        init(done: @escaping () -> Void) { self.done = done }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done() }
    }
}
