import XCTest
import IronPetKit
import SwiftTerm
import SwiftUI
@testable import IronPet
@testable import IronPetMacServer

@MainActor
final class DashboardTerminalTests: XCTestCase {
    private let rig = TerminalTestRig()

    override func tearDown() async throws { await rig.cleanUp() }

    func testTheLaunchRunsTheArgvThroughEnvWithoutAShell() throws {
        let launch = try XCTUnwrap(DashboardTerminalLaunch(command: ["hc", "attach", "t5; rm -rf /"]))
        XCTAssertEqual(launch.executable, "/usr/bin/env")
        XCTAssertEqual(launch.arguments, ["hc", "attach", "t5; rm -rf /"])
        XCTAssertNil(DashboardTerminalLaunch(command: []))
        XCTAssertNil(DashboardTerminalLaunch(command: [""]))
    }

    func testTheEnvironmentCarriesTheGivenPathOnce() {
        let environment = DashboardTerminalLaunch.environment(path: "/opt/x/bin")
        XCTAssertEqual(environment.filter { $0.hasPrefix("PATH=") }, ["PATH=/opt/x/bin"])
        XCTAssertTrue(environment.contains { $0.hasPrefix("TERM=") })
    }

    // S4: a child that ignores SIGHUP survives the hang-up and is gone after the grace period.
    func testAChildThatIgnoresHangUpIsKilledAfterTheGracePeriod() async throws {
        let view = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        rig.track(view)
        view.startProcess(executable: "/bin/sh", args: ["-c", "trap '' HUP; sleep 60 & wait"], environment: nil, currentDirectory: NSTemporaryDirectory())
        let group = view.process.shellPid
        XCTAssertGreaterThan(group, 1)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(ProcessGroupHangup.isAlive(group: group))

        let finished = expectation(description: "the grace period ended")
        ProcessGroupHangup.hangUp(group: group, grace: 0.5) { finished.fulfill() }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(ProcessGroupHangup.isAlive(group: group), "SIGHUP alone does not stop a child that ignores it")
        await fulfillment(of: [finished], timeout: 3)

        var gone = false
        for _ in 0..<40 where !gone {
            gone = !ProcessGroupHangup.isAlive(group: group)
            if !gone { try await Task.sleep(nanoseconds: 50_000_000) }
        }
        XCTAssertTrue(gone, "nothing of the process group is left")
    }

    // The members of a terminal are the processes on its tty, not only its group: an interactive shell gives a job a group of its own.
    func testTheTerminalMembersIncludeAJobInAnotherGroupButNotAProcessThatLeftWithSetsid() async throws {
        let view = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        rig.track(view)
        view.startProcess(executable: "/bin/zsh", args: ["-f", "-i"], environment: nil, currentDirectory: NSTemporaryDirectory())
        let leader = view.process.shellPid
        let device = try XCTUnwrap(ProcessGroupHangup.slaveDevice(master: view.process.childfd))
        try await Task.sleep(nanoseconds: 800_000_000)
        view.send(txt: "sleep 4721 &\r")
        view.send(txt: "(perl -MPOSIX -e 'POSIX::setsid(); exec \"sleep\", \"4722\"' &)\r")
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let members = ProcessGroupHangup.members(onTTY: device).map(\.pid)
        XCTAssertTrue(members.contains(leader))
        XCTAssertGreaterThan(members.count, 1, "the background sleep is a member although its group is not the leader's")
        func pids(_ name: String) -> [pid_t] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
            process.arguments = ["-f", name]
            let pipe = Pipe()
            process.standardOutput = pipe
            try? process.run()
            process.waitUntilExit()
            return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").compactMap { pid_t($0) }
        }
        let job = try XCTUnwrap(pids("sleep 4721").first)
        let detached = try XCTUnwrap(pids("sleep 4722").first)
        XCTAssertTrue(members.contains(job))
        XCTAssertFalse(members.contains(detached), "a process that left the terminal with setsid is not a member")
        ProcessGroupHangup.hangUp(group: leader, tty: device, grace: 0.3)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertNotEqual(kill(job, 0), 0, "the job was hung up")
        XCTAssertEqual(kill(detached, 0), 0, "the detached process keeps running")
        kill(detached, SIGKILL)
        view.terminate()
    }

    func testAChildThatHonoursHangUpEndsWithoutTheKill() async throws {
        let view = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        rig.track(view)
        view.startProcess(executable: "/bin/sh", args: ["-c", "sleep 60 & wait"], environment: nil, currentDirectory: NSTemporaryDirectory())
        let group = view.process.shellPid
        try await Task.sleep(nanoseconds: 300_000_000)
        ProcessGroupHangup.hangUp(group: group, grace: 5)
        var gone = false
        for _ in 0..<40 where !gone {
            gone = !ProcessGroupHangup.isAlive(group: group)
            if !gone { try await Task.sleep(nanoseconds: 50_000_000) }
        }
        XCTAssertTrue(gone)
    }
}

