import Foundation
import IronPetKit

/// What the Mac gives the session for one running process. The Mac's implementation owns the pseudo-terminal. A test replaces it.
@MainActor
package protocol TerminalProcess: AnyObject {
    /// Typed bytes, as the phone sent them.
    func write(_ data: Data)
    func resize(cols: Int, rows: Int)
    /// Stops or resumes reading the process's output. A stopped process fills the pseudo-terminal's buffer and then blocks on its
    /// next write, so a phone that reads slowly slows the process instead of growing a queue on the Mac.
    func setReading(_ on: Bool)
    /// SIGHUP to the process group and to everything on the terminal, then SIGKILL after about 2 s. Safe to call twice.
    func hangUp()
}

/// The two things a running process reports.
package struct TerminalProcessEvents {
    package var output: @MainActor (Data) -> Void
    package var exited: @MainActor (Int?) -> Void

    package init(output: @escaping @MainActor (Data) -> Void, exited: @escaping @MainActor (Int?) -> Void) {
        self.output = output
        self.exited = exited
    }
}

/// Starts `argv` in a pseudo-terminal of the given size, or returns nil when it cannot.
package typealias TerminalSpawner = @MainActor (_ argv: [String], _ cols: Int, _ rows: Int, _ events: TerminalProcessEvents) -> TerminalProcess?

/// One phone's terminal socket, without the socket: it takes the messages the socket read and hands back what to write.
///
/// The phone sends `terminal.open` with the dashboard and the command. The Mac starts the process only when an approved `terminal`
/// prefix of that dashboard matches the command word by word, the check the Mac's own card uses. A command that does not match
/// gets `terminal.refused` and starts nothing. After `terminal.opened`, binary frames from the phone are keystrokes and binary frames
/// to the phone are output. `terminal.resize` changes the pseudo-terminal's size. `terminal.close`, a closed socket or `close()`
/// hang the process up.
///
/// Output is bounded two ways. It is gathered for `interval` and sent in frames of at most `TerminalWire.maxFrame` bytes, and the
/// session stops reading the process while more than `maxInFlight` bytes wait for the socket to take them.
@MainActor
package final class RemoteTerminal {
    package enum Output: Equatable {
        case text(String)
        case binary(Data)
    }

    /// Bytes handed to the socket and not yet written. Above this the process is not read.
    package static let maxInFlight = 128 << 10
    /// How long output is gathered before it is sent.
    package static let interval: Duration = .milliseconds(16)

    private let approved: @MainActor (_ dashboard: String, _ command: [String]) -> Bool
    private let spawn: TerminalSpawner
    private let send: (Output) -> Void
    private var process: TerminalProcess?
    private var pending = Data()
    private var inFlight = 0
    private var reading = true
    private var flushTask: Task<Void, Never>?
    /// Set once the process ended on its own. The exit message follows the last output.
    private var exitStatus: Int??
    private var finished = false

    package init(approved: @escaping @MainActor (_ dashboard: String, _ command: [String]) -> Bool, spawn: @escaping TerminalSpawner,
                 send: @escaping (Output) -> Void) {
        self.approved = approved
        self.spawn = spawn
        self.send = send
    }

    /// True while a process runs on this socket.
    package var isOpen: Bool { process != nil }

    // MARK: Input

    package func receive(text: String) {
        guard !finished, let message = TerminalClientMessage.parse(text) else { return }
        switch message {
        case .open(let dashboard, let command, let cols, let rows): open(dashboard: dashboard, command: command, cols: cols, rows: rows)
        case .resize(let cols, let rows): process?.resize(cols: cols, rows: rows)
        case .close: close()
        }
    }

    package func receive(binary: Data) {
        guard !binary.isEmpty, binary.count <= TerminalWire.maxFrame else { return }
        process?.write(binary)
    }

    private func open(dashboard: String, command: [String], cols: Int, rows: Int) {
        // One process per socket. A second open, on a socket that has one or had one, is refused and changes nothing.
        guard process == nil, exitStatus == nil else { return send(.text(TerminalServerMessage.refused(reason: TerminalServerMessage.invalid).json)) }
        guard approved(dashboard, command) else { return send(.text(TerminalServerMessage.refused(reason: TerminalServerMessage.needsApproval).json)) }
        let events = TerminalProcessEvents(output: { [weak self] in self?.output($0) }, exited: { [weak self] in self?.exited($0) })
        guard let started = spawn(command, cols, rows, events) else {
            return send(.text(TerminalServerMessage.refused(reason: TerminalServerMessage.unavailable).json))
        }
        process = started
        send(.text(TerminalServerMessage.opened.json))
    }

    // MARK: Output

    private func output(_ data: Data) {
        guard process != nil, !finished else { return }
        pending.append(data)
        schedule()
    }

    private func exited(_ status: Int?) {
        guard process != nil, !finished else { return }
        exitStatus = .some(status)
        schedule()
    }

    private func schedule() {
        updateReading()
        guard flushTask == nil else { return }
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: Self.interval)
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    /// Sends what is gathered, as far as the socket's backlog allows. A flush that stopped on the backlog runs again when the socket
    /// has written some of it.
    private func flush() {
        flushTask = nil
        guard !finished else { return }
        while !pending.isEmpty, inFlight < Self.maxInFlight {
            let frame = pending.prefix(TerminalWire.maxFrame)
            pending.removeFirst(frame.count)
            inFlight += frame.count
            send(.binary(Data(frame)))
        }
        updateReading()
        if pending.isEmpty, let status = exitStatus {
            // The shell is gone, but a background job of it may not be. The hang-up reaches what is still on the terminal.
            let running = process
            finish()
            send(.text(TerminalServerMessage.exited(status: status).json))
            running?.hangUp()
        }
    }

    /// The socket wrote `count` bytes of a frame it was given.
    package func wrote(_ count: Int) {
        inFlight = max(0, inFlight - count)
        guard !finished, !pending.isEmpty || exitStatus != nil else { return updateReading() }
        schedule()
    }

    private func updateReading() {
        // Stop at one full backlog of waiting bytes, and resume at half of it, so the process is not toggled on every frame.
        let waiting = pending.count + inFlight
        if reading, waiting > Self.maxInFlight * 2 {
            reading = false
            process?.setReading(false)
        } else if !reading, waiting < Self.maxInFlight {
            reading = true
            process?.setReading(true)
        }
    }

    // MARK: Closing

    private func finish() {
        finished = true
        flushTask?.cancel()
        flushTask = nil
        pending = Data()
        process = nil
    }

    /// The phone closed the card, the socket dropped or the Mac shuts the connection. Hangs the process up and sends nothing more.
    package func close() {
        let running = process
        finish()
        running?.hangUp()
    }
}
