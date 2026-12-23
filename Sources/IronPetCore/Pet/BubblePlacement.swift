import Foundation

/// Pure placement math for `BubblePanel`, both beside a pet and beneath the menu bar icon.
package enum BubblePlacement {
    package enum Anchor: Equatable {
        case pet(DesktopRect)
        case menuBar(DesktopRect)
    }

    package struct Result: Equatable, Sendable {
        package let originX: Double
        package let originY: Double
        package let petOnLeft: Bool
        package let anchoredToMenuBar: Bool
    }

    /// Computes the bubble stack origin in macOS bottom-left screen coordinates, clamped to `screen`.
    package static func place(
        anchor: Anchor,
        size: (width: Double, height: Double),
        screen: DesktopRect,
        tailFromBottom: Double,
        menuBarGap: Double = 6,
        margin: Double = 8
    ) -> Result {
        let screenMinX = screen.x
        let screenMaxX = screen.x + screen.width
        let screenMidX = screen.x + screen.width / 2
        let screenMinY = screen.y
        let screenMaxY = screen.y + screen.height

        switch anchor {
        case .pet(let rect):
            let petOnLeft = (rect.x + rect.width / 2) < screenMidX
            let rawX = petOnLeft ? (rect.x + rect.width) - 22 : rect.x - size.width + 22
            let rawY = rect.y + rect.height * 0.62 - tailFromBottom
            let x = clamp(rawX, min: screenMinX, max: screenMaxX - size.width)
            let y = clamp(rawY, min: screenMinY, max: screenMaxY - size.height)
            return Result(originX: x, originY: y, petOnLeft: petOnLeft, anchoredToMenuBar: false)

        case .menuBar(let rect):
            let rawX = (rect.x + rect.width / 2) - size.width / 2
            let rawY = rect.y - size.height - menuBarGap
            let x = clamp(rawX, min: screenMinX + margin, max: screenMaxX - size.width - margin)
            let y = clamp(rawY, min: screenMinY + margin, max: screenMaxY - size.height - margin)
            return Result(originX: x, originY: y, petOnLeft: false, anchoredToMenuBar: true)
        }
    }

    /// Top-right fallback anchor on `screen` when macOS hides the menu bar icon due to overflow.
    package static func fallbackMenuBarAnchor(in screen: DesktopRect) -> DesktopRect {
        DesktopRect(x: screen.x + screen.width - 48, y: screen.y + screen.height, width: 28, height: 24)
    }

    private static func clamp(_ value: Double, min lower: Double, max upper: Double) -> Double {
        guard upper >= lower else { return lower }
        return Swift.min(Swift.max(value, lower), upper)
    }
}
