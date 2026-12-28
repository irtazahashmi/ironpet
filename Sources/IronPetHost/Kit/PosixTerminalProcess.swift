#if os(Linux)
import Foundation
import Glibc
import IronPetCore
import IronPetKit

/// A pseudo-terminal process for `/v1/terminal` on Linux. It does what `MacTerminalProcess` does on a Mac: the command runs through
/// `/usr/bin/env` on the login shell's PATH with `TERM=xterm-256color`, output goes to the socket in order, `setReading(false)` stops
/// reading so a slow client slows the process, and `hangUp()` sends SIGHUP to everything on the terminal and SIGKILL after 2 s.
///
/// Swift cannot call `fork`, so the child is made with `posix_spawn`: `POSIX_SPAWN_SETSID` gives it a session of its own, and opening
/// the slave side as its standard input makes the terminal its controlling terminal.
@MainActor
package final class PosixTerminalProcess: TerminalProcess {
    package static let spawn: TerminalSpawner = { argv, cols, rows, events in
        guard let first = argv.first, !first.isEmpty else { return nil }
        return PosixTerminalProcess(command: argv, cols: cols, rows: rows, events: events)
    }

    private let core: PosixPty
    private var closed = false

    private init?(command: [String], cols: Int, rows: Int, events: TerminalProcessEvents) {
        guard let core = PosixPty.start(command: command, cols: cols, rows: rows) else { return nil }
        self.core = core
        // The reader hands output and the exit to the main actor in the order it read them.
        core.run(
            output: { data in DispatchQueue.main.async { MainActor.assumeIsolated { events.output(data) } } },
            exited: { status in DispatchQueue.main.async { MainActor.assumeIsolated { events.exited(status) } } })
    }

    package func write(_ data: Data) { if !closed { core.write(data) } }
    package func resize(cols: Int, rows: Int) { if !closed { core.resize(cols: cols, rows: rows) } }
    package func setReading(_ on: Bool) { if !closed { core.setReading(on) } }

    package func hangUp() {
        guard !closed else { return }
        closed = true
        core.hangUp()
    }

    deinit {
        // A process object that goes away without a hang-up still ends its process.
        core.hangUp()
    }
}

/// The descriptor, the child and the threads. Nothing here touches the main actor.
private final class PosixPty: @unchecked Sendable {
    private static let readSize = 16 << 10
    private static let grace: TimeInterval = 2

    private let pid: pid_t
    private let master: Int32
    private let lock = NSCondition()
    private var suspended = false
    private var stopped = false
    private var hungUp = false
    /// Set by the thread that waits for the child: the exit status, nil for a signal.
    private var exit: Int??
    /// Set under `lock` when the reader closes `master`. A write or resize that comes later does nothing, so a reused descriptor number is never touched.
    private var masterClosed = false
    private let writes = DispatchQueue(label: "ironpet.terminal.write")

    private init(pid: pid_t, master: Int32) {
        self.pid = pid
        self.master = master
    }

