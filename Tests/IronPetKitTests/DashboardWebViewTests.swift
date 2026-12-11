#if canImport(AppKit) && canImport(WebKit)
import AppKit
import WebKit
import XCTest
@testable import IronPetKit

/// The `web` node in a real `WKWebView`, built the way the dashboard builds it: the same configuration and the same delegate.
@MainActor
final class DashboardWebViewTests: XCTestCase {
    private func make() -> (WKWebView, DashboardWebCoordinator) {
        let webView = DashboardWebCoordinator.makeWebView()
        let coordinator = DashboardWebCoordinator()
        webView.navigationDelegate = coordinator
        webView.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        return (webView, coordinator)
    }

    private func document(_ html: String) -> String { DashboardWeb.document(html: html, dark: false, fontSize: 13) }

    /// Loads a document and waits until the first height arrives.
    private func loadAndMeasure(_ html: String, in webView: WKWebView, _ coordinator: DashboardWebCoordinator) async -> CGFloat {
        await withCheckedContinuation { continuation in
            var done = false
            coordinator.onHeight = { height in
                if !done { done = true; continuation.resume(returning: height) }
            }
            coordinator.load(document(html), in: webView)
        }
    }

    private func eval(_ script: String, in webView: WKWebView) async -> Any? {
        await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(script) { value, _ in continuation.resume(returning: value) }
        }
    }

    /// Polls a script until it returns a non-nil value, up to five seconds.
    private func poll(_ script: String, in webView: WKWebView) async -> Any? {
        for _ in 0..<50 {
            if let value = await eval(script, in: webView), !(value is NSNull) { return value }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    func testAnImageFromTheNetworkNeverLoads() async {
        let (webView, coordinator) = make()
        _ = await loadAndMeasure(#"<img id="i" src="https://example.com/x.png" onerror="window.__img='error'" onload="window.__img='loaded'">"#, in: webView, coordinator)
        let result = await poll("window.__img", in: webView) as? String
        XCTAssertEqual(result, "error")
        let width = await eval("document.getElementById('i').naturalWidth", in: webView) as? Int
        XCTAssertEqual(width, 0)
    }

    func testFetchIsRejected() async {
        let (webView, coordinator) = make()
        _ = await loadAndMeasure("<script>fetch('https://example.com/').then(() => { window.__fetch = 'resolved' }, () => { window.__fetch = 'rejected' })</script>", in: webView, coordinator)
        let result = await poll("window.__fetch", in: webView) as? String
        XCTAssertEqual(result, "rejected")
    }

    func testADataImageStillLoads() async {
        let (webView, coordinator) = make()
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/q842iQAAAABJRU5ErkJggg=="
        _ = await loadAndMeasure(#"<img id="i" src="data:image/png;base64,\#(png)" onload="window.__img='loaded'" onerror="window.__img='error'">"#, in: webView, coordinator)
        let result = await poll("window.__img", in: webView) as? String
        XCTAssertEqual(result, "loaded")
    }

    func testMeasuredHeightFeedsTheCapAndAnExplicitHeightOverridesIt() async {
        let (webView, coordinator) = make()
        let tall = await loadAndMeasure(#"<div style="height:3000px"></div>"#, in: webView, coordinator)
        XCTAssertGreaterThanOrEqual(tall, 3000)
        XCTAssertEqual(DashboardWeb.height(measured: tall, explicit: nil), 600)
        XCTAssertEqual(DashboardWeb.height(measured: tall, explicit: 900), 900)

        let (shortView, shortCoordinator) = make()
        let short = await loadAndMeasure(#"<div style="height:50px"></div>"#, in: shortView, shortCoordinator)
        XCTAssertEqual(short, 50, accuracy: 1)
        XCTAssertEqual(DashboardWeb.height(measured: short, explicit: nil), 50, accuracy: 1)
    }

    func testTheSameDocumentDoesNotReloadAndADifferentOneDoes() async {
        let (webView, coordinator) = make()
        _ = await loadAndMeasure("<p>one</p>", in: webView, coordinator)
        _ = await eval("window.__mark = 1", in: webView)

        coordinator.load(document("<p>one</p>"), in: webView)
        try? await Task.sleep(for: .milliseconds(500))
        let kept = await eval("window.__mark", in: webView) as? Int
        XCTAssertEqual(kept, 1, "the same string reloaded the page")

        let reloaded = await loadAndMeasure("<p>two</p>", in: webView, coordinator)
        XCTAssertGreaterThan(reloaded, 0)
        let mark = await eval("typeof window.__mark", in: webView) as? String
        XCTAssertEqual(mark, "undefined", "a different string did not reload the page")
    }
}
#endif
