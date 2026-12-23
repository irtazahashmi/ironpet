import AppKit
import IronPetCore
import IronPetKit
import SwiftUI

/// Draws a dashboard's tree to a PNG without a window on screen, for `dashboards_screenshot`. It draws the page body the way
/// `DashboardPage.page` does, with the same `DashboardNodeView`, minus the header and the controls.
@MainActor
enum DashboardPictureRenderer {
    /// The longest side of the picture, in pixels. A picture that would be longer at 2x is drawn at 1x.
    static let maxPixels = 4096
    /// How long a web node needs to load, and how long the layout needs to settle without one.
    static let webWait: Duration = .milliseconds(2500)
    static let layoutWait: Duration = .milliseconds(150)

    static func render(_ request: DashboardPictureRequest, dashboards: DashboardsAPI,
                       textScale: CGFloat? = nil) async throws -> DashboardPicture {
        let dark: Bool
        switch request.appearance {
        case "dark": dark = true
        case "light": dark = false
        default: dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }
        let textScale = textScale ?? CGFloat(ConfigStore.shared.config.window.resolvedTextSize.scale)
        let width = CGFloat(request.width)
        let page = DashboardNodeView(node: request.root, scale: textScale, onAction: { _ in })
            .environment(\.dashboardLocalImage) { path in
                guard let file = dashboards.imageFile(request.id, path: path), let image = NSImage(contentsOf: file) else { return nil }
                return Image(nsImage: image)
            }
            .environment(\.dashboardMarkdown) { AnyView(MarkdownView(text: $0)) }
            .padding(16)
            .frame(width: width, alignment: .leading)
        let host = NSHostingView(rootView: AnyView(
            page.frame(height: request.height.map { CGFloat($0) }, alignment: .topLeading)
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, dark ? .dark : .light)))
        // A borderless window that is never ordered on screen or made key. SwiftUI needs a window to lay out and load web views.
        let window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
        }
        host.frame = CGRect(origin: .zero, size: CGSize(width: width, height: 10))
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: hasWeb(request.root) ? webWait : layoutWait)
        let fitted = host.fittingSize
        let height = min(request.height.map { CGFloat($0) } ?? fitted.height, CGFloat(maxPixels))
        let size = CGSize(width: width, height: max(1, height.rounded(.up)))
        window.setContentSize(size)
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: layoutWait)

        let scale = max(size.width, size.height) * 2 > CGFloat(maxPixels) ? 1 : 2
        let pixelsWide = Int((size.width * CGFloat(scale)).rounded()), pixelsHigh = Int((size.height * CGFloat(scale)).rounded())
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixelsWide, pixelsHigh: pixelsHigh, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
            throw APIError.invalid("the picture could not be drawn")
        }
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw APIError.invalid("the picture could not be encoded") }
        return DashboardPicture(data: png, width: pixelsWide, height: pixelsHigh, scale: scale)
    }

    private static func hasWeb(_ node: DashboardNode) -> Bool {
        node.type == "web" || (node.children ?? []).contains(where: hasWeb) || (node.footer ?? []).contains(where: hasWeb)
    }
}
