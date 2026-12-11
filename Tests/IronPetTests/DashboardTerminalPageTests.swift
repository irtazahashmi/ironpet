import XCTest
import IronPetKit
import SwiftTerm
import SwiftUI
@testable import IronPetCore
@testable import IronPet

/// S1, S2, S4 and S5 through the app's own wiring: a real `DashboardsAPI` runs the script, and a real `DashboardPage` draws the view
/// and the card. With `IRONPET_TERMINAL_SHOTS` set, screenshots and `pgrep` output go to that folder.
@MainActor
final class DashboardTerminalPageTests: XCTestCase {
    private var root: URL!
    private var out: String?
    private let rig = TerminalTestRig()

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-terminal-page-\(UUID().uuidString)")
        out = ProcessInfo.processInfo.environment["IRONPET_TERMINAL_SHOTS"]
    }

    override func tearDown() async throws {
        await rig.cleanUp()
        try? FileManager.default.removeItem(at: root)
    }

    private let script = """
        export default {
          view(ctx) {
            return Column([
              Text("Terminal test", { style: "title" }),
              ctx.data.show === false ? Text("card closed") : Terminal({ command: ["zsh", "-f"], height: 220 }),
              ctx.data.show === false ? Text("second card closed") : Terminal({ command: ["sh", "-c", "trap '' HUP; sleep 4713 & wait"], height: 60 }),
              Terminal({ command: ["bash", "-l"], height: 100 }),
            ]);
          }
        };
        """

    private func find(_ view: NSView) -> LocalProcessTerminalView? {
        if let found = view as? LocalProcessTerminalView { return found }
        for sub in view.subviews { if let found = find(sub) { return found } }
        return nil
    }

    private func all(_ view: NSView) -> [LocalProcessTerminalView] {
        (view as? LocalProcessTerminalView).map { [$0] } ?? view.subviews.flatMap { all($0) }
    }

    private func text(_ view: LocalProcessTerminalView) -> String { String(decoding: view.getTerminal().getBufferAsData(), as: UTF8.self) }

    private func wait(_ seconds: TimeInterval, until condition: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !condition() { try? await Task.sleep(nanoseconds: 50_000_000) }
    }

    private func shot(_ host: NSView, _ name: String) {
        guard let out, let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out).appendingPathComponent("\(name).png"))
    }

    private func pgrep(_ pattern: String, _ label: String) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-fl", pattern]
        let pipe = Pipe()
        process.standardOutput = pipe
        try? process.run()
        process.waitUntilExit()
        let found = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(separator: "\n").filter { !$0.contains("pgrep") }.joined(separator: "\n")
        let line = "$ pgrep -fl \"\(pattern)\"   # \(label)\n\(found.isEmpty ? "(no process)" : found)\n"
        if let out, label != "poll" {
            try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
            let file = URL(fileURLWithPath: out).appendingPathComponent("pgrep.txt")
            let old = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            try? (old + line + "\n").write(to: file, atomically: true, encoding: .utf8)
        }
        return found
    }

    private func sttySize(_ view: LocalProcessTerminalView) -> (rows: Int, cols: Int)? {
        for line in text(view).split(whereSeparator: \.isNewline).reversed() {
            let words = line.split(separator: " ")
            if words.count == 2, let rows = Int(words[0]), let cols = Int(words[1]) { return (rows, cols) }
        }
        return nil
    }

    private func page(_ api: DashboardsAPI, width: CGFloat) -> (NSWindow, NSHostingView<AnyView>) {
        let view = AnyView(DashboardPage(id: "term", dashboards: api, onOpenChat: {}, pickingIcon: .constant(nil)).frame(maxWidth: .infinity, maxHeight: .infinity))
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 640), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        rig.track(window)
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    func testTheDashboardPageOpensTypesResizesAndHangsUp() async throws {
        let api = DashboardsAPI(store: DashboardStore(paths: DashboardPaths(root: root), watch: false), sources: .init())
        _ = try api.create(CreateDashboardRequest(id: "term", title: "Terminal test", icon: "terminal", color: "teal",
                                                  capabilities: DashboardCapabilities(terminal: ["zsh", "sh -c"]), script: script))
        // Before approval nothing starts.
        var (window, host) = page(api, width: 700)
        await wait(2) { self.find(host) != nil }
        XCTAssertNil(find(host), "no process before the user approves")
        shot(host, "page-before-approval")
        _ = pgrep("zsh -f", "before approval")
        host.rootView = AnyView(EmptyView())

        try api.approve("term")
        (window, host) = page(api, width: 700)
        await wait(8) { self.find(host) != nil }
        let terminal = try XCTUnwrap(find(host), "the approved zsh card appears")
        await wait(5) { terminal.process.shellPid > 1 }

        // S1: typing reaches the process, output is drawn.
        // 4711 ignores SIGHUP in a job group of its own. 4716 leaves the terminal with setsid, like a tmux server.
        terminal.send(txt: "echo ready-from-the-page; trap '' HUP; sleep 4711 &\r")
        try await Task.sleep(nanoseconds: 300_000_000)
        terminal.send(txt: "(perl -MPOSIX -e 'POSIX::setsid(); exec \"sleep\", \"4716\"' &)\r")
        await wait(5) { self.text(terminal).components(separatedBy: "ready-from-the-page").count > 2 }
        XCTAssertGreaterThan(text(terminal).components(separatedBy: "ready-from-the-page").count, 2)
        // S5: the process sees the card's size.
        terminal.send(txt: "stty size\r")
        await wait(5) { self.sttySize(terminal) != nil }
        let before = try XCTUnwrap(sttySize(terminal))
        shot(host, "page-live")
        XCTAssertFalse(pgrep("sleep 4711", "card open").isEmpty)
        XCTAssertFalse(pgrep("sleep 4713", "card open, second card").isEmpty)

        window.setContentSize(NSSize(width: 1000, height: 640))
        host.frame = NSRect(x: 0, y: 0, width: 1000, height: 640)
        host.layoutSubtreeIfNeeded()
        await wait(3) { terminal.getTerminal().cols != before.cols }
        terminal.send(txt: "clear; stty size\r")
        await wait(5) { self.sttySize(terminal).map { $0.cols != before.cols } ?? false }
        let after = try XCTUnwrap(sttySize(terminal))
        XCTAssertGreaterThan(after.cols, before.cols)
        shot(host, "page-resized")
        try "stty size before: \(before.rows) \(before.cols); after widening the window: \(after.rows) \(after.cols)\n"
            .write(to: URL(fileURLWithPath: out ?? NSTemporaryDirectory()).appendingPathComponent("stty.txt"), atomically: true, encoding: .utf8)

        // S4, closing the card: the script stops drawing it.
        try api.post(id: "term", patch: ["show": false])
        await wait(8) { self.find(host) == nil || !self.pgrep("sleep 4711", "poll").contains("4711") }
        shot(host, "page-card-closed")
        await wait(8) { self.pgrep("sleep 4711", "poll").isEmpty && self.pgrep("sleep 4713", "poll").isEmpty }
        XCTAssertTrue(pgrep("sleep 4711", "after closing the card: the job that ignored SIGHUP, in its own group, ended by SIGKILL").isEmpty)

        XCTAssertFalse(pgrep("sleep 4716", "after closing the card: left the terminal with setsid, so it keeps running").isEmpty)
        _ = pgrep("sleep 4716", "poll")
        let cleanup = Process()
        cleanup.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        cleanup.arguments = ["-f", "sleep 4716"]
        try? cleanup.run()
        cleanup.waitUntilExit()
        XCTAssertTrue(pgrep("sleep 4713", "after closing the card: a non-interactive child that ignored SIGHUP, ended by SIGKILL").isEmpty)

        // S4, closing the dashboard.
        try api.post(id: "term", patch: ["show": true])
        await wait(8) { self.find(host) != nil }
        await wait(5) { self.all(host).count == 2 && self.all(host).allSatisfy { $0.process.shellPid > 1 } }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        // The sh -c card reads no input, so only the interactive zsh runs this.
        for terminal in all(host) { terminal.send(txt: "sleep 4712 &\r") }
        await wait(5) { !self.pgrep("sleep 4712", "poll").isEmpty }
        XCTAssertFalse(pgrep("sleep 4712", "dashboard open").isEmpty)
        host.rootView = AnyView(EmptyView())
        host.layoutSubtreeIfNeeded()
        await wait(8) { self.pgrep("sleep 4712", "poll").isEmpty && self.pgrep("sleep 4713", "poll").isEmpty }
        XCTAssertTrue(pgrep("sleep 4712", "after closing the dashboard").isEmpty)
        XCTAssertTrue(pgrep("sleep 4713", "after closing the dashboard").isEmpty)
        XCTAssertTrue(pgrep("zsh -f", "after closing the dashboard").isEmpty)
    }
}
