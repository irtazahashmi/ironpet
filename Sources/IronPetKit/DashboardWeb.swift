import Foundation

/// The rules behind a `web` node: the page a dashboard's HTML is wrapped in, how tall the card is, when the web view reloads and
/// what a navigation may do. Pure functions, so the Mac and the iPhone web views share them and tests cover them without WebKit.
public enum DashboardWeb {
    /// The tallest a card gets when the dashboard sets no `height`. Taller content scrolls inside the card.
    public static let maxHeight: CGFloat = 600

    /// What the page may load. Inline script and style run, images and fonts come only from `data:` URLs, and everything else
    /// (network, frames, media, `fetch`) is refused because `default-src` is `none`.
    public static let contentSecurityPolicy = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; font-src data:"

    /// The text size the dashboard draws at, in CSS pixels. Body text in the native components is 13 pt at scale 1.
    public static func fontSize(scale: CGFloat) -> CGFloat { 13 * scale }

    /// The card height: the dashboard's `height` when it has a usable one, else the measured content height capped at `maxHeight`.
    /// Before the first measurement the card is 0 tall, so nothing jumps when the content turns out short.
    public static func height(measured: CGFloat?, explicit: Double?) -> CGFloat {
        if let explicit, explicit.isFinite, explicit > 0 { return CGFloat(explicit) }
        guard let measured, measured.isFinite, measured > 0 else { return 0 }
        return min(measured.rounded(.up), maxHeight)
    }

    /// True when the page needs to scroll inside its card, so the card does not pass the wheel on to the dashboard.
    public static func scrolls(measured: CGFloat?, cardHeight: CGFloat) -> Bool {
        guard let measured else { return false }
        return measured > cardHeight + 0.5
    }

    /// The document the web view loads. The policy comes first in `<head>`, so nothing in `html` runs or loads before it applies.
    public static func document(html: String, dark: Bool, fontSize: CGFloat) -> String {
        let scheme = dark ? "dark" : "light"
        let size = fontSizeText(fontSize)
        return """
            <!doctype html>
            <html style="color-scheme: \(scheme); font-size: \(size)px; --ironpet-font-size: \(size)px">
            <head>
            <meta charset="utf-8">
            <meta http-equiv="Content-Security-Policy" content="\(contentSecurityPolicy)">
            <meta name="color-scheme" content="\(scheme)">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <style>
            :root { color-scheme: \(scheme); font-size: \(size)px; --ironpet-font-size: \(size)px; }
            html, body { background: transparent; }
            body { margin: 0; font-family: -apple-system, system-ui, sans-serif; font-size: 1rem; }
            </style>
            </head>
            <body>
            \(html)
            </body>
            </html>
            """
    }

    /// The web view loads a document only when it differs from the one it shows, so a redraw with the same HTML costs nothing.
    public static func shouldReload(current: String?, new: String) -> Bool { current != new }

    public enum Navigation: Equatable {
        case allow
        case cancel
        /// Cancel the navigation and hand the URL to the default browser.
        case openExternally(URL)
    }

    /// The decision for a navigation. Only the document the app loads itself passes. A clicked link with an http, https or mailto
    /// URL opens in the browser, and every other navigation (a form, a script, a redirect, a frame) is cancelled.
    public static func navigation(isLinkActivated: Bool, url: URL?, isMainFrame: Bool = true) -> Navigation {
        if isLinkActivated {
            guard let url, let scheme = url.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme) else { return .cancel }
            return .openExternally(url)
        }
        guard isMainFrame else { return .cancel }
        guard let url else { return .allow }
        return url.scheme?.lowercased() == "about" ? .allow : .cancel
    }

    private static func fontSizeText(_ size: CGFloat) -> String {
        let rounded = (Double(size) * 100).rounded() / 100
        return rounded == rounded.rounded() ? String(Int(rounded)) : String(rounded)
    }
}