/// S1 and S5 in a real window: the card draws live output, a keystroke reaches the process, and a resize reaches `stty size`.
/// With `IRONPET_TERMINAL_SHOTS` set to a folder, the test also writes screenshots there.
@MainActor
final class DashboardTerminalCardTests: XCTestCase {
    private let rig = TerminalTestRig()

    override func tearDown() async throws { await rig.cleanUp() }

    private func find(_ view: NSView) -> LocalProcessTerminalView? {
        if let found = view as? LocalProcessTerminalView { return found }
        for sub in view.subviews { if let found = find(sub) { return found } }
        return nil
    }

    private func text(_ view: LocalProcessTerminalView) -> String {
        String(decoding: view.getTerminal().getBufferAsData(), as: UTF8.self)
    }

    private func wait(_ seconds: TimeInterval, until condition: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !condition() { try? await Task.sleep(nanoseconds: 50_000_000) }
    }

    private func shot(_ host: NSView, _ name: String) {
        guard let folder = ProcessInfo.processInfo.environment["IRONPET_TERMINAL_SHOTS"],
              let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
    }

    /// The last line of the buffer that is `<rows> <cols>`, which is what `stty size` prints.
    private func sttySize(_ view: LocalProcessTerminalView) -> (rows: Int, cols: Int)? {
        for line in text(view).split(whereSeparator: \.isNewline).reversed() {
            let words = line.split(separator: " ")
            if words.count == 2, let rows = Int(words[0]), let cols = Int(words[1]) { return (rows, cols) }
        }
        return nil
    }

    func testTheCardShowsLiveOutputTakesKeystrokesAndFollowsItsSize() async throws {
        let node = DashboardNode(type: "terminal", height: 300, command: ["sh"], approved: true)
        let host = NSHostingView(rootView: DashboardTerminalView.card(node, scale: 1).frame(maxWidth: .infinity))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        rig.track(window)
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()

        let terminal = try XCTUnwrap(find(host))
        await wait(5) { terminal.process.shellPid > 1 }
        // S1: what is typed reaches the process, and its output is drawn.
        terminal.send(txt: "echo ready-from-pty\r")
        await wait(5) { self.text(terminal).components(separatedBy: "ready-from-pty").count > 2 }
        XCTAssertGreaterThan(text(terminal).components(separatedBy: "ready-from-pty").count, 2, "the typed line and its output: \(text(terminal))")

        // S5: the process sees the size of the view.
        terminal.send(txt: "stty size\r")
        await wait(5) { self.sttySize(terminal) != nil }
        let before = try XCTUnwrap(sttySize(terminal))
        XCTAssertEqual(before.cols, terminal.getTerminal().cols)
        XCTAssertEqual(before.rows, terminal.getTerminal().rows)
        shot(host, "terminal-live")

        window.setContentSize(NSSize(width: 900, height: 300))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 300)
        host.layoutSubtreeIfNeeded()
        await wait(3) { terminal.getTerminal().cols != before.cols }
        terminal.send(txt: "clear; stty size\r")
        await wait(5) { self.sttySize(terminal).map { $0.cols != before.cols } ?? false }
        let after = try XCTUnwrap(sttySize(terminal))
        XCTAssertGreaterThan(after.cols, before.cols, "more columns in a wider card: \(before) then \(after)")
        XCTAssertEqual(after.cols, terminal.getTerminal().cols)
        shot(host, "terminal-resized")
        print("stty size before resize: \(before.rows) \(before.cols); after: \(after.rows) \(after.cols)")
    }

    func testTheProcessGroupEndsWhenTheCardGoesAway() async throws {
        let node = DashboardTerminalView.card(DashboardNode(type: "terminal", command: ["sh", "-c", "trap '' HUP; sleep 60 & wait"], approved: true), scale: 1)
        let host = NSHostingView(rootView: AnyView(node.frame(width: 400, height: 200)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        rig.track(window)
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        let terminal = try XCTUnwrap(find(host))
        await wait(2) { terminal.process.shellPid > 1 }
        let group = terminal.process.shellPid
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertTrue(ProcessGroupHangup.isAlive(group: group))
        host.rootView = AnyView(EmptyView())
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(ProcessGroupHangup.isAlive(group: group), "the sleep ignores SIGHUP, so it outlives the hang-up until the SIGKILL")
        await wait(5) { !ProcessGroupHangup.isAlive(group: group) }
        XCTAssertFalse(ProcessGroupHangup.isAlive(group: group), "closing the card ends the group, a child that ignores SIGHUP included")
    }

    // S2: a command outside the approved prefixes draws a card that says so and starts nothing.
    func testAnUnapprovedTerminalDrawsTheNeedsApprovalCard() throws {
        let node = DashboardNode(type: "terminal", command: ["zsh"], approved: false)
        let view = DashboardNodeView(node: node, onAction: { _ in })
            .environment(\.dashboardTerminal) { _ in AnyView(Text("the terminal view must not be built")) }
            .padding(16).frame(width: 480, alignment: .leading)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        rig.track(window)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertNil(find(host), "no terminal view exists for a command that is not approved")
        shot(host, "terminal-needs-approval")
    }
}
