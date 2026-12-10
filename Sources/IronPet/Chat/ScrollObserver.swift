import AppKit

/// What the transcript's scroll view reports for following and the jump button.
struct ScrollMetrics: Equatable {
    var distanceFromBottom: CGFloat
    var contentHeight: CGFloat
    var viewportHeight: CGFloat
}

/// Marks scrolls the app made itself, so the offset change they cause is not taken for the reader's.
final class ScrollActivity {
    private var programmaticUntil = Date.distantPast

    func noteProgrammaticScroll() { programmaticUntil = Date().addingTimeInterval(0.3) }

    var isProgrammatic: Bool { Date() < programmaticUntil }
}
