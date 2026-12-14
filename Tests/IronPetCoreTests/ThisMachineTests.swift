import XCTest
@testable import IronPetCore

/// S6: the sign-in message names the machine the host runs on. The Mac app's text stays as it was.
final class ThisMachineTests: XCTestCase {
    private func options(signIn: Bool = true) -> ChatOptions {
        let cursor = ChatNamedInfo(id: "cursor", name: "Cursor")
        return ChatOptions(agent: cursor, agents: [cursor], models: [], folderLabel: "", recentFolders: [], needsFolder: false,
                           installingRuntime: false, signInMethods: signIn ? [ChatNamedInfo(id: "login", name: "Log in")] : [])
    }

    func testTheMacKeepsItsText() {
        XCTAssertEqual(RemoteChat.notice(options(), platform: "macOS"), "Cursor needs you to sign in. Do it on the Mac.")
    }

    func testWindowsNamesThisPC() {
        XCTAssertEqual(RemoteChat.notice(options(), platform: "Windows"), "Cursor needs you to sign in. Do it on this PC.")
    }

    func testLinuxNamesThisComputer() {
        XCTAssertEqual(RemoteChat.notice(options(), platform: "Linux"), "Cursor needs you to sign in. Do it on this computer.")
    }

    func testTheOtherNoticesNameTheMachineToo() {
        var folder = options(signIn: false)
        folder.needsFolder = true
        XCTAssertEqual(RemoteChat.notice(folder, platform: "macOS"), "Choose a folder for this chat on the Mac.")
        XCTAssertEqual(RemoteChat.notice(folder, platform: "Windows"), "Choose a folder for this chat on this PC.")
        var runtime = options(signIn: false)
        runtime.runtimeOffer = "Pi"
        XCTAssertEqual(RemoteChat.notice(runtime, platform: "macOS"), "Pi needs a runtime. Install it on the Mac.")
        XCTAssertEqual(RemoteChat.notice(runtime, platform: "Linux"), "Pi needs a runtime. Install it on this computer.")
        XCTAssertNil(RemoteChat.notice(options(signIn: false), platform: "Windows"))
    }

    /// The desktop app on the host's own machine offers the Bun download itself, so the chat body carries what it needs.
    func testTheChatBodyOffersTheBunDownloadWhileTheChatWaitsForIt() {
        XCTAssertNil(RemoteChat.runtimeOffer(options(signIn: false)))
        var waiting = options(signIn: false)
        waiting.runtimeOffer = "Claude Code"
        let offer = RemoteChat.runtimeOffer(waiting)
        XCTAssertEqual(offer?["agent"] as? String, "Claude Code")
        XCTAssertEqual(offer?["name"] as? String, DownloadedRuntime.name)
        XCTAssertEqual(offer?["size"] as? String, DownloadedRuntime.sizeDescription)
        XCTAssertEqual(offer?["installing"] as? Bool, false)
        XCTAssertTrue((offer?["reason"] as? String)?.hasPrefix("No Node ") == true)
        waiting.installingRuntime = true
        XCTAssertEqual(RemoteChat.runtimeOffer(waiting)?["installing"] as? Bool, true)
    }

    func testOnlyADesktopAppMayApproveTheDownload() {
        XCTAssertTrue(RemoteChat.mayApproveRuntime(kind: "windows"))
        XCTAssertFalse(RemoteChat.mayApproveRuntime(kind: "phone"))
        XCTAssertFalse(RemoteChat.mayApproveRuntime(kind: "mac"))
        XCTAssertFalse(RemoteChat.mayApproveRuntime(kind: nil))
    }

    func testTheReasonSaysThereIsNoNodeOnThePath() {
        XCTAssertEqual(ACPRuntime.nodeReport(adapter: "claude", path: "/nowhere", machine: "this PC"),
                       "No Node 22 or newer was found: there is no node on this PC's PATH.")
        XCTAssertTrue(ACPRuntime.nodeReport(adapter: "pi", path: "/nowhere", machine: "this PC").hasPrefix("No Node 20 or newer"))
    }

    func testTheReasonNamesTheNodeThatWasTooOld() throws {
        #if os(Windows)
        throw XCTSkip("writes a shell script as a fake node, which Windows cannot run")
        #endif
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-node-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let node = dir.appendingPathComponent("node")
        try "#!/bin/sh\necho v20.1.0\n".write(to: node, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: node.path)
        let report = ACPRuntime.nodeReport(adapter: "claude", path: dir.path, machine: "this PC")
        XCTAssertTrue(report.contains(node.path) && report.contains("older or did not answer"), report)
    }
}
