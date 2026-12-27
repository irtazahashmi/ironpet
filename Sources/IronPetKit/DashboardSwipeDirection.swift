import CoreGraphics

/// Whether a movement belongs to a dashboard row's swipe. Horizontal wins only when it is longer than the vertical part, so a
/// vertical drag is left to the scroll view, and so is a movement that is exactly diagonal.
enum DashboardSwipeDirection {
    static func isHorizontal(_ dx: CGFloat, _ dy: CGFloat) -> Bool { abs(dx) > abs(dy) }
}
