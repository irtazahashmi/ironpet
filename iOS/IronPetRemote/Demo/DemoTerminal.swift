import Foundation
import IronPetKit

/// The demo's terminal: a socket with no Mac behind it, acting like a program that draws its screen with cursor addressing, as
/// Claude Code does. It starts as if another client had sized its pseudo-terminal at 120 columns, and it redraws for the size the
/// phone sends after each `terminal.resize` (6 s the first time, 1.5 s later): it clears the screen and the scrollback, prints 120 lines of history, then draws a
/// box with a footer on the bottom row at that size. It echoes what the person types.
final class DemoTerminalChannel: TerminalChannel, @unchecked Sendable {
    /// The width the first screen is drawn for, before the phone's size arrives.
    static let startingColumns = 120
    static let footer = "bypass permissions on (shift+tab to cycle)"
    /// How long the program takes to redraw after a resize. The first redraw is slow, like a program that starts up, so the screen drawn
    /// for the other client's width stays long enough to see.
    static let firstRedrawDelay: Duration = .seconds(6)
    static let redrawDelay: Duration = .milliseconds(1500)

    private let lock = NSLock()
    private let continuation: AsyncThrowingStream<VoiceInbound, Error>.Continuation
    private let stream: AsyncThrowingStream<VoiceInbound, Error>
    private var rows = 24
    private var redrawn = false

    init() {
        (stream, continuation) = AsyncThrowingStream<VoiceInbound, Error>.makeStream()
    }

    func send(text: String) async throws {
        switch TerminalClientMessage.parse(text) {
        case .open(_, _, _, let rows):
            lock.lock(); self.rows = rows; lock.unlock()
            continuation.yield(.text(TerminalServerMessage.opened.json))
            continuation.yield(.binary(Data(Self.screen(cols: Self.startingColumns, rows: rows, history: false).utf8)))
        case .resize(let cols, let rows):
            lock.lock()
            self.rows = rows
            let first = !redrawn
            redrawn = true
            lock.unlock()
            try? await Task.sleep(for: first ? Self.firstRedrawDelay : Self.redrawDelay)
            continuation.yield(.binary(Data(Self.screen(cols: cols, rows: rows, history: true).utf8)))
        default: break
        }
    }

    func send(binary: Data) async throws { continuation.yield(.binary(binary)) }

    func incoming() -> AsyncThrowingStream<VoiceInbound, Error> { stream }

    func close() { continuation.finish() }

    /// One full redraw: clear, history, then a box whose top border is on row 1 and whose footer is on the last row.
    static func screen(cols: Int, rows: Int, history: Bool) -> String {
        let esc = "\u{1B}["
        var out = "\(esc)3J\(esc)2J\(esc)H"
        if history { out += (1...120).map { "demo line \($0)" }.joined(separator: "\r\n") + "\r\n" }
        out += "\(esc)2J"
        func put(_ row: Int, _ col: Int, _ text: String) { out += "\(esc)\(row);\(col)H\(text)" }
        put(1, 1, "+" + String(repeating: "-", count: max(0, cols - 2)) + "+")
        for row in 2..<max(2, rows) { put(row, 1, "|"); put(row, cols, "|") }
        put(2, 3, "demo agent \(cols)x\(rows)")
        put(rows, 1, String(footer.prefix(cols)))
        return out
    }
}
