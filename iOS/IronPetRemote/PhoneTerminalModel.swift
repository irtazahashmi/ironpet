import Foundation
import IronPetKit
import Observation

/// One terminal card on the phone: a socket to the Mac that carries one pseudo-terminal. The view draws the bytes `onOutput` gets and
/// calls `send` with what the person types. The socket opens when the view knows its size, so the process starts with the right
/// rows and columns, and it closes when the card goes away. The Mac hangs the process up when the socket closes, however it closes.
@MainActor @Observable
final class PhoneTerminalModel {
    enum State: Equatable {
        /// No socket yet, or the socket is open and the Mac has not answered.
        case connecting
        case running
        /// The Mac refused the command: this dashboard has not approved it.
        case needsApproval
        /// The process ended. The status is nil when a signal ended it.
        case exited(Int?)
        /// The Mac refused for another reason, or the connection dropped.
        case failed(String)
    }

    let dashboard: String
    let command: [String]
    private(set) var state: State = .connecting

    /// Called with each chunk the process wrote, in order.
    @ObservationIgnored var onOutput: (Data) -> Void = { _ in }

    @ObservationIgnored private let makeChannel: () -> any TerminalChannel
    @ObservationIgnored private var channel: (any TerminalChannel)?
    @ObservationIgnored private var reader: Task<Void, Never>?
    /// Everything sent to the Mac goes through one queue and one writer task, so keystrokes arrive in the order they were typed.
    @ObservationIgnored private var outbox: AsyncStream<Outgoing>.Continuation?
    @ObservationIgnored private var size: (cols: Int, rows: Int)?
    @ObservationIgnored private var sentSize: (cols: Int, rows: Int)?
    @ObservationIgnored private var closed = false

    private enum Outgoing {
        case text(String)
        case binary(Data)
    }

    init(dashboard: String, command: [String], makeChannel: @escaping () -> any TerminalChannel) {
        self.dashboard = dashboard
        self.command = command
        self.makeChannel = makeChannel
    }

    /// What the card says instead of the terminal, or nil while the terminal is the thing to show.
    var notice: String? {
        switch state {
        case .connecting, .running: return nil
        case .needsApproval: return "This dashboard needs approval to open a terminal"
        case .exited(let status): return status.map { "The process ended with status \($0)" } ?? "The process ended"
        case .failed(let message): return message
        }
    }

    /// True once the view has reported a size.
    var hasSize: Bool { size != nil }

    /// True while a keystroke has somewhere to go.
    var accepts: Bool { state == .running }

    // MARK: From the view

    /// The view has a size. The first call opens the socket and asks the Mac for the process; later calls resize it.
    func sizeChanged(cols: Int, rows: Int) {
        guard cols > 0, rows > 0, !closed else { return }
        let new = (cols: TerminalWire.clamp(cols), rows: TerminalWire.clamp(rows))
        size = new
        if channel == nil {
            open(new)
        } else if state == .running, sentSize?.cols != new.cols || sentSize?.rows != new.rows {
            sentSize = new
            transmit(text: TerminalClientMessage.resize(cols: new.cols, rows: new.rows).json)
        }
    }

    /// What the person typed, in frames no larger than the Mac takes. Keystrokes before the process runs are dropped.
    func send(_ data: Data) {
        guard accepts else { return }
        var offset = 0
        while offset < data.count {
            let end = min(offset + TerminalWire.maxFrame, data.count)
            outbox?.yield(.binary(data.subdata(in: offset..<end)))
            offset = end
        }
    }

    /// The card or the dashboard went away. The Mac hangs the process up.
    func close() {
        guard !closed else { return }
        closed = true
        reader?.cancel()
        reader = nil
        channel = nil
        // The close message is only a courtesy: closing the socket ends the process on the Mac just the same. The writer closes the
        // socket once it has sent what is queued.
        outbox?.yield(.text(TerminalClientMessage.close.json))
        outbox?.finish()
        outbox = nil
    }

    // MARK: Socket

    private func open(_ size: (cols: Int, rows: Int)) {
        let channel = makeChannel()
        self.channel = channel
        sentSize = size
        let request = TerminalClientMessage.open(dashboard: dashboard, command: command, cols: size.cols, rows: size.rows)
        let (queue, continuation) = AsyncStream<Outgoing>.makeStream()
        outbox = continuation
        continuation.yield(.text(request.json))
        Task {
            for await item in queue {
                switch item {
                case .text(let text): try? await channel.send(text: text)
                case .binary(let data): try? await channel.send(binary: data)
                }
            }
            channel.close()
        }
        reader = Task { [weak self] in
            do {
                for try await message in channel.incoming() {
                    guard !Task.isCancelled else { return }
                    self?.receive(message)
                }
                self?.dropped()
            } catch {
                guard !Task.isCancelled else { return }
                self?.dropped()
            }
        }
    }

    func receive(_ message: VoiceInbound) {
        switch message {
        case .binary(let data):
            guard state == .running else { return }
            onOutput(data)
        case .text(let text):
            guard let parsed = TerminalServerMessage.parse(text) else { return }
            switch parsed {
            case .opened:
                state = .running
                // The phone's grid is the size the process ends up with. The view may have changed size while the Mac started the
                // process. A resize to the size the pseudo-terminal already has signals nothing, so the repeat is harmless when the
                // open carried the size, and it is what makes a server that sizes the process on its own agree with the phone.
                if let size {
                    sentSize = size
                    transmit(text: TerminalClientMessage.resize(cols: size.cols, rows: size.rows).json)
                }
            case .refused(let reason):
                state = reason == TerminalServerMessage.needsApproval ? .needsApproval : .failed("The Mac could not open this terminal")
                finish()
            case .exited(let status):
                state = .exited(status)
                finish()
            }
        }
    }

    /// The stream ended without a message that says why: the connection dropped or the Mac stopped.
    private func dropped() {
        guard !closed else { return }
        switch state {
        case .connecting, .running: state = .failed("The terminal lost its connection to the Mac")
        default: break
        }
        finish()
    }

    private func finish() {
        let channel = channel
        self.channel = nil
        closed = true
        outbox?.finish()
        outbox = nil
        channel?.close()
    }

    private func transmit(text: String) {
        outbox?.yield(.text(text))
    }
}
