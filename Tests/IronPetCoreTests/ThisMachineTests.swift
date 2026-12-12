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
}
