import AppKit
import SwiftTerm
@testable import IronPet
@testable import IronPetMacServer

/// Owns the windows and terminal views a test creates and takes them all down in `tearDown`, so no test leaves a window, a terminal
/// buffer or a process behind for the tests that follow. The whole IronPetTests run shares one process, and `HugeTranscriptTests`
/// measures its memory.
@MainActor
final class TerminalTestRig {
    private var windows: [NSWindow] = []
    private var views: [LocalProcessTerminalView] = []

    /// Remembers a window, and every terminal view in it, for `cleanUp`.
    @discardableResult func track(_ window: NSWindow) -> NSWindow {
        windows.append(window)
        return window
    }

    @discardableResult func track(_ view: LocalProcessTerminalView) -> LocalProcessTerminalView {
        views.append(view)
        return view
    }

    private func terminals(in view: NSView) -> [LocalProcessTerminalView] {
        (view as? LocalProcessTerminalView).map { [$0] } ?? view.subviews.flatMap { terminals(in: $0) }
    }

    /// Counts finished hang-ups from the background queue they report on.
    private final class Pending: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.lock(); count += 1; lock.unlock() }
        func done() { lock.lock(); count -= 1; lock.unlock() }
        var isEmpty: Bool { lock.lock(); defer { lock.unlock() }; return count == 0 }
    }

    /// Ends every process that is still running, waits until each hang-up has finished its SIGKILL step, then closes the windows and
    /// drops the views. A view whose process already ended, or whose test or card already terminated it, is skipped: `shellPid` stays
    /// set after the exit, so signalling it could reach an unrelated process group that reused the number.
    func cleanUp() async {
        var all = views
        for window in windows { if let content = window.contentView { all += terminals(in: content) } }
        var seen = Set<ObjectIdentifier>()
        let pending = Pending()
        var groups: [pid_t] = []
        for view in all where seen.insert(ObjectIdentifier(view)).inserted {
            guard let process = view.process, process.running, process.shellPid > 1, ProcessGroupHangup.isAlive(group: process.shellPid) else { continue }
            let group = process.shellPid
            let tty = ProcessGroupHangup.slaveDevice(master: process.childfd)
            pending.add()
            ProcessGroupHangup.hangUp(group: group, tty: tty, grace: 0.3) { pending.done() }
            view.terminate()
            groups.append(group)
        }
        let end = Date().addingTimeInterval(5)
        while Date() < end, !pending.isEmpty || groups.contains(where: { ProcessGroupHangup.isAlive(group: $0) }) {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        for window in windows {
            // ARC owns the window; a close that also released it would free it twice.
            window.isReleasedWhenClosed = false
            window.contentView = nil
            window.orderOut(nil)
            window.close()
        }
        windows.removeAll()
        views.removeAll()
        // Lets SwiftUI and AppKit release what the windows held.
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    }
}
