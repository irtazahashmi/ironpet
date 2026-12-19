import XCTest
@testable import IronPet
@testable import IronPetCore

/// What a handed-over request carries from the front window, and what the privacy rules keep out of it.
final class DesktopHandoverContextTests: XCTestCase {
    var ax: FakeAX!
    var privacy: CapturePrivacy!
    var service: DesktopService!
    var enabled = true
    let field = FakeEl(AXNode(role: "TextArea", value: "some text"), settable: ["AXValue"])
    let secret = FakeEl(AXNode(role: "TextField", subrole: "SecureTextField", value: "hunter2"), settable: ["AXValue"])

    override func setUp() {
        super.setUp()
        ax = FakeAX(window: FakeEl(AXNode(role: "Window", title: "Draft"), [field, secret]))
        privacy = CapturePrivacy()
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.enabled = { [unowned self] in enabled }
        service = DesktopService(deps)
        field.selected = "the lines I marked"
        ax.focusedEl = field
    }

    private func context(_ selection: Bool = true, _ picture: Bool = true) async -> DesktopHandoverContext? {
        await service.handoverContext(selection: selection, picture: picture)
    }

    private struct Missing: Error {}
    private func need(_ selection: Bool = true, _ picture: Bool = true, file: StaticString = #filePath, line: UInt = #line) async throws -> DesktopHandoverContext {
        guard let found = await context(selection, picture) else { XCTFail("no context", file: file, line: line); throw Missing() }
        return found
    }

    private func useBrowser(title: String, address: String?) {
        ax.app = CaptureApp(bundleId: "com.apple.Safari", name: "Safari", pid: 5)
        ax.windowTitle = title
        let page = address.map { FakeEl(AXNode(role: "WebArea", url: $0)) }
        ax.window = FakeEl(AXNode(role: "Window", title: title), page.map { [$0] } ?? [])
    }

    /// The message the chat gets for the words "check my email" with whatever the window allowed.
    private func finalRequest(_ found: DesktopHandoverContext?) -> SendChatRequest {
        let upload = found?.picture.map { ChatUpload(fileName: "window.png", data: $0) }
        return ChatViewModel.handoverRequest("check my email", selection: found?.selection(note: nil), upload: upload, handover: nil, otherMac: false)
    }

    // S42: the handover is text, so a chat on another Mac gets it, while the selection and the picture stay here.
    func testTheRequestCarriesTheHandoverAlsoForAnotherMac() {
        let handover = ChatHandover(reason: "needs an answer", note: "opened Safari")
        let selection = FrontSelection.handover(text: nil, appName: "Mail", windowTitle: "Inbox", note: nil)
        let upload = ChatUpload(fileName: "w.png", data: Data([1]))
        let here = ChatViewModel.handoverRequest("check my email", selection: selection, upload: upload, handover: handover, otherMac: false)
        XCTAssertEqual(here.handover, handover)
        XCTAssertEqual(here.text, "check my email")
        XCTAssertEqual(here.spoken, true)
        XCTAssertNil(here.origin)
        XCTAssertEqual(here.selection, selection)
        let other = ChatViewModel.handoverRequest("check my email", selection: selection, upload: upload, handover: handover, otherMac: true)
        XCTAssertEqual(other.handover, handover)
        XCTAssertNil(other.selection)
        XCTAssertTrue(other.uploads.isEmpty)
    }

    private func assertNothingGoes(_ found: DesktopHandoverContext?, file: StaticString = #filePath, line: UInt = #line) {
        let request = finalRequest(found)
        XCTAssertEqual(request.text, "check my email", "the user's words still arrive", file: file, line: line)
        XCTAssertNil(request.selection, "no selected text, title or app name", file: file, line: line)
        XCTAssertTrue(request.uploads.isEmpty, "no picture", file: file, line: line)
        XCTAssertEqual(request.spoken, true, file: file, line: line)
        XCTAssertNil(found, "no app, title, text or picture", file: file, line: line)
        XCTAssertEqual(ax.shots, 0, "the picture function was never called", file: file, line: line)
    }

    // MARK: What goes along

    func testAnAllowedWindowGivesTheAppTheTitleTheSelectionAndAPicture() async throws {
        let found = try await need()
        XCTAssertEqual(found.app, "Notes")
        XCTAssertEqual(found.title, "Draft")
        XCTAssertEqual(found.selectedText, "the lines I marked")
        XCTAssertEqual(found.picture, ax.picture)
    }

    func testOnlyWhatWasAskedForGoesAlong() async throws {
        let window = try await need(false, false)
        XCTAssertEqual(window.app, "Notes")
        XCTAssertNil(window.selectedText)
        XCTAssertNil(window.picture)
        let selection = try await need(true, false)
        XCTAssertEqual(selection.selectedText, "the lines I marked")
        XCTAssertNil(selection.picture)
        XCTAssertEqual(ax.shots, 0)
    }

    func testNoScreenRecordingAccessMeansNoPictureAndTheRestGoes() async throws {
        ax.recording = false
        let found = try await need()
        XCTAssertNil(found.picture)
        XCTAssertEqual(found.selectedText, "the lines I marked")
    }

    func testALongSelectionIsCutLikeAnyOther() async throws {
        field.selected = String(repeating: "a", count: FrontSelection.limit + 10)
        let found = try await need()
        XCTAssertEqual(found.selectedText?.count, FrontSelection.limit)
        XCTAssertTrue(found.trimmed)
    }

    // MARK: S4

    func testAnAppOnTheExclusionListGivesNothing() async {
        privacy.setExcluded(["Notes"])
        assertNothingGoes(await context())
    }