    static func start(command: [String], cols: Int, rows: Int) -> PosixPty? {
        // Glibc's Swift module does not import `posix_openpt` and its companions. The multiplexer device and two ioctls do the same:
        // TIOCSPTLCK (0x40045431) unlocks the slave and TIOCGPTN (0x80045430) gives its number. The devpts mount needs no `grantpt`.
        let master = open("/dev/ptmx", O_RDWR | O_NOCTTY | O_CLOEXEC)
        guard master >= 0 else { return nil }
        var unlock: Int32 = 0
        var number: UInt32 = 0
        guard ioctl(master, 0x4004_5431, &unlock) == 0, ioctl(master, 0x8004_5430, &number) == 0 else { close(master); return nil }
        let slave = "/dev/pts/\(number)"
        setSize(master, cols: cols, rows: rows)

        var actions = posix_spawn_file_actions_t()
        var attributes = posix_spawnattr_t()
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawn_file_actions_addopen(&actions, 0, slave, O_RDWR, 0)
        posix_spawn_file_actions_adddup2(&actions, 0, 1)
        posix_spawn_file_actions_adddup2(&actions, 0, 2)
        // POSIX_SPAWN_SETSID is 0x80 in glibc.
        // Every signal the host changed goes back to its default in the child.
        var defaults = sigset_t()
        sigfillset(&defaults)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var none = sigset_t()
        sigemptyset(&none)
        posix_spawnattr_setsigmask(&attributes, &none)
        _ = posix_spawnattr_setflags(&attributes, Int16(0x80 | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

        // The command runs in the home folder, through `/usr/bin/env`, which finds it on the login shell's PATH. No shell parses it.
        let arguments = ["/bin/sh", "-c", "cd \"$HOME\" 2>/dev/null; exec /usr/bin/env \"$@\"", "sh"] + command
        var environment = ProcessInfo.processInfo.environment.filter { $0.key != "PATH" && $0.key != "TERM" }
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        environment["PATH"] = LoginShell.path
        let argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        guard posix_spawn(&pid, "/bin/sh", &actions, &attributes, argv, envp) == 0 else { close(master); return nil }
        _ = fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK)
        return PosixPty(pid: pid, master: master)
    }

    private static func setSize(_ fd: Int32, cols: Int, rows: Int) {
        var size = winsize(ws_row: UInt16(TerminalWire.clamp(rows)), ws_col: UInt16(TerminalWire.clamp(cols)), ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(fd, UInt(TIOCSWINSZ), &size)
    }

    func resize(cols: Int, rows: Int) {
        lock.lock()
        if !masterClosed { Self.setSize(master, cols: cols, rows: rows) }
        lock.unlock()
    }

    func setReading(_ on: Bool) {
        lock.lock()
        suspended = !on
        lock.broadcast()
        lock.unlock()
    }

    func write(_ data: Data) {
        writes.async { [self] in
            var offset = 0
            var waited = 0
            while offset < data.count {
                // The descriptor is non-blocking, so holding the lock around the call is short and keeps the reader from closing it midway.
                lock.lock()
                let written = masterClosed ? -1 : data.withUnsafeBytes { Glibc.write(master, $0.baseAddress! + offset, data.count - offset) }
                let closed = masterClosed
                let error = errno
                lock.unlock()
                if closed { return }
                if written > 0 {
                    offset += written
                } else if error == EAGAIN, waited < 100 {
                    // The process is not reading its input. Keystrokes wait up to a second, then are dropped.
                    waited += 1
                    usleep(10_000)
                } else if error != EINTR {
                    return
                }
            }
        }
    }

    // MARK: Threads

    func run(output: @escaping @Sendable (Data) -> Void, exited: @escaping @Sendable (Int?) -> Void) {
        let waiter = Thread { [self] in
            var status: Int32 = 0
            var result: pid_t
            repeat { result = waitpid(pid, &status, 0) } while result < 0 && errno == EINTR
            let code: Int? = result == pid && (status & 0x7f) == 0 ? Int((status >> 8) & 0xff) : nil
            lock.lock()
            exit = .some(code)
            lock.broadcast()
            lock.unlock()
        }
        waiter.start()
        let reader = Thread { [self] in
            var buffer = [UInt8](repeating: 0, count: Self.readSize)
            var descriptor = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
            var done = false
            while !done {
                lock.lock()
                while suspended, !stopped { lock.wait() }
                let quit = stopped
                let ended = exit != nil
                lock.unlock()
                if quit { break }
                let ready = poll(&descriptor, 1, 50)
                if ready > 0 {
                    let count = read(master, &buffer, buffer.count)
                    if count > 0 {
                        output(Data(buffer.prefix(count)))
                    } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
                        // The slave side is closed (EIO on Linux). The waiter reports the status.
                        done = true
                    }
                } else if ready == 0, ended {
                    // The child is gone and nothing is left to read. A background job may still hold the terminal.
                    done = true
                }
            }
            // The output the process wrote before it ended is read first, so the person sees its last words.
            while true {
                let count = read(master, &buffer, buffer.count)
                guard count > 0 else { break }
                output(Data(buffer.prefix(count)))
            }
            lock.lock()
            let quit = stopped
            var waited = 0
            while exit == nil, !quit, waited < 20 {
                _ = lock.wait(until: Date().addingTimeInterval(0.1))
                waited += 1
            }
            let status = exit ?? nil
            lock.unlock()
            if !quit { exited(status) }
            lock.lock()
            masterClosed = true
            close(master)
            lock.unlock()
        }
        reader.start()
    }

    // MARK: Closing

    func hangUp() {
        lock.lock()
        guard !hungUp else { return lock.unlock() }
        hungUp = true
        stopped = true
        lock.broadcast()
        lock.unlock()
        let group = pid
        PosixHangup.hangUp(group: group, grace: Self.grace)
    }
}

/// Ends what a terminal started, the way a closing terminal does: SIGHUP first, SIGKILL after a grace period for what is still alive.
/// The members are the processes of the child's session, which the child leads, and of its process group. A process that left with
/// `setsid` has a session of its own and keeps running. A process is signalled again only if its pid and start time still match.
private enum PosixHangup {
    struct Member: Hashable {
        var pid: pid_t
        var start: UInt64
    }

    /// Every process on the machine with its group, session and start time, from `/proc`.
    static func processes() -> [(member: Member, group: pid_t, session: pid_t)] {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: "/proc") else { return [] }
        var found: [(Member, pid_t, pid_t)] = []
        for entry in entries {
            guard let pid = pid_t(entry), pid > 1, let text = try? String(contentsOfFile: "/proc/\(entry)/stat", encoding: .utf8),
                  let close = text.lastIndex(of: ")") else { continue }
            // After the name: state, ppid, pgrp, session, tty_nr, ... start time is the 20th field after the name.
            let fields = text[text.index(after: close)...].split(separator: " ")
            guard fields.count > 19, let group = pid_t(fields[2]), let session = pid_t(fields[3]), let start = UInt64(fields[19]) else { continue }
            found.append((Member(pid: pid, start: start), group, session))
        }
        return found
    }

    static func members(group: pid_t) -> [Member] {
        processes().filter { $0.member.pid != getpid() && ($0.session == group || $0.group == group) }.map(\.member)
    }

    static func hangUp(group: pid_t, grace: TimeInterval) {
        let snapshot = members(group: group)
        guard !snapshot.isEmpty else { return }
        killpg(group, SIGHUP)
        for member in snapshot { kill(member.pid, SIGHUP) }
        let killer = Thread {
            Thread.sleep(forTimeInterval: grace)
            let live = Set(processes().map(\.member))
            for member in snapshot where live.contains(member) { kill(member.pid, SIGKILL) }
        }
        killer.start()
    }
}
#endif
