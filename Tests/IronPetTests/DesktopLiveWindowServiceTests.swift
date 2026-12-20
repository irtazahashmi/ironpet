import XCTest
@testable import IronPet
@testable import IronPetCore

/// Part AX at the service: the helper reads and acts on any page except the kept rules, and what it records says "a browser page".
final class DesktopLiveWindowServiceTests: XCTestCase {
    var ax: FakeAX!
    var privacy: CapturePrivacy!
    var service: DesktopService!
    var records: [DesktopActionRecord] = []
    let play = FakeEl(AXNode(role: "Button", title: "Play tetris from /Users/me/Projects"), actions: ["AXPress"])

    override func setUp() {
        super.setUp()
        privacy = CapturePrivacy()
        records = []
        ax = FakeAX(window: FakeEl(AXNode(role: "Window", title: "Tetris"), []))
        ax.app = CaptureApp(bundleId: "com.google.Chrome", name: "Google Chrome", pid: 77)
        var deps = DesktopService.Dependencies(privacy: privacy)
        deps.ax = ax
        deps.enabled = { true }
        deps.approve = { _ in true }
        deps.record = { [unowned self] in records.append($0) }
        service = DesktopService(deps)
    }

    private func show(title: String = "Tetris", address: String?) {
        let page = address.map { FakeEl(AXNode(role: "WebArea", url: $0), [play]) }
        ax.windowTitle = title
        ax.window = FakeEl(AXNode(role: "Window", title: title), page.map { [$0] } ?? [play])
    }

    private func call(_ name: String, _ args: [String: Any]) async -> Result<DesktopOutput, ScreenMCP.Failure> { await service.call(name, args) }

    private func ref() async throws -> String {
        guard case .success(.value(let value)) = await call("desktop_snapshot", ["app": "Google Chrome"]),
              let out = (value as? [String: Any])?["outline"] as? String,
              let line = out.split(separator: "\n").first(where: { $0.contains("button") }) else { XCTFail("no snapshot"); return "" }
        return String(line.split(separator: " ").last ?? "")
    }

    // S542, S545
    func testThePagesTheCaptureRuleRefusesAreReadAndActedOn() async throws {
        for address in ["file:///Users/me/Projects/tetris.html", "chrome://settings", "about:blank", "data:text/html,hi", "view-source:https://example.com", nil] {
            show(address: address)
            let target = try await ref()
            guard case .success = await call("desktop_press", ["ref": target]) else { return XCTFail("refused: \(address ?? "no address")") }
        }
        XCTAssertEqual(ax.performed.count, 6)
    }

    func testABlockedHostAndAPrivateWindowAreRefusedInPlainWords() async {
        show(address: "https://my.1password.com/vaults")
        guard case .failure(let host) = await call("desktop_snapshot", ["app": "Google Chrome"]) else { return XCTFail("read") }
        XCTAssertEqual(host.message, "This is a password manager site; the helper does not read it.")
        show(title: "News (Incognito)", address: "https://example.com")
        guard case .failure(let priv) = await call("desktop_snapshot", ["app": "Google Chrome"]) else { return XCTFail("read") }
        XCTAssertEqual(priv.message, "This is a private browser window; the helper does not read it.")
    }

    // S547: the rows say "a browser page", with no element name and no address or path.
    func testTheActionRowsOfANotStorablePageNameNoAddressOrElement() async throws {
        show(address: "file:///Users/me/Projects/tetris.html")
        let target = try await ref()
        _ = await call("desktop_press", ["ref": target])
        let row = try XCTUnwrap(records.last)
        XCTAssertEqual(row.window, "a browser page")
        XCTAssertEqual(row.name, "")
        XCTAssertFalse(records.contains { [$0.window, $0.name, $0.note, $0.app].contains { $0.contains("/Users/") || $0.contains("file://") } })
    }

    func testTheRowsOfAnOrdinaryPageKeepTheirWindowAndElement() async throws {
        show(address: "https://example.com/a")
        let target = try await ref()
        _ = await call("desktop_press", ["ref": target])
        let row = try XCTUnwrap(records.last)
        XCTAssertEqual(row.window, "Tetris")
        XCTAssertTrue(row.name.hasPrefix("Play tetris"), row.name)
    }

    // S550
    func testOpenUrlOpensOnlyWebAddressesAndRefusesABlockedHostInPlainWords() async {
        for address in ["file:///Users/me/a.html", "javascript:alert(1)", "chrome://settings"] {
            guard case .failure(let failure) = await call("desktop_open_url", ["url": address]) else { return XCTFail(address) }
            XCTAssertEqual(failure.message, "The helper opens only web addresses (http and https).", address)
        }
        guard case .failure(let blocked) = await call("desktop_open_url", ["url": "https://my.1password.com/vaults"]) else { return XCTFail("opened") }
        XCTAssertEqual(blocked.message, "This is a password manager site; the helper does not read it.")
    }
}
