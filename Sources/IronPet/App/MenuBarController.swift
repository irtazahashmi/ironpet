import AppKit
import IronPetCore

/// Renders the monochrome template icon for the macOS menu bar extra from the active pet's idle frame.
enum MenuBarIcon {
    static let pointSize: CGFloat = 18
    static let pixels = 36

    /// Renders the pet's silhouette as an 18×18pt template image, with an optional corner dot for active states.
    static func render(_ atlas: Atlas, activity: MenuBarState.Activity) -> NSImage? {
        render(atlas, showsIndicator: activity.showsIndicator)
    }

    static func render(_ atlas: Atlas, showsIndicator: Bool) -> NSImage? {
        guard let frame = atlas.frame(.idle, 0), let visible = DockIcon.opaqueBounds(of: frame),
              let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let inset: Double = 3
        let targetSide = Double(pixels) - inset * 2
        let scale = min(targetSide / Double(visible.width), targetSide / Double(visible.height))
        let center = Double(pixels) / 2
        context.interpolationQuality = .high
        context.draw(frame, in: CGRect(x: center - Double(visible.midX) * scale, y: center - Double(visible.midY) * scale,
                                       width: Double(frame.width) * scale, height: Double(frame.height) * scale))
        // Tint the opaque silhouette solid black so AppKit treats it as a crisp template icon in light and dark menu bars.
        context.setBlendMode(.sourceIn)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: pixels, height: pixels))

        if showsIndicator {
            let dotRadius: Double = 4.5
            let cutoutRadius: Double = 6.5
            let dotCenter = CGPoint(x: Double(pixels) - dotRadius - 1, y: dotRadius + 1)
            context.setBlendMode(.clear)
            context.fillEllipse(in: CGRect(x: dotCenter.x - cutoutRadius, y: dotCenter.y - cutoutRadius,
                                           width: cutoutRadius * 2, height: cutoutRadius * 2))
            context.setBlendMode(.normal)
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fillEllipse(in: CGRect(x: dotCenter.x - dotRadius, y: dotCenter.y - dotRadius,
                                           width: dotRadius * 2, height: dotRadius * 2))
        }

        guard let cgImage = context.makeImage() else { return nil }
        let image = NSImage(cgImage: cgImage, size: NSSize(width: pointSize, height: pointSize))
        image.isTemplate = true
        return image
    }

    static func loadAtlas(forSprite sprite: String?) -> Atlas? {
        if let sprite, !sprite.isEmpty {
            return Atlas.load(URL(fileURLWithPath: (sprite as NSString).expandingTildeInPath))
        }
        return Atlas.loadDefault(sprite: nil)
    }

    static func fallbackImage(for activity: MenuBarState.Activity) -> NSImage? {
        let fallback = NSImage(systemSymbolName: activity.fallbackSymbol, accessibilityDescription: nil)
        fallback?.isTemplate = true
        return fallback
    }
}

/// Owns the macOS menu bar `NSStatusItem` shown while menu bar mode (`window.showPet == false`) is active.
@MainActor
final class MenuBarController: NSObject {
    private var statusItem: NSStatusItem?
    private(set) var currentState: MenuBarState
    private var currentSprite: String?
    /// Cached template images for `currentSprite`: plain (`false`) and with status dot (`true`), avoiding disk I/O on mood changes.
    private var cachedSpriteKey: String??
    private var cachedIcons: [Bool: NSImage] = [:]
    private var appliedState: MenuBarState?

    /// `petName` defaults to the main pet's name from the config (read here, so the store loads first), so a renamed pet never shows the default before its first update.
    init(petName: String? = nil) {
        currentState = MenuBarState(petName: petName ?? ConfigStore.shared.config.pet.name, activity: .idle, attentionCount: 0)
        super.init()
    }

    var onLeftClick: (() -> Void)?
    var makeMenu: (() -> NSMenu)?

    var isVisible: Bool { statusItem != nil }

    func setVisible(_ visible: Bool) {
        if visible {
            guard statusItem == nil else { return }
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            if let button = item.button {
                button.target = self
                button.action = #selector(handleClick(_:))
                button.sendAction(on: [.leftMouseUp, .rightMouseUp])
                button.imagePosition = .imageLeading
                button.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            }
            statusItem = item
            appliedState = nil
            apply(forceReload: false)
        } else if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
            appliedState = nil
        }
    }

    func update(state: MenuBarState, sprite: String?) {
        let normalizedSprite = sprite?.isEmpty == true ? nil : sprite
        let spriteChanged = normalizedSprite != currentSprite
        currentState = state
        currentSprite = normalizedSprite
        guard statusItem != nil else { return }
        if spriteChanged || appliedState != state {
            apply(forceReload: spriteChanged)
        }
    }

    /// Screen frame of the status item button, or a top-right screen fallback if macOS hid the item due to overflow.
    var anchorFrame: CGRect {
        if let window = statusItem?.button?.window, window.isVisible,
           window.frame.width > 0, window.frame.height > 0,
           NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }) {
            return window.frame
        }
        let visible = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 875)
        let fallback = BubblePlacement.fallbackMenuBarAnchor(in: DesktopRect(
            x: visible.origin.x, y: visible.origin.y, width: visible.width, height: visible.height))
        return CGRect(x: fallback.x, y: fallback.y, width: fallback.width, height: fallback.height)
    }

    private func apply(forceReload: Bool) {
        guard let button = statusItem?.button else { return }
        if forceReload || cachedSpriteKey != .some(currentSprite) {
            cachedSpriteKey = .some(currentSprite)
            cachedIcons = [:]
            if let atlas = MenuBarIcon.loadAtlas(forSprite: currentSprite) {
                if let plain = MenuBarIcon.render(atlas, showsIndicator: false) { cachedIcons[false] = plain }
                if let active = MenuBarIcon.render(atlas, showsIndicator: true) { cachedIcons[true] = active }
            }
        }
        button.image = cachedIcons[currentState.activity.showsIndicator] ?? MenuBarIcon.fallbackImage(for: currentState.activity)
        let badge = currentState.badgeText
        button.title = badge.isEmpty ? "" : " \(badge)"
        button.toolTip = currentState.accessibilityLabel
        button.setAccessibilityLabel(currentState.accessibilityLabel)
        appliedState = currentState
    }

    @objc private func handleClick(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let isRightClick = event?.type == .rightMouseUp || (event?.modifierFlags.contains(.control) == true)
        if isRightClick {
            guard let item = statusItem, let menu = makeMenu?() else { return }
            item.menu = menu
            item.button?.performClick(nil)
            item.menu = nil
        } else {
            onLeftClick?()
        }
    }
}
