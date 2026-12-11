import Foundation

/// Decides whether a back input on the dashboard page runs the script's `back(cx)`. The page asks it for the chevron, Cmd-[ and the
/// mouse button, so the rule lives in one place and has a unit test.
struct DashboardBackGate: Equatable {
    enum Input: Equatable {
        case chevron
        case commandBracket
        /// An `NSEvent.buttonNumber`. The mouse's back button is button 4, which AppKit numbers 3.
        case mouseButton(Int)
    }

    static let mouseBackButtonNumber = 3

    /// What the script's `canGoBack()` returned for the view on screen.
    var canGoBack: Bool
    /// True when the input happened in the window that shows this dashboard page. A click in another window, or on a page that
    /// is not showing, is not ours.
    var isActivePage: Bool = true

    var showsChevron: Bool { canGoBack }

    /// True when `input` runs `back(cx)`. False leaves the input to the rest of the app.
    func fires(for input: Input) -> Bool {
        guard canGoBack else { return false }
        switch input {
        case .chevron, .commandBracket: return true
        case .mouseButton(let number): return isActivePage && number == Self.mouseBackButtonNumber
        }
    }
}
