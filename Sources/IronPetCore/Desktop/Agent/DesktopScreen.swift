import Foundation

/// The front window as the model reads it.
package struct DesktopTree: Equatable {
    package var text: String
    package var count: Int
    /// Why the window could not be read (no access, a private window, no window). Nil when `text` is the tree.
    package var failure: String?
    /// No app is in front or remembered. The request still runs: `text` tells the model, and only actions on a window fail.
    package var noApp = false

    package init(text: String, count: Int = 0, failure: String? = nil, noApp: Bool = false) {
        self.text = text
        self.count = count
        self.failure = failure
        self.noApp = noApp
    }

    /// What the model reads as the screen.
    package var shown: String { noApp ? text : (failure ?? text) }
}

/// What a call is about to touch: where the marker goes, and what the confirmation looks at.
package struct DesktopTarget: Equatable {
    package var point: DesktopPoint?
    /// What the element shows (its name), or empty.
    package var label: String
    /// A password field.
    package var secure: Bool
    /// The element's frame, when it has one. A click by pixel or a canvas has only a point.
    package var frame: DesktopRect?
    /// The end of a drag: its frame, else its point.
    package var dropFrame: DesktopRect?
    package var dropPoint: DesktopPoint?
    /// The screen asks about a message to a person itself, with the text and the recipient, so the pill's own question about a button
    /// that says "send" would only ask twice.
    package var asksAboutSending = false
    /// The total and the shop, read from the window when the target is a button that pays. Nil for any other target.
    package var payment: DesktopPayment?
    /// The screen asks the payment question itself, from a fresh read, so the pill's own question would only ask twice.
    package var asksAboutPaying = false

    package init(point: DesktopPoint? = nil, label: String = "", secure: Bool = false, frame: DesktopRect? = nil,
                 dropFrame: DesktopRect? = nil, dropPoint: DesktopPoint? = nil) {
        self.point = point
        self.label = label
        self.secure = secure
        self.frame = frame
        self.dropFrame = dropFrame
        self.dropPoint = dropPoint
    }
}

/// The desktop the loop drives, behind a protocol so a test runs the loop against a fake. The Mac one is `ServiceDesktopScreen`,
/// which acts through `DesktopService`.
@MainActor
package protocol DesktopScreen: AnyObject {
    /// Why nothing can run now (Accessibility is off), or nil.
    var unavailable: String? { get }
    /// Whether an app with this name is installed or running.
    func appExists(_ name: String) -> Bool
    /// Whether another app's name starts with `name` and is longer ("mail" on the way to "mail client"), so the name may be unfinished.
    func appNameContinues(_ name: String) -> Bool
    /// A new request starts: forget the ids and the last screenshot.
    func reset()
    /// Reads the front window. Element ids stay the same for the whole request.
    func readTree() async -> DesktopTree
    /// One sample of the whole screen for a wait: a small grey print of the display, or the front window's elements when no picture can be
    /// taken. Nil when nothing can be read.
    func readChange() async -> DesktopChangeSnapshot?
    /// What `call` would touch, read before it runs.
    func target(of call: DesktopToolCall) async -> DesktopTarget
    /// Runs `call`. `approved` says the user already said yes, so the screen must not ask again. `ask` is how the screen asks for
    /// anything its own rules flag, such as a key combo that quits an app.
    func perform(_ call: DesktopToolCall, approved: Bool, ask: @escaping (String) async -> Bool) async -> DesktopToolResult
    /// The request ended: close what it opened, and put the pointer back when a hover held it.
    func finish() async
    /// The user moved or pressed the mouse: a hover lets go of the pointer.
    func userTookMouse()
    /// The app and window frame in front now, for a drawing that must go when its window moves, closes or loses the front. Nil when unknown.
    func frontWindowProbe() async -> DesktopFrontProbe?
    /// What a handed-over request carries from the front window. Nil when the privacy rules or a change of the front window leave nothing
    /// that may go, and for a screen that has no windows.
    func handoverContext(with: DesktopHandoverWith) async -> DesktopHandoverContext?
    /// The control in the front window that is named `named`: none, one, or how many. Reads the window again.
    func findControl(named: String) async -> DesktopFoundControl
    /// Runs the call of a voice rule. `consent` answers every approval the screen's own rules raise, and the screen asks nobody else.
    func performForRule(_ call: DesktopToolCall, consent: @escaping @Sendable (DesktopApproval) -> Bool) async -> DesktopToolResult
    /// The request was stopped: a recording under way ends and its file is deleted.
    func cancelRecording()
    /// Waits until the screen settles after a turn's actions (`DesktopSettle`), once per turn. A screen with no frames gives `.noSource`.
    func settle(stopped: @escaping () -> Bool) async -> DesktopSettle.Result
    /// Whether the front window (the working region when one is set) differs between two prints of the display, without the pointer's box
    /// and ironpet's own windows. Nil when there is no picture to compare. A key or scroll turn is judged by this, not by the whole display.
    /// What the last `openEditStillOpen` looked at, for the Helper log. Empty for a screen that does not trace.
    var openEditTrace: String { get }
    /// After `openEditStillOpen` said yes: which field and app, as the start of the refusal. Empty when not known.
    var openEditCause: String { get }
    /// The app note (`DesktopAppNotes`) for the app of that field, or empty.
    var openEditNote: String { get }
    /// The app note for the app in front now, or empty.
    func frontAppNote() async -> String
    /// What the last `windowChanged` compared, for the Helper log.
    var windowTrace: String { get }
    func windowChanged(first: DesktopPixelPrint?, last: DesktopPixelPrint?) async -> Bool?
    /// The scroll areas of the front window with where each scroll bar sits. Empty when the screen cannot tell.
    func scrollAreaStates() async -> [DesktopEndGuard.ScrollArea]
    /// Whether the field the last edit went into (`id`, or the focused field when nil) is still on screen and is one that waits for its
    /// edit to be committed. False for a search field, an address bar, a message field and the apps `DesktopSendGuard` leaves alone.
    func openEditStillOpen(id: Int?) async -> Bool
    /// Whether text went into a search field since the request began.
    var typedIntoSearch: Bool { get }
    /// The screen block of now: the text with the element list and the picture of the display that holds the front window. `after` is
    /// how the settle ended, nil for the first request of a task. `tree` is the fresh read of the front window.
    func screenBlock(after: DesktopSettle.Outcome?, tree: DesktopTree) async -> DesktopScreenBlock
    /// The front app, window and tree lines of now, for the line that says what a step changed. `print` is the settle's print.
    func frontState(tree: DesktopTree, print: DesktopPixelPrint?) async -> DesktopStepChange.State
    /// An action of the task finished at `time`. A picture taken after it must be newer than this.
    func actionFinished(at time: Date)
    /// The working region goes: a redirect replaced the task (part AY).
    func clearWorkingRegion()
    /// The image limit of the model that reads the next picture, and whether a very large display may be cut in tiles (part AZ).
    func setPictureLimit(_ limit: DesktopImageLimit, tiles: Bool)
    /// Tools this screen cannot do now, on top of the agent's own hidden set. Read at each model call.
    var hiddenTools: Set<String> { get }
}

