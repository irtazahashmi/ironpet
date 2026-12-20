import Foundation

/// What the helper stores about a page the capture rule would refuse (a local file, a browser page, a page whose address cannot be
/// read, a private window): the words "a browser page", with no address, path or element name. The helper still sees the page and acts
/// on it; only what it keeps leaves the address out. This file is the one place in the helper that asks the capture rule, to know which
/// windows these are.
package enum DesktopPageRedaction {
    package static let phrase = "a browser page"
    package static let frameNotSaved = "Frame not saved: page not storable."

    /// Whether the capture rule would refuse this window: nothing about it may be stored.
    package static func notStorable(privacy: CapturePrivacy, app: CaptureApp, title: String?, url: String?, now: Date) -> Bool {
        privacy.check(WindowRead(app: app, title: title, url: url, root: AXNode(role: "Window")), now: now) != nil
    }

    private static let address = try? NSRegularExpression(
        pattern: #"(?:[A-Za-z][A-Za-z0-9+.\-]*://|(?:about|data|javascript|view-source|blob|mailto):)[^\s"'<>]+"#)
    private static let localPath = try? NSRegularExpression(pattern: #"/(?:Users|Volumes)/[^\s"'<>]*"#)

    /// Replaces addresses of any scheme and paths under /Users/ and /Volumes/ with "a browser page". Other text stays.
    package static func redact(_ text: String) -> String {
        var out = text
        for expression in [address, localPath].compactMap({ $0 }) {
            out = expression.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: phrase)
        }
        return out
    }
}
