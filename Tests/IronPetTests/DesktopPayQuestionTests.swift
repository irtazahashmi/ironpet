import XCTest
@testable import IronPet
@testable import IronPetCore

/// A button that pays asks with the total and the shop, read from the window when the question is asked. The service asks it, so the
/// path of Return on a focused pay button has it too.
@MainActor
final class DesktopPayQuestionTests: XCTestCase {
    var ax: FakeAX!
    var screen: ServiceDesktopScreen!
    var questions: [String] = []
    var answer = true
    let pay = FakeEl(AXNode(role: "Button", title: "Pay now"), actions: ["AXPress"])
    let total = FakeEl(AXNode(role: "StaticText", value: "€42.10"))

    override func setUp() async throws {
        pay.frame = DesktopRect(x: 600, y: 500, width: 100, height: 40)
        let page = FakeEl(AXNode(role: "WebArea", title: "Totally safe shop", url: "https://www.shop.example/cart?session=abc"),
                          [FakeEl(AXNode(role: "StaticText", value: "Subtotal €38.00")), FakeEl(AXNode(role: "StaticText", value: "Order total")), total, pay])
        let window = FakeEl(AXNode(role: "Window", title: "Cart"), [page])
        window.frame = DesktopRect(x: 100, y: 50, width: 800, height: 600)
        ax = FakeAX(window: window)
        ax.app = CaptureApp(bundleId: "com.example.browser", name: "Browser", pid: 77)
        ax.windowTitle = "Cart"
        ax.focusedEl = pay
        questions = []
        answer = true
        var deps = DesktopService.Dependencies(privacy: CapturePrivacy())
        deps.ax = ax
        deps.enabled = { true }
        deps.approve = { [unowned self] approval in
            questions.append(approval.title)
            return answer
        }
        screen = ServiceDesktopScreen(service: DesktopService(deps), launcher: FakeLauncher())
    }

    private func id(_ label: String, in text: String) throws -> Int {
        let line = try XCTUnwrap(text.split(separator: "\n").first { $0.contains("\"\(label)\"") }, "no \(label) in \(text)")
        return try XCTUnwrap(Int(line.drop { $0 != "[" }.dropFirst().prefix { $0 != "]" }))
    }

    private func run(_ name: String, _ args: [String: Any] = [:], approved: Bool = false) async -> DesktopToolResult {
        await screen.perform(DesktopToolCall(name: name, args: args), approved: approved) { [unowned self] question in
            questions.append(question)
            return answer
        }
    }

    func testTheTargetOfAPayButtonCarriesTheTotalAndTheHostNotTheTitle() async throws {
        let tree = await screen.readTree()
        let target = await screen.target(of: DesktopToolCall(name: "press", args: ["id": try id("Pay now", in: tree.text)]))
        XCTAssertEqual(target.payment, DesktopPayment(total: "€42.10", shop: "shop.example"))
        XCTAssertTrue(target.asksAboutPaying)
        let other = await screen.target(of: DesktopToolCall(name: "scroll", args: [:]))
        XCTAssertNil(other.payment)
    }

    func testAPayButtonInAWindowThatCannotBeReadStillAsksAndSaysSo() async throws {
        let tree = await screen.readTree()
        let id = try id("Pay now", in: tree.text)
        ax.noWindows = true
        let target = await screen.target(of: DesktopToolCall(name: "press", args: ["id": id]))
        XCTAssertTrue(target.asksAboutPaying, "never the plain \"Press X?\"")
        XCTAssertNil(target.payment?.total)
        XCTAssertTrue(target.payment?.question.contains("could not read the total") ?? false)
    }

    func testPressingTheButtonAsksWithTheTotalAndAYesPressesIt() async throws {
        let tree = await screen.readTree()
        let result = await run("press", ["id": try id("Pay now", in: tree.text)])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(questions, ["Pay €42.10 at shop.example?"])
        XCTAssertEqual(ax.performed.map(\.0), ["AXPress"])
    }

    func testANoPressesNothing() async throws {
        answer = false
        let tree = await screen.readTree()
        let result = await run("press", ["id": try id("Pay now", in: tree.text)])
        XCTAssertTrue(result.declined)
        XCTAssertTrue(ax.performed.isEmpty)
    }

    func testAnEarlierYesNeverCoversThePayQuestion() async throws {
        let tree = await screen.readTree()
        let result = await run("press", ["id": try id("Pay now", in: tree.text)], approved: true)
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(questions, ["Pay €42.10 at shop.example?"], "the service asked although the call was approved before")
    }

    func testReturnOnAFocusedPayButtonAsksWithTheTotal() async {
        let result = await run("key", ["combo": "return"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(questions, ["Pay €42.10 at shop.example?"])
        XCTAssertEqual(ax.posted.filter { $0.0.isReturn }.count, 1)
    }

    func testANoToReturnOnAPayButtonPostsNoKey() async {
        answer = false
        let result = await run("key", ["combo": "return"])
        XCTAssertTrue(result.declined)
        XCTAssertTrue(ax.posted.isEmpty)
    }

    func testAPageWithNoReadableTotalSaysSo() async throws {
        total.node.value = "€1.00"
        total.node.role = "Image"
        let tree = await screen.readTree()
        _ = await run("press", ["id": try id("Pay now", in: tree.text)])
        XCTAssertEqual(questions.count, 1)
        XCTAssertTrue(questions[0].contains("could not read the total"), questions[0])
        XCTAssertTrue(questions[0].contains("shop.example"), questions[0])
    }
}
