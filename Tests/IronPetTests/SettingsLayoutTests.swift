import SwiftUI
import XCTest
@testable import IronPet
@testable import IronPetCore

final class SettingsLayoutTests: XCTestCase {
    func testEveryPageHasATitleAndSymbol() {
        XCTAssertFalse(SettingsView.pages.isEmpty)
        for page in SettingsView.pages {
            XCTAssertFalse(page.title.isEmpty)
            XCTAssertFalse(page.symbol.isEmpty)
            XCTAssertEqual(SettingsView.page(page.tag)?.title, page.title)
        }
    }

    @MainActor func testHeaderIsAsTallAsTheTitleBar() throws {
        try CISkip.unlessLocal()
        let host = NSHostingView(rootView: SettingsHeader(title: "Voice"))
        XCTAssertEqual(host.fittingSize.height, SettingsHeader.height)
    }

    @MainActor func testWindowHidesTitleAndExtendsContentUnderTitleBar() throws {
        try CISkip.unlessLocal()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        SettingsWindow.configure(window)
        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertTrue(window.titlebarAppearsTransparent)
        XCTAssertTrue(window.styleMask.contains(NSWindow.StyleMask.fullSizeContentView))
        XCTAssertEqual(window.title, "Settings")
    }

    func testKeyboardShortcutsAndPermissionsFollowGeneral() {
        XCTAssertEqual(SettingsView.pages.prefix(3).map(\.tag), ["general", "shortcuts", "permissions"])
        XCTAssertEqual(SettingsView.page("shortcuts")?.title, "Keyboard shortcuts")
        XCTAssertEqual(SettingsView.page("permissions")?.title, "Permissions")
    }

    @MainActor func testShowPermissionSelectsThePermissionsPageAndTheRow() {
        let saved = UserDefaults.standard.string(forKey: "settingsTab")
        defer { UserDefaults.standard.set(saved, forKey: "settingsTab") }
        let telegram = TelegramBridge(
            client: TelegramAPI(token: { nil }), host: ChatAPI(session: ChatSession(restore: false)), tokens: MemoryTokenStore(),
            storage: .init(users: { [] }, add: { _ in }, remove: { _ in }, offset: { 0 }, setOffset: { _ in }))
        let model = SettingsModel(actions: .init(suspendHotKeys: { _ in }, buildPet: { _ in }),
                                  announcer: Announcer(notifier: Notifier()), telegram: telegram)
        model.showPermission(.microphone)
        XCTAssertEqual(model.tab, "permissions")
        XCTAssertEqual(model.permissionFocus, .microphone)
    }

    /// S10: "Manage models" on the Voice, Meetings and Desktop agent pages selects the Models page.
    @MainActor func testManageModelsSelectsTheModelsPage() {
        let saved = UserDefaults.standard.string(forKey: "settingsTab")
        defer { UserDefaults.standard.set(saved, forKey: "settingsTab") }
        let telegram = TelegramBridge(
            client: TelegramAPI(token: { nil }), host: ChatAPI(session: ChatSession(restore: false)), tokens: MemoryTokenStore(),
            storage: .init(users: { [] }, add: { _ in }, remove: { _ in }, offset: { 0 }, setOffset: { _ in }))
        let model = SettingsModel(actions: .init(suspendHotKeys: { _ in }, buildPet: { _ in }),
                                  announcer: Announcer(notifier: Notifier()), telegram: telegram)
        model.tab = "voice"
        ManageModelsButton.open(model)
        XCTAssertEqual(model.tab, "models")
        XCTAssertEqual(SettingsView.page("models")?.title, "Models")
        let tags = SettingsView.pages.map(\.tag)
        XCTAssertEqual(tags.firstIndex(of: "models"), tags.firstIndex(of: "voice").map { $0 + 1 })
    }
}