extension DesktopScreen {
    package var openEditTrace: String { "" }
    package var openEditCause: String { "" }
    package var openEditNote: String { "" }
    package func frontAppNote() async -> String { "" }
    package var windowTrace: String { "" }
    package func scrollAreaStates() async -> [DesktopEndGuard.ScrollArea] { [] }
    package var typedIntoSearch: Bool { false }
    package func openEditStillOpen(id: Int?) async -> Bool { false }
    package func clearWorkingRegion() {}
    package func setPictureLimit(_ limit: DesktopImageLimit, tiles: Bool) {}
    package var hiddenTools: Set<String> { [] }
}

package enum DesktopFoundControl: Equatable {
    case none
    /// `id` is the element id of the latest read, so a call can name it.
    case one(id: Int, label: String, role: String, secure: Bool)
    case several(Int)
}

package struct DesktopFrontProbe: Equatable {
    package var app: String
    package var frame: DesktopRect?
    /// The app's name as the user knows it. Empty when only `app` is known.
    package var name = ""
    package init(app: String, frame: DesktopRect?, name: String = "") {
        self.app = app
        self.frame = frame
        self.name = name
    }
}

extension DesktopScreen {
    package func windowChanged(first: DesktopPixelPrint?, last: DesktopPixelPrint?) async -> Bool? { nil }
    package func settle(stopped: @escaping () -> Bool) async -> DesktopSettle.Result {
        DesktopSettle.Result(outcome: .noSource, first: nil, last: nil, elapsed: 0)
    }
    package func screenBlock(after: DesktopSettle.Outcome?, tree: DesktopTree) async -> DesktopScreenBlock {
        DesktopScreenBlock(text: (after == nil ? "Screen:\n" : "New screen:\n") + tree.shown)
    }
    package func frontState(tree: DesktopTree, print: DesktopPixelPrint?) async -> DesktopStepChange.State {
        DesktopStepChange.State(app: "", window: "", lines: tree.shown.split(separator: "\n", omittingEmptySubsequences: false).map(String.init), print: print)
    }
    package func readChange() async -> DesktopChangeSnapshot? { nil }
    package func actionFinished(at time: Date) {}
    /// The request ended. A screen that opened something (a menu) closes it.
    package func finish() async {}
    package func userTookMouse() {}
    package func cancelRecording() {}
    package func frontWindowProbe() async -> DesktopFrontProbe? { nil }
    package func appNameContinues(_ name: String) -> Bool { false }
    package func handoverContext(with: DesktopHandoverWith) async -> DesktopHandoverContext? { nil }
    package func findControl(named: String) async -> DesktopFoundControl { .none }
    package func performForRule(_ call: DesktopToolCall, consent: @escaping @Sendable (DesktopApproval) -> Bool) async -> DesktopToolResult {
        await perform(call, approved: true) { question in consent(DesktopApproval(title: question, detail: "")) }
    }
}
