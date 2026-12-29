import Foundation
import IronPetCore
import IronPetKit
import SwiftTerm

/// The argv a terminal starts. The command runs through `/usr/bin/env`, which finds it on the login shell's PATH. No shell parses it.
package struct DashboardTerminalLaunch: Equatable {
    package var executable: String
    package var arguments: [String]

    package init?(command: [String]) {
        guard let first = command.first, !first.isEmpty else { return nil }
        executable = "/usr/bin/env"
        arguments = command
    }

    package static func environment(path: String) -> [String] {
        var variables = Terminal.getEnvironmentVariables(termName: "xterm-256color").filter { !$0.hasPrefix("PATH=") }
        variables.append("PATH=\(path)")
        return variables
    }
}

/// A pseudo-terminal process that a phone's terminal socket drives. The process is the same one the Mac's own card starts
/// (`DashboardTerminalLaunch`), and it ends the same way (`ProcessGroupHangup`). Unlike `LocalProcessTerminalView`, this reads the
/// descriptor itself, so `setReading(false)` can stop reading and let a slow phone slow the process.
@MainActor
package final class MacTerminalProcess: TerminalProcess {
    /// Bytes read from the pseudo-terminal in one go. A frame on the wire is never larger.
    private nonisolated static let readSize = 16 << 10

    private let group: pid_t
    private let tty: dev_t?
    private let fd: Int32
    private let events: TerminalProcessEvents
    private let readSource: DispatchSourceRead
    private let exitSource: DispatchSourceProcess
    private let writes = DispatchQueue(label: "ironpet.terminal.write")
    private var suspended = false
    private var closed = false
    private var reported = false

    package static let spawn: TerminalSpawner = { argv, cols, rows, events in
        guard let launch = DashboardTerminalLaunch(command: argv) else { return nil }
        return MacTerminalProcess(launch: launch, cols: cols, rows: rows, events: events)
    }

    private init?(launch: DashboardTerminalLaunch, cols: Int, rows: Int, events: TerminalProcessEvents) {
        var size = winsize(ws_row: UInt16(TerminalWire.clamp(rows)), ws_col: UInt16(TerminalWire.clamp(cols)), ws_xpixel: 0, ws_ypixel: 0)
        let environment = DashboardTerminalLaunch.environment(path: LoginShell.path)
        guard let (pid, master) = PseudoTerminalHelpers.fork(andExec: launch.executable, args: [launch.executable] + launch.arguments,
                                                              env: environment, currentDirectory: NSHomeDirectory(), desiredWindowSize: &size) else { return nil }
        group = pid
        fd = master
        tty = ProcessGroupHangup.slaveDevice(master: master)
        self.events = events
        _ = fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK)
        // One serial queue for both sources, so the last reads after an exit cannot overtake a read that is still being handled.
        let queue = DispatchQueue(label: "ironpet.terminal.read", qos: .userInitiated)
        readSource = DispatchSource.makeReadSource(fileDescriptor: master, queue: queue)
        exitSource = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        readSource.setEventHandler { [weak self] in self?.readAvailable() }
        // The descriptor closes only after both sources are cancelled, so a read never meets a reused number.
        let open = DispatchGroup()
        open.enter(); open.enter()
        readSource.setCancelHandler { open.leave() }
        exitSource.setCancelHandler { open.leave() }
        open.notify(queue: .global(qos: .utility)) { close(master) }
        exitSource.setEventHandler { [weak self] in self?.processExited() }
        readSource.resume()
        exitSource.resume()
    }

    // MARK: Reading

    /// Runs on the source's queue. Output goes to the main actor in the order it was read.
    private nonisolated func readAvailable() {
        var buffer = [UInt8](repeating: 0, count: Self.readSize)
        let count = read(fd, &buffer, buffer.count)
        if count > 0 {
            let data = Data(buffer.prefix(count))
            DispatchQueue.main.async { MainActor.assumeIsolated { self.deliver(data) } }
        } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
            // The other side closed. The exit source reports the status.
            readSource.cancel()
        }
    }

    private func deliver(_ data: Data) {
        guard !closed else { return }
        events.output(data)
    }

    /// Runs on the source's queue. The output the process wrote before it ended is read first, so the phone sees its last words.
    private nonisolated func processExited() {
        var buffer = [UInt8](repeating: 0, count: Self.readSize)
        while true {
            let count = read(fd, &buffer, buffer.count)
            guard count > 0 else { break }
            let data = Data(buffer.prefix(count))
            DispatchQueue.main.async { MainActor.assumeIsolated { self.deliver(data) } }
        }
        var status: Int32 = 0
        let reaped = waitpid(group, &status, WNOHANG) == group
        let code: Int? = reaped && (status & 0x7f) == 0 ? Int((status >> 8) & 0xff) : nil
        DispatchQueue.main.async { MainActor.assumeIsolated { self.report(code) } }
    }

    private func report(_ status: Int?) {
        guard !closed, !reported else { return }
        reported = true
        events.exited(status)
    }

    package func setReading(_ on: Bool) {
        guard !closed else { return }
        if on, suspended {
            suspended = false
            readSource.resume()
        } else if !on, !suspended {
            suspended = true
            readSource.suspend()
        }
    }

    // MARK: Input

    package func write(_ data: Data) {
        guard !closed else { return }
        let fd = fd
        writes.async {
            var offset = 0
            var waited = 0
            while offset < data.count {
                let written = data.withUnsafeBytes { raw in Darwin.write(fd, raw.baseAddress! + offset, data.count - offset) }
                if written > 0 {
                    offset += written
                } else if errno == EAGAIN, waited < 100 {
                    // The process is not reading its input. Keystrokes wait up to a second, then are dropped.
                    waited += 1
                    usleep(10_000)
                } else if errno != EINTR {
                    return
                }
            }
        }
    }

    package func resize(cols: Int, rows: Int) {
        guard !closed else { return }
        var size = winsize(ws_row: UInt16(TerminalWire.clamp(rows)), ws_col: UInt16(TerminalWire.clamp(cols)), ws_xpixel: 0, ws_ypixel: 0)
        _ = PseudoTerminalHelpers.setWinSize(masterPtyDescriptor: fd, windowSize: &size)
    }

    // MARK: Closing

    package func hangUp() {
        guard !closed else { return }
        closed = true
        // A suspended source must be resumed before it is cancelled.
        if suspended { readSource.resume(); suspended = false }
        let group = group
        ProcessGroupHangup.hangUp(group: group, tty: tty) { [readSource, exitSource] in
            // After the SIGKILL step nothing of the terminal is left. The shell is reaped, so it does not stay a zombie.
            Self.reap(group)
            readSource.cancel()
            exitSource.cancel()
        }
    }

    deinit {
        // A process object that goes away without a hang-up still ends its process.
        if !closed {
            ProcessGroupHangup.hangUp(group: group, tty: tty) { [readSource, exitSource, group] in
                Self.reap(group)
                readSource.cancel()
                exitSource.cancel()
            }
        }
    }

    /// Waits up to a second for the killed shell to be collectable, then collects it.
    private nonisolated static func reap(_ pid: pid_t) {
        var status: Int32 = 0
        for _ in 0..<100 {
            let result = waitpid(pid, &status, WNOHANG)
            if result != 0 { return }
            usleep(10_000)
        }
    }
}
