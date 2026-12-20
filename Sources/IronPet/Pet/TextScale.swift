import AppKit
import IronPetCore
import SwiftUI

private struct TextScaleKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1
}

extension EnvironmentValues {
    /// Text-size multiplier for the ironpet window, from `config.window.textSize`. Defaults to `1` (Medium).
    var textScale: CGFloat {
        get { self[TextScaleKey.self] }
        set { self[TextScaleKey.self] = newValue }
    }
}

/// macOS semantic text styles with their Apple HIG point sizes and default weights, so views that used
/// `.font(.caption)` or `.font(.body)` scale with `EnvironmentValues.textScale` (macOS has no Dynamic Type).
enum ScaledTextStyle {
    case body, headline, callout, subheadline, footnote, caption, caption2

    var pointSize: CGFloat {
        switch self {
        case .body, .headline: 13
        case .callout: 12
        case .subheadline: 11
        case .footnote, .caption, .caption2: 10
        }
    }

    var defaultWeight: Font.Weight? {
        switch self {
        case .headline: .bold
        case .caption2: .medium
        case .body, .callout, .subheadline, .footnote, .caption: nil
        }
    }
}

private struct ScaledFontModifier: ViewModifier {
    @Environment(\.textScale) private var scale
    let size: CGFloat
    let weight: Font.Weight?
    let design: Font.Design?
    let monospacedDigit: Bool

    func body(content: Content) -> some View {
        let base = Font.system(size: size * scale, weight: weight, design: design)
        content.font(monospacedDigit ? base.monospacedDigit() : base)
    }
}

extension View {
    /// System font at `size` points, multiplied by the ironpet window's `textScale`.
    func scaledFont(_ size: CGFloat, weight: Font.Weight? = nil, design: Font.Design? = nil, monospacedDigit: Bool = false) -> some View {
        modifier(ScaledFontModifier(size: size, weight: weight, design: design, monospacedDigit: monospacedDigit))
    }

    /// macOS semantic text style scaled by the ironpet window's `textScale`.
    func scaledFont(_ style: ScaledTextStyle, weight: Font.Weight? = nil, design: Font.Design? = nil, monospacedDigit: Bool = false) -> some View {
        modifier(ScaledFontModifier(size: style.pointSize, weight: weight ?? style.defaultWeight, design: design, monospacedDigit: monospacedDigit))
    }
}

/// View-menu actions and validation for the ironpet window's text size (`window.textSize`).
@MainActor
enum TextSizeMenu {
    static func current(_ settings: SettingsAPI? = nil) -> Config.Window.TextSize {
        (settings ?? .live).config.window.resolvedTextSize
    }

    static func canIncrease(_ settings: SettingsAPI? = nil) -> Bool { current(settings).canIncrease }
    static func canDecrease(_ settings: SettingsAPI? = nil) -> Bool { current(settings).canDecrease }
    static func canReset(_ settings: SettingsAPI? = nil) -> Bool { current(settings) != .medium }

    @discardableResult
    static func increase(_ settings: SettingsAPI? = nil) -> Bool {
        let settings = settings ?? .live
        let size = current(settings)
        guard size.canIncrease else { return false }
        settings.update { $0.window.textSize = size.larger.rawValue }
        return true
    }

    @discardableResult
    static func decrease(_ settings: SettingsAPI? = nil) -> Bool {
        let settings = settings ?? .live
        let size = current(settings)
        guard size.canDecrease else { return false }
        settings.update { $0.window.textSize = size.smaller.rawValue }
        return true
    }

    @discardableResult
    static func reset(_ settings: SettingsAPI? = nil) -> Bool {
        let settings = settings ?? .live
        guard current(settings) != .medium else { return false }
        settings.update { $0.window.textSize = Config.Window.TextSize.medium.rawValue }
        return true
    }

    static func makeItems(target: AnyObject, bigger: Selector, smaller: Selector, actualSize: Selector) -> [NSMenuItem] {
        func item(_ title: String, _ action: Selector, _ id: String) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = target
            ShortcutKeys.bind(item, to: id)
            return item
        }
        return [
            item("Make Text Bigger", bigger, "app.textBigger"),
            item("Make Text Smaller", smaller, "app.textSmaller"),
            item("Actual Size", actualSize, "app.textActualSize"),
        ]
    }
}
