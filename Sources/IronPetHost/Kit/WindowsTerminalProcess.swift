#if os(Windows)
import Foundation
import IronPetCore
import IronPetKit
import WinSDK

/// A pseudo-console process for `/v1/terminal` on Windows. It does what `PosixTerminalProcess` does on Linux: output goes to the socket in
/// order, `setReading(false)` stops reading so a slow client slows the process, and `hangUp()` closes the console and ends what is left
/// after 2 s.
///
/// The command is a program and its arguments. `WindowsTerminalCommand` wraps it in PowerShell or `cmd.exe` (the `terminal.windowsShell`
/// setting), which finds `claude` as `claude.cmd` and sets the console to UTF-8. The shell runs in `%USERPROFILE%` with `TERM` and
/// `COLORTERM` set, in a ConPTY (Windows 10 1809 and newer), and inside a job object with `KILL_ON_JOB_CLOSE`, so closing the terminal
/// reaches the children and grandchildren of the shell as well.
@MainActor
package final class WindowsTerminalProcess: TerminalProcess {
    package static let spawn: TerminalSpawner = { argv, cols, rows, events in
        let shell = WindowsTerminalCommand.Shell(setting: ConfigStore.shared.config.terminal.windowsShell)
        return WindowsTerminalProcess(command: argv, shell: shell, cols: cols, rows: rows, events: events)
    }

    private let core: WindowsConPty
    private var closed = false

    private init?(command: [String], shell: WindowsTerminalCommand.Shell, cols: Int, rows: Int, events: TerminalProcessEvents) {
        guard let core = WindowsConPty.start(command: command, shell: shell, cols: cols, rows: rows) else { return nil }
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

/// The three ConPTY calls. They are looked up in `kernel32.dll` when the first terminal opens, so the host starts on a Windows that lacks
/// them (before 10 1809) and such a terminal is refused with `unavailable`.
private struct ConPtyAPI {
    typealias Create = @convention(c) (COORD, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, DWORD, UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> Int32
    typealias Resize = @convention(c) (UnsafeMutableRawPointer?, COORD) -> Int32
    typealias Close = @convention(c) (UnsafeMutableRawPointer?) -> Void

    let create: Create
    let resize: Resize
    let close: Close

    static let shared: ConPtyAPI? = {
        guard let module = "kernel32.dll".withCString(encodedAs: UTF16.self, { GetModuleHandleW($0) }),
              let create = GetProcAddress(module, "CreatePseudoConsole"), let resize = GetProcAddress(module, "ResizePseudoConsole"),
              let close = GetProcAddress(module, "ClosePseudoConsole") else { return nil }
        return ConPtyAPI(create: unsafeBitCast(create, to: Create.self), resize: unsafeBitCast(resize, to: Resize.self),
                         close: unsafeBitCast(close, to: Close.self))
    }()
}

/// The pseudo-console, the pipes, the process, the job and the threads. Nothing here touches the main actor.
private final class WindowsConPty: @unchecked Sendable {
    private static let readSize = 16 << 10
    private static let grace: TimeInterval = 2
    /// `PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE`, a macro that Swift does not import.
    private static let pseudoConsoleAttribute: DWORD_PTR = 0x0002_0016

    private let api: ConPtyAPI
    private var console: UnsafeMutableRawPointer?
    /// We write the keystrokes to `input` and read the output from `output`.
    private var input: UnsafeMutableRawPointer?
    private var output: UnsafeMutableRawPointer?
    private let process: UnsafeMutableRawPointer
    private let job: UnsafeMutableRawPointer

    private let lock = NSCondition()
    /// Serializes `ResizePseudoConsole` and `ClosePseudoConsole`. The reader never takes it.
    private let consoleGate = NSLock()
    private var suspended = false
    /// Set by `hangUp()`: output is read and dropped from then on, so closing the console never waits for a full pipe.
    private var stopped = false
    private var hungUp = false
    /// The exit code once the process ended, nil before. `.some(nil)` is an end whose code could not be read.
    private var exit: Int??
    private var consoleClosed = false
    /// When the reader last got output, for the waiter that closes the console after the process ended.
    private var lastRead = Date()
    private let writes = DispatchQueue(label: "ironpet.terminal.write")

    private init(api: ConPtyAPI, console: UnsafeMutableRawPointer, input: UnsafeMutableRawPointer, output: UnsafeMutableRawPointer,
                 process: UnsafeMutableRawPointer, job: UnsafeMutableRawPointer) {
        self.api = api
        self.console = console
        self.input = input
        self.output = output
        self.process = process
        self.job = job
    }

    private static func coord(cols: Int, rows: Int) -> COORD {
        COORD(X: SHORT(TerminalWire.clamp(cols)), Y: SHORT(TerminalWire.clamp(rows)))
    }

    private static func wide(_ text: String) -> [UInt16] { Array(text.utf16) + [0] }

    /// The environment block: the host's own variables plus the terminal type, sorted by name as `CreateProcessW` asks, each name once
    /// whatever its case.
    private static func environmentBlock() -> [UInt16] {
        var variables: [String: (name: String, value: String)] = [:]
        for (name, value) in ProcessInfo.processInfo.environment where !name.isEmpty && !name.hasPrefix("=") {
            variables[name.uppercased()] = (name, value)
        }
        variables["TERM"] = ("TERM", "xterm-256color")
        variables["COLORTERM"] = ("COLORTERM", "truecolor")
        var block: [UInt16] = []
        for key in variables.keys.sorted() {
            guard let entry = variables[key] else { continue }
            block += Array("\(entry.name)=\(entry.value)".utf16) + [0]
        }
        return block + [0]
    }

    static func start(command: [String], shell: WindowsTerminalCommand.Shell, cols: Int, rows: Int) -> WindowsConPty? {
        guard let api = ConPtyAPI.shared else { return nil }
        let environment = ProcessInfo.processInfo.environment
        guard let launch = WindowsTerminalCommand.launch(argv: command, shell: shell, environment: environment) else { return nil }

        // Keystrokes go in through `inRead`, output comes out through `outWrite`. The console holds its own copies of those two ends.
        var inReadEnd: UnsafeMutableRawPointer?, inWriteEnd: UnsafeMutableRawPointer?
        var outReadEnd: UnsafeMutableRawPointer?, outWriteEnd: UnsafeMutableRawPointer?
        guard CreatePipe(&inReadEnd, &inWriteEnd, nil, 0) else { return nil }
        guard CreatePipe(&outReadEnd, &outWriteEnd, nil, 0) else {
            CloseHandle(inReadEnd); CloseHandle(inWriteEnd)
            return nil
        }
        guard let inRead = inReadEnd, let inWrite = inWriteEnd, let outRead = outReadEnd, let outWrite = outWriteEnd else { return nil }
        var created: UnsafeMutableRawPointer?
        guard api.create(coord(cols: cols, rows: rows), inRead, outWrite, 0, &created) >= 0, let pty = created else {
            for handle in [inRead, inWrite, outRead, outWrite] { CloseHandle(handle) }
            return nil
        }
        CloseHandle(inRead)
        CloseHandle(outWrite)

        func fail() -> WindowsConPty? {
            api.close(pty)
            CloseHandle(inWrite)
            CloseHandle(outRead)
            return nil
        }

        // The attribute list that hands the console to the new process.
        var listSize: SIZE_T = 0
        _ = InitializeProcThreadAttributeList(nil, 1, 0, &listSize)
        let listMemory = UnsafeMutableRawPointer.allocate(byteCount: Int(listSize), alignment: 16)
        defer { listMemory.deallocate() }
        let list = OpaquePointer(listMemory)
        guard InitializeProcThreadAttributeList(list, 1, 0, &listSize) else { return fail() }
        defer { DeleteProcThreadAttributeList(list) }
        guard UpdateProcThreadAttribute(list, 0, pseudoConsoleAttribute, pty, SIZE_T(MemoryLayout<UnsafeMutableRawPointer>.size), nil, nil) else {
            return fail()
        }

        var startup = STARTUPINFOEXW()
        startup.StartupInfo.cb = DWORD(MemoryLayout<STARTUPINFOEXW>.size)
        startup.lpAttributeList = list
        // STARTF_USESTDHANDLES with invalid handles. Without it the child inherits the host's own standard handles when they are redirected
        // (a service, a pipe, ssh), and writes there instead of into the pseudo console.
        startup.StartupInfo.dwFlags = 0x0000_0100
        startup.StartupInfo.hStdInput = INVALID_HANDLE_VALUE
        startup.StartupInfo.hStdOutput = INVALID_HANDLE_VALUE
        startup.StartupInfo.hStdError = INVALID_HANDLE_VALUE
        var commandLine = wide(launch.commandLine)
        var block = environmentBlock()
        let home = wide(environment["USERPROFILE"] ?? FileManager.default.homeDirectoryForCurrentUser.path.replacingOccurrences(of: "/", with: "\\"))
        var info = PROCESS_INFORMATION()
        // EXTENDED_STARTUPINFO_PRESENT | CREATE_SUSPENDED | CREATE_UNICODE_ENVIRONMENT. Suspended, so the job has the process before it runs.
        let flags: DWORD = 0x0008_0000 | 0x0000_0004 | 0x0000_0400
        let started: Bool = commandLine.withUnsafeMutableBufferPointer { line in
            block.withUnsafeMutableBufferPointer { env in
                home.withUnsafeBufferPointer { directory in
                    CreateProcessW(nil, line.baseAddress, nil, nil, false, flags, env.baseAddress, directory.baseAddress, &startup.StartupInfo, &info)
                }
            }
        }
        guard started else { return fail() }

        // KILL_ON_JOB_CLOSE (0x2000): the job's processes end when the host closes the handle, even if the host itself is killed.
        guard let job = CreateJobObjectW(nil, nil) else {
            TerminateProcess(info.hProcess, 1)
            CloseHandle(info.hThread); CloseHandle(info.hProcess)
            return fail()
        }
        var limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION()
        limits.BasicLimitInformation.LimitFlags = 0x0000_2000
        let limited = SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limits, DWORD(MemoryLayout<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>.size))
        guard limited, AssignProcessToJobObject(job, info.hProcess) else {
            TerminateProcess(info.hProcess, 1)
            CloseHandle(info.hThread); CloseHandle(info.hProcess); CloseHandle(job)
            return fail()
        }
        _ = ResumeThread(info.hThread)
        CloseHandle(info.hThread)
        return WindowsConPty(api: api, console: pty, input: inWrite, output: outRead, process: info.hProcess, job: job)
    }

    func resize(cols: Int, rows: Int) {
        // `ResizePseudoConsole` can wait for the output pipe to drain, and the reader takes `lock` between reads. Holding `lock` here would
        // stop the reader and the resize would wait for it for good. `consoleGate` only keeps a resize and the close apart.
        consoleGate.lock()
        defer { consoleGate.unlock() }
        lock.lock()
        let handle = consoleClosed ? nil : console
        lock.unlock()
        if let handle { _ = api.resize(handle, Self.coord(cols: cols, rows: rows)) }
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
            while offset < data.count {
                lock.lock()
                let handle = consoleClosed || stopped ? nil : input
                lock.unlock()
                guard let handle else { return }
                var written: DWORD = 0
                let done = data.withUnsafeBytes { buffer in
                    WriteFile(handle, buffer.baseAddress! + offset, DWORD(data.count - offset), &written, nil)
                }
                // A failed write means the console is gone. Keystrokes for a process that cannot read them are dropped.
                guard done, written > 0 else { return }
                offset += Int(written)
            }
        }
    }

    // MARK: Threads

    func run(output deliver: @escaping @Sendable (Data) -> Void, exited: @escaping @Sendable (Int?) -> Void) {
        let waiter = Thread { [self] in
            _ = WaitForSingleObject(process, INFINITE)
            var code: DWORD = 0
            let known = GetExitCodeProcess(process, &code)
            CloseHandle(process)
            lock.lock()
            exit = .some(known ? Int(Int32(bitPattern: code)) : nil)
            lock.broadcast()
            lock.unlock()
            // The console keeps its output pipe open until it is closed, so a process that ended on its own is followed by the close
            // that lets the reader see the end. The close can drop output that is still on its way, so it waits until the reader
            // has seen nothing for a moment, and for as long as the reader is stopped.
            while true {
                lock.lock()
                let quiet = Date().timeIntervalSince(lastRead) > 0.3 && !suspended
                let done = stopped
                lock.unlock()
                if quiet || done { break }
                Thread.sleep(forTimeInterval: 0.05)
            }
            closeConsole()
        }
        waiter.start()
        let reader = Thread { [self] in
            var buffer = [UInt8](repeating: 0, count: Self.readSize)
            while true {
                lock.lock()
                while suspended, !stopped { lock.wait() }
                let quiet = stopped
                lock.unlock()
                var count: DWORD = 0
                let read = buffer.withUnsafeMutableBytes { ReadFile(output, $0.baseAddress, DWORD(Self.readSize), &count, nil) }
                // A broken pipe is the end: the console closed. Anything else that fails also ends the reading.
                guard read else { break }
                // A read of zero bytes succeeds when the writer wrote none. It is not the end.
                if count == 0 { continue }
                lock.lock()
                lastRead = Date()
                lock.unlock()
                if !quiet { deliver(Data(buffer.prefix(Int(count)))) }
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
            CloseHandle(output)
            output = nil
            lock.unlock()
        }
        reader.start()
    }

    /// `ClosePseudoConsole` once. It sends the close event to the programs on the console and, on older builds, waits until the output pipe
    /// is empty, so it never runs with a reader that has stopped.
    private func closeConsole() {
        lock.lock()
        guard !consoleClosed, let handle = console else { return lock.unlock() }
        consoleClosed = true
        lock.unlock()
        consoleGate.lock()
        api.close(handle)
        consoleGate.unlock()
        lock.lock()
        console = nil
        if let input {
            CloseHandle(input)
            self.input = nil
        }
        lock.unlock()
    }

    // MARK: Closing

    /// Closes the console, which tells its programs to end, and kills what is left of the job after the grace period. The shell and
    /// every process it started are in the job. Returns at once: the waiting happens on a thread of its own.
    func hangUp() {
        lock.lock()
        guard !hungUp else { return lock.unlock() }
        hungUp = true
        stopped = true
        lock.broadcast()
        lock.unlock()
        let hangup = Thread { [self] in
            closeConsole()
            let deadline = Date().addingTimeInterval(Self.grace)
            while Date() < deadline, activeProcesses() > 0 { Thread.sleep(forTimeInterval: 0.05) }
            // Whatever is still alive after the grace period. Closing the last handle to the job would end it too, and does if the host dies.
            TerminateJobObject(job, 1)
            CloseHandle(job)
        }
        hangup.start()
    }

    private func activeProcesses() -> Int {
        var accounting = JOBOBJECT_BASIC_ACCOUNTING_INFORMATION()
        guard QueryInformationJobObject(job, JobObjectBasicAccountingInformation, &accounting, DWORD(MemoryLayout<JOBOBJECT_BASIC_ACCOUNTING_INFORMATION>.size), nil) else { return 0 }
        return Int(accounting.ActiveProcesses)
    }
}
#endif
