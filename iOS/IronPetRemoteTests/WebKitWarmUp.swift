import UIKit
import WebKit

/// Starts WebKit's helper processes once per test run and waits until they answer, so a web view test measures only the app's own work.
///
/// A cold CI runner took 11.6 s to launch the GPU process and 51.8 s to launch the first web content process, which is longer than the
/// 6 s height poll in `DashboardWebTests` and the 10 s load wait in `HTMLPreviewTests`. This waits for the page to load and a script to
/// answer. The limit is 120 s, more than twice the slowest start seen, and it exists only so that a WebKit that never starts fails the
/// test with a message instead of hanging the CI job.
@MainActor
enum WebKitWarmUp {
    static let limit: Duration = .seconds(120)

    struct DidNotStart: Error, CustomStringConvertible {
        var description: String { "WebKit did not start within 120 s" }
    }

    private static var warming: Task<Void, Never>?
    private static var failed = false
    private static var delegates: [Loader] = []
    private static var windows: [UIWindow] = []

    static func ready() async throws {
        if failed { throw DidNotStart() }
        let warm = warming ?? Task { await warmUp() }
        warming = warm
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var finished = false
            let finish: @MainActor (Result<Void, Error>) -> Void = { result in
                guard !finished else { return }
                finished = true
                continuation.resume(with: result)
            }
            let timer = Task { @MainActor in
                try? await Task.sleep(for: limit)
                guard !Task.isCancelled, !finished else { return }
                failed = true
                finish(.failure(DidNotStart()))
            }
            Task { @MainActor in
                await warm.value
                timer.cancel()
                finish(.success(()))
            }
        }
    }

    /// Two web views at once, because the dashboard tests host a reference view next to the one they measure.
    private static func warmUp() async {
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<2 { group.addTask { @MainActor in await loadOne() } }
        }
    }

    private static func loadOne() async {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 100, height: 100), configuration: configuration)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        window.addSubview(view)
        window.isHidden = false
        windows.append(window)
        let loader = Loader()
        delegates.append(loader)
        view.navigationDelegate = loader
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            loader.done = { continuation.resume() }
            view.loadHTMLString("<html><body>warm</body></html>", baseURL: nil)
        }
        _ = try? await view.evaluateJavaScript("1")
    }

    private final class Loader: NSObject, WKNavigationDelegate {
        var done: (() -> Void)?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish() }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish() }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish() }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish() }
        private func finish() { done?(); done = nil }
    }
}
