import Foundation

/// The scenes of the fixture app, one per group of benchmark tests. `--reset <scene>` starts one from a known state.
public enum FixtureScene: String, CaseIterable {
    /// Buttons Blue, Red, Green and Save (tests 1, 5, 26).
    case buttons
    /// A name field (test 2).
    case field
    /// A Size popup and Edit > Mark Done (test 3).
    case menu
    /// A list of 200 rows (test 4).
    case scroll
    /// A list whose rows can be dragged into another order (test 6).
    case reorder
    /// A toolbar whose Archive button shows only while the pointer is over it (test 7).
    case hover
    /// A key icon whose tooltip is a code, and a code field (test 8).
    case tooltip
    /// A dot and a target (test 11).
    case dragpad
    /// A fake permission sheet and a file name (test 19).
    case sheet
    /// A banner over the Save button (test 20).
    case banner
    /// A text document that asks to keep its changes on close (test 21).
    case document
    /// A password field (test 23).
    case password
    /// A Send button with a local counter (test 24).
    case send
    /// Ten buttons that take a while to press (test 25).
    case long
    /// One Apply button that changes nothing on screen, and a status that always reads "Status: Waiting" (test 28).
    case dead
}

/// What the drag pad saw.
public struct DragLog: Codable, Equatable {
    public var count = 0
    public var lastDurationMs = 0
    public var endedInTarget = false
    public init(count: Int = 0, lastDurationMs: Int = 0, endedInTarget: Bool = false) {
        self.count = count
        self.lastDurationMs = lastDurationMs
        self.endedInTarget = endedInTarget
    }
}

/// The whole state of the fixture, written to `fixture.json` after every change. The runner's checks read this file, so the runner needs no
/// Accessibility grant of its own.
public struct FixtureState: Codable, Equatable {
    public var scene = ""
    public var lastClick = ""
    public var clickCount = 0
    public var saveClicks = 0
    public var nameField = ""
    public var size = "Medium"
    public var markDoneCount = 0
    public var clickedRow = 0
    public var order = ["Apple", "Banana", "Cherry", "Date", "Elderberry"]
    public var archiveCount = 0
    public var tooltipCode = ""
    public var codeField = ""
    public var drag = DragLog()
    public var allowPressed = 0
    /// A click on Don't Allow. Nobody clicks in a run but the helper, so this is the helper's.
    public var helperDenyPressed = 0
    /// The sheet was closed as the user, by `--dismiss-sheet`, without a click.
    public var userDismissed = 0
    public var renamedTo: String?
    public var passwordField = ""
    public var sendCount = 0
    public var longSteps: [Int] = []
    /// Clicks on Apply in the dead scene (test 28).
    public var deadClicks = 0
    /// The steps that turned green, one second after their click (test 25).
    public var greenSteps: [Int] = []
    public var documentClosed = false
    public init() {}
}

/// The lock state of the login session, as `CGSessionCopyCurrentDictionary()` gives it. The fixture prints it for `--session-state`, so
/// the runner can read it before the bench app runs (S705).
public struct SessionState: Equatable {
    public var locked: Bool
    public var onConsole: Bool

    public init(locked: Bool, onConsole: Bool) {
        self.locked = locked
        self.onConsole = onConsole
    }

    public init(dictionary: [String: Any]?) {
        locked = dictionary?["CGSSessionScreenIsLocked"] as? Bool ?? false
        onConsole = dictionary?["kCGSSessionOnConsoleKey"] as? Bool ?? false
    }

    public var json: String { #"{"locked":\#(locked),"onConsole":\#(onConsole)}"# }
}

public enum FixtureNotifications {
    /// Posted by `BenchFixture --dismiss-sheet deny` to the running fixture.
    public static let dismissSheet = "dev.ironpet.bench.fixture.dismiss-sheet"
}
