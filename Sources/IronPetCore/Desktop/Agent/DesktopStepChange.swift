import Foundation

/// The one line the loop adds to the last result of a step, so the model knows what the step changed without the tree text.
/// It holds the front app, the window title and a verdict. It never holds element labels or tree lines.
package enum DesktopStepChange {
    /// What the screen was at one moment: the front app and window, the focused element, the tree as lines, and the settle's print.
    package struct State: Equatable {
        package var app: String
        package var window: String
        package var focused: String
        package var lines: [String]
        package var print: DesktopPixelPrint?

        package init(app: String, window: String, focused: String = "", lines: [String], print: DesktopPixelPrint? = nil) {
            self.app = app
            self.window = window
            self.focused = focused
            self.lines = lines
            self.print = print
        }
    }

    /// `before` carries the settle's first print, `after` its last.
    package static func line(before: State, after: State) -> String {
        if before.app != after.app || before.window != after.window {
            let window = after.window.isEmpty ? "" : ", window \"\(after.window)\""
            return "Now in front: \(after.app.isEmpty ? "none" : after.app)\(window)."
        }
        if before.lines != after.lines || before.focused != after.focused { return "The window changed." }
        if let first = before.print, let last = after.print, first != last { return "The picture changed; the elements did not." }
        return "Nothing on the screen changed."
    }
}
