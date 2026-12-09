import SwiftUI
import WebKit

/// How the phone loads an HTML file from the Mac. The page is untrusted, so scripts are off and every load that needs the network is refused:
/// a content rule list blocks http and https requests, and the navigation policy allows only the page itself.
enum HTMLPreviewPolicy {
    /// Blocks every http, https, ftp and websocket load, such as a remote image, a stylesheet or a font.
    /// WebKit's rule syntax has no alternation, so each scheme is its own rule.
    static let blockRules = "[" + ["https?", "ftp", "wss?"].map { #"{"trigger":{"url-filter":"^\#($0)://"},"action":{"type":"block"}}"# }.joined(separator: ",") + "]"

    /// True for the one navigation the preview allows: the page's own load. A tapped link, a form or a redirect is refused.
    static func allowsNavigation(type: WKNavigationType, url: URL?) -> Bool {
        type == .other && (url == nil || url?.scheme == "about" || url?.scheme == "data")
    }

    /// The configuration of the web view: JavaScript off and the block rules attached.
    static func configuration(rules: WKContentRuleList?) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.websiteDataStore = .nonPersistent()
        if let rules { configuration.userContentController.add(rules) }
        return configuration
    }
}

/// The rendered page of an HTML file, with no scripts and no network. Relative images and stylesheets do not load, because the page has no folder.
struct HTMLPreview: UIViewRepresentable {
    let html: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let view = WKWebView(frame: .zero, configuration: HTMLPreviewPolicy.configuration(rules: nil))
        view.navigationDelegate = context.coordinator
        view.isOpaque = false
        // The page loads only once the block rules are compiled, so no request leaves before they apply.
        let html = html
        Task { @MainActor in
            let rules = try? await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "ironpet-html-preview", encodedContentRuleList: HTMLPreviewPolicy.blockRules)
            // Without the block rules nothing is loaded, so a failed compile never lets the page reach the network.
            guard let rules else {
                view.loadHTMLString("<p style=\"font-family:-apple-system\">The page could not be shown safely. Use Source to read the file.</p>", baseURL: nil)
                return
            }
            view.configuration.userContentController.add(rules)
            view.loadHTMLString(html, baseURL: nil)
        }
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            decisionHandler(HTMLPreviewPolicy.allowsNavigation(type: action.navigationType, url: action.request.url) ? .allow : .cancel)
        }
    }
}
