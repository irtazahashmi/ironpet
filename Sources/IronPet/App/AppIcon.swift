import AppKit
import SwiftUI

/// The app's own icon from `Resources/app-icons`, copied into the bundle by `scripts/bundle.sh`. A run from `swift run` or the
/// preview renderer reads the repo folder instead. An app with no bundled icon, or a file that does not load, draws its initial on a
/// grey square. No icon is ever fetched, because a request would tell Composio which apps were shown.
struct AppIcon: View {
    let slug: String
    /// The name whose first letter the placeholder draws. The slug's first letter when nil.
    var name: String?
    var cornerRadius: CGFloat = 7

    var body: some View {
        if let image = Self.image(slug) {
            Image(nsImage: image).resizable().scaledToFit().padding(Self.isWhiteGlyph(slug) ? 4 : 0)
                .background(Self.isWhiteGlyph(slug) ? Color(white: 0.13) : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        } else {
            RoundedRectangle(cornerRadius: cornerRadius).fill(Color.primary.opacity(0.1))
                .overlay(Text(Self.initial(name ?? slug)).font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary))
        }
    }

    /// The letter the placeholder shows. Slugs that start with an underscore (a leading digit in Composio's list) skip it.
    static func initial(_ text: String) -> String {
        String(text.drop { !$0.isLetter && !$0.isNumber }.prefix(1)).uppercased()
    }

    /// Some bundled icons are a white glyph with no background, which cannot be seen on a light window. They get a dark square.
    static func isWhiteGlyph(_ slug: String) -> Bool {
        guard let url = url(slug, ext: "svg"), let head = try? String(contentsOf: url, encoding: .utf8).prefix(60) else { return false }
        return head.contains("fill=\"#ffffff\"")
    }

    static func url(_ slug: String, ext: String) -> URL? {
        let bundled = Bundle.main.url(forResource: slug, withExtension: ext, subdirectory: "app-icons")
        let local = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/app-icons/\(slug).\(ext)")
        return [bundled, local].compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func image(_ slug: String) -> NSImage? {
        for ext in ["svg", "png"] {
            if let url = url(slug, ext: ext), let image = NSImage(contentsOf: url) { return image }
        }
        return nil
    }
}