    func testAPasswordManagerGivesNothing() async {
        ax.app = CaptureApp(bundleId: "com.example.1password", name: "Vault", pid: 9)
        assertNothingGoes(await context())
    }

    func testAPrivateBrowserWindowGivesNothing() async {
        useBrowser(title: "Reading \u{2014} Private Browsing", address: "https://example.com/a")
        assertNothingGoes(await context())
    }

    func testAPageOnADeniedHostGivesNothing() async {
        useBrowser(title: "Vault", address: "https://my.1password.com/vaults")
        assertNothingGoes(await context())
    }

    func testABrowserWindowWhoseAddressCannotBeReadGivesNothingToTheChat() async {
        useBrowser(title: "Inbox", address: nil)
        assertNothingGoes(await context())
    }

    func testAnAllowedBrowserPageGoesAlong() async throws {
        useBrowser(title: "Inbox", address: "https://mail.example.com/")
        let found = try await need(false, true)
        XCTAssertEqual(found.app, "Safari")
        XCTAssertNotNil(found.picture)
    }

    func testWithDesktopControlOffNothingGoes() async {
        enabled = false
        assertNothingGoes(await context())
    }

    // MARK: S5

    func testAnExcludedWindowThatTakesTheFrontWhileThePictureIsTakenDropsEverything() async {
        ax.onScreenshot = { [unowned self] in
            ax.app = CaptureApp(bundleId: "com.example.1password", name: "Vault", pid: 9)
        }
        let found = await context()
        XCTAssertNil(found, "the picture is dropped, and so is the rest, which belonged to a window that is no longer in front")
        XCTAssertEqual(ax.shots, 1)
    }

    func testAWindowThatIsNotTheOneThatWasReadDropsTheWholeContext() async {
        ax.onScreenshot = { [unowned self] in ax.windowTitle = "Another document" }
        let found = await context()
        XCTAssertNil(found)
    }

    func testAFieldOfAnotherWindowGivesNoSelectedText() async {
        let selection = FakeEl(AXNode(role: "TextArea"), settable: [])
        selection.selected = "x"
        ax.focusedEl = selection
        ax.containingWindow = FakeEl(AXNode(role: "Window", title: "Elsewhere"))
        let found = await context(true, true)
        XCTAssertEqual(found?.selectedText, nil, "a field of another window gives no text")
        XCTAssertNotNil(found?.picture)
    }

    // MARK: S6

    func testAPasswordFieldWithTheFocusGivesNoSelectedText() async throws {
        secret.selected = "hunter2"
        ax.focusedEl = secret
        let found = try await need()
        XCTAssertNil(found.selectedText)
        XCTAssertEqual(found.app, "Notes")
    }

    func testSecretsInTheTitleAndTheSelectionAreRedactedLikeTheTree() async throws {
        ax.windowTitle = "Login password = hunter2"
        ax.window = FakeEl(AXNode(role: "Window", title: ax.windowTitle), [field, secret])
        field.selected = "my password = hunter2 ok"
        let found = try await need()
        XCTAssertFalse(found.title?.contains("hunter2") ?? true, found.title ?? "")
        XCTAssertFalse(found.selectedText?.contains("hunter2") ?? true, found.selectedText ?? "")
        XCTAssertTrue(found.selectedText?.contains("[redacted") ?? false)
    }

    // MARK: S7

    @MainActor
    func testARefusedWindowReadsAsPrivateWithNoNameAndNoTitle() async {
        privacy.setExcluded(["Notes"])
        let screen = ServiceDesktopScreen(service: service, launcher: NoLauncher())
        let tree = await screen.readTree()
        XCTAssertTrue(tree.noApp, "the request goes on")
        XCTAssertEqual(tree.shown, ServiceDesktopScreen.privateWindowText)
        XCTAssertFalse(tree.shown.contains("Notes"))
        XCTAssertFalse(tree.shown.contains("Draft"))
    }

    @MainActor
    func testAPrivateBrowserWindowReadsTheSameWay() async {
        useBrowser(title: "Secret trip \u{2014} Private Browsing", address: "https://example.com")
        let screen = ServiceDesktopScreen(service: service, launcher: NoLauncher())
        let tree = await screen.readTree()
        XCTAssertEqual(tree.shown, ServiceDesktopScreen.privateWindowText)
    }

    @MainActor
    func testOtherFailuresKeepTheirOwnText() async {
        enabled = false
        let screen = ServiceDesktopScreen(service: service, launcher: NoLauncher())
        let tree = await screen.readTree()
        XCTAssertFalse(tree.noApp)
        XCTAssertTrue(tree.shown.contains("off"), tree.shown)
    }

    @MainActor
    func testActionsOnARefusedWindowStayRefused() async {
        privacy.setExcluded(["Notes"])
        let screen = ServiceDesktopScreen(service: service, launcher: NoLauncher())
        _ = await screen.readTree()
        for call in [DesktopToolCall(name: "type_text", args: ["text": "x"]), DesktopToolCall(name: "key", args: ["combo": "return"]),
                     DesktopToolCall(name: "scroll", args: ["direction": "down"]), DesktopToolCall(name: "screenshot")] {
            let result = await screen.perform(call, approved: true, ask: { _ in true })
            XCTAssertTrue(result.isError, "\(call.name): \(result.text)")
        }
        XCTAssertTrue(ax.typed.isEmpty && ax.posted.isEmpty && ax.scrolls.isEmpty)
        XCTAssertEqual(ax.shots, 0)
    }
}

@MainActor
private final class NoLauncher: DesktopAppLauncher {
    func exists(_ name: String) -> Bool { false }
    func open(_ name: String) async -> String? { nil }
}
