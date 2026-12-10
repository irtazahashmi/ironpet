#if canImport(SwiftUI) && canImport(WebKit) && (canImport(AppKit) || canImport(UIKit))
import SwiftUI
import WebKit
#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif

/// A `web` node: the dashboard's HTML in a `WKWebView`, on the Mac and on the iPhone. The page can run its own script and style,
/// loads nothing from the network (`DashboardWeb.contentSecurityPolicy`) and has no way to talk to ironpet, so no script message
/// handler is registered. The web store is not persistent. A link opens in the default browser and the web view never navigates.
/// The card is as tall as the content up to 600 pt, or as tall as the node's `height`.
struct DashboardWebNode: View {
    let node: DashboardNode
    let scale: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @State private var measured: CGFloat?
    @State private var width: CGFloat = 0

    var body: some View {
        let height = DashboardWeb.height(measured: measured, explicit: node.height)
        let document = DashboardWeb.document(html: node.html ?? "", dark: colorScheme == .dark, fontSize: DashboardWeb.fontSize(scale: scale))
        DashboardWebRepresentable(document: document, width: width, scrolls: DashboardWeb.scrolls(measured: measured, cardHeight: height)) { measured = $0 }
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(GeometryReader { proxy in
                Color.clear
                    .onAppear { width = proxy.size.width }
                    .onChange(of: proxy.size.width) { _, new in width = new }
            })
            .accessibilityIdentifier("dashboard-web")
    }
}

/// Owns the web view and what it last loaded. SwiftUI makes a new representable value on each redraw, so the state lives here.
@MainActor
final class DashboardWebCoordinator: NSObject, WKNavigationDelegate {
    var loaded: String?
    var lastWidth: CGFloat = 0
    var onHeight: (CGFloat) -> Void = { _ in }
    private var generation = 0

    func load(_ document: String, in webView: WKWebView) {
        guard DashboardWeb.shouldReload(current: loaded, new: document) else { return }
        loaded = document
        webView.loadHTMLString(document, baseURL: nil)
    }

    /// Reads the content height. A second read follows shortly, for content that settles after the load event, such as a web font.
    func measure(_ webView: WKWebView) {
        generation += 1
        let mine = generation
        read(webView)
        Task { @MainActor [weak self, weak webView] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, let webView, self.generation == mine else { return }
            self.read(webView)
        }
    }

    private func read(_ webView: WKWebView) {
        webView.evaluateJavaScript("Math.ceil(document.documentElement.getBoundingClientRect().height)") { [weak self] value, _ in
            guard let number = value as? NSNumber else { return }
            Task { @MainActor in self?.onHeight(CGFloat(truncating: number)) }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { measure(webView) }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        switch DashboardWeb.navigation(isLinkActivated: action.navigationType == .linkActivated, url: action.request.url,
                                       isMainFrame: action.targetFrame?.isMainFrame ?? false) {
        case .allow: decisionHandler(.allow)
        case .cancel: decisionHandler(.cancel)
        case .openExternally(let url):
            Self.open(url)
            decisionHandler(.cancel)
        }
    }

    /// A link with `target="_blank"` asks for a new web view. It gets none, and opens in the browser.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if case .openExternally(let url) = DashboardWeb.navigation(isLinkActivated: true, url: action.request.url) { Self.open(url) }
        return nil
    }

    static func open(_ url: URL) {
        #if canImport(AppKit)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }

    static func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        #if canImport(AppKit)
        let webView = DashboardPassthroughWebView(frame: .zero, configuration: configuration)
        webView.setValue(false, forKey: "drawsBackground")
        #else
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        #endif
        return webView
    }
}

#if canImport(AppKit)
/// A web view whose page fits its card does not use the scroll wheel, so it hands the event to the dashboard's own scroll view.
final class DashboardPassthroughWebView: WKWebView {
    var scrolls = false

    override func scrollWheel(with event: NSEvent) {
        if scrolls { super.scrollWheel(with: event) } else { nextResponder?.scrollWheel(with: event) }
    }
}

struct DashboardWebRepresentable: NSViewRepresentable {
    let document: String
    let width: CGFloat
    let scrolls: Bool
    let onHeight: (CGFloat) -> Void

    func makeCoordinator() -> DashboardWebCoordinator { DashboardWebCoordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let webView = DashboardWebCoordinator.makeWebView()
        webView.navigationDelegate = context.coordinator
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onHeight = onHeight
        (webView as? DashboardPassthroughWebView)?.scrolls = scrolls
        coordinator.load(document, in: webView)
        if width != coordinator.lastWidth {
            let first = coordinator.lastWidth == 0
            coordinator.lastWidth = width
            if !first { coordinator.measure(webView) }
        }
    }
}
#else
struct DashboardWebRepresentable: UIViewRepresentable {
    let document: String
    let width: CGFloat
    let scrolls: Bool
    let onHeight: (CGFloat) -> Void

    func makeCoordinator() -> DashboardWebCoordinator { DashboardWebCoordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let webView = DashboardWebCoordinator.makeWebView()
        webView.navigationDelegate = context.coordinator
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onHeight = onHeight
        // A page that fits its card leaves the drag to the dashboard's scroll view.
        webView.scrollView.isScrollEnabled = scrolls
        coordinator.load(document, in: webView)
        if width != coordinator.lastWidth {
            let first = coordinator.lastWidth == 0
            coordinator.lastWidth = width
            if !first { coordinator.measure(webView) }
        }
    }
}
#endif
#endif
