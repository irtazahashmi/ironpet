import XCTest
@testable import IronPetKit
@testable import IronPetCore

/// `Toggle`, `Picker`, `DatePicker`, `Stepper` and `Slider`: each draws its node, and a value a client sends reaches the handler as
/// the type the script expects, or reaches none when the control cannot hold it.
@MainActor
final class DashboardFormControlTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-dashboard-controls-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeAPI() -> DashboardsAPI {
        let api = DashboardsAPI(store: DashboardStore(paths: DashboardPaths(root: root), watch: false))
        api.stepDeadline = 2
        return api
    }

    private func find(_ type: String, in node: DashboardNode) -> DashboardNode? {
        if node.type == type { return node }
        for child in node.children ?? [] { if let found = find(type, in: child) { return found } }
        return nil
    }

    private func texts(_ node: DashboardNode) -> [String] {
        ([node.text].compactMap { $0 }) + (node.children ?? []).flatMap(texts)
    }

    private let script = """
        export default class extends Dashboard {
          init(ctx, cx) { this.showDone = false; this.who = "All"; this.day = "2026-12-01"; this.count = 3; this.level = 10; this.calls = []; }
          render(ctx) {
            const items = ["open", "done"].filter((i) => this.showDone || i !== "done");
            return Column([
              Toggle({ label: "Show done", value: this.showDone, onChange: (v, cx) => { this.calls.push("toggle:" + typeof v + ":" + v); this.showDone = v; cx.notify(); } }),
              Picker({ label: "Who", value: this.who, options: ["All", "Mine"], style: "segmented", onChange: (v, cx) => { this.calls.push("picker:" + v); this.who = v; cx.notify(); } }),
              DatePicker({ label: "Due", value: this.day, onChange: (v, cx) => { this.calls.push("date:" + v); this.day = v; cx.notify(); } }),
              Stepper({ label: "Count", value: this.count, min: 0, max: 3, step: 1, onChange: (v, cx) => { this.calls.push("stepper:" + typeof v + ":" + v); this.count = v; cx.notify(); } }),
              Slider({ value: this.level, min: 0, max: 100, step: 5, onChange: (v, cx) => { this.calls.push("slider:" + typeof v + ":" + v); this.level = v; cx.notify(); } }),
              List(items.map((i) => ({ title: i }))),
              Text("calls " + this.calls.join(",")),
            ]);
          }
        }
        """

    private func open() async throws -> (DashboardsAPI, String) {
        let api = makeAPI()
        let made = try api.create(CreateDashboardRequest(title: "Controls", script: script))
        _ = try await api.view(made.id)
        return (api, made.id)
    }

    private func send(_ api: DashboardsAPI, _ id: String, _ type: String, _ value: String) async throws -> RemoteDashboardView {
        let view = try await api.view(id)
        let node = try XCTUnwrap(find(type, in: try XCTUnwrap(view.root)), "no \(type)")
        let result = try await api.click(DashboardClickRequest(id: id, handler: try XCTUnwrap(node.action), value: value))
        XCTAssertNil(result.error)
        return try await api.view(id)
    }

    private func calls(_ view: RemoteDashboardView) throws -> String {
        try XCTUnwrap(texts(try XCTUnwrap(view.root)).first { $0.hasPrefix("calls") })
    }

    func testEachControlDrawsItsNode() async throws {
        let (api, id) = try await open()
        let first = try await api.view(id)
        let root = try XCTUnwrap(first.root)
        let toggle = try XCTUnwrap(find("toggle", in: root))
        XCTAssertEqual(toggle.label, "Show done"); XCTAssertEqual(toggle.value, "false")
        let picker = try XCTUnwrap(find("picker", in: root))
        XCTAssertEqual(picker.options, ["All", "Mine"]); XCTAssertEqual(picker.style, "segmented"); XCTAssertEqual(picker.value, "All")
        XCTAssertEqual(try XCTUnwrap(find("datepicker", in: root)).value, "2026-12-01")
        let stepper = try XCTUnwrap(find("stepper", in: root))
        XCTAssertEqual(stepper.value, "3"); XCTAssertEqual(stepper.min, 0); XCTAssertEqual(stepper.max, 3); XCTAssertEqual(stepper.step, 1)
        let slider = try XCTUnwrap(find("slider", in: root))
        XCTAssertEqual(slider.value, "10"); XCTAssertEqual(slider.max, 100); XCTAssertEqual(slider.step, 5)
        api.close(id)
    }

    // S1
    func testFlippingAToggleRunsOnChangeWithABooleanAndRedraws() async throws {
        let (api, id) = try await open()
        let view = try await send(api, id, "toggle", "true")
        XCTAssertEqual(try calls(view), "calls toggle:boolean:true")
        XCTAssertEqual(try XCTUnwrap(find("list", in: try XCTUnwrap(view.root))).children?.compactMap(\.text), ["open", "done"])
        XCTAssertEqual(try XCTUnwrap(find("toggle", in: try XCTUnwrap(view.root))).value, "true")
        api.close(id)
    }

    // S2
    func testPickingAnOptionRunsOnChangeWithIt() async throws {
        let (api, id) = try await open()
        let view = try await send(api, id, "picker", "Mine")
        XCTAssertEqual(try calls(view), "calls picker:Mine")
        XCTAssertEqual(try XCTUnwrap(find("picker", in: try XCTUnwrap(view.root))).value, "Mine")
        api.close(id)
    }

    func testAnOptionThatDoesNotExistRunsNothing() async throws {
        let (api, id) = try await open()
        let view = try await send(api, id, "picker", "Nobody")
        XCTAssertEqual(try calls(view), "calls ")
        api.close(id)
    }

    // S3
    func testAStepperPastItsLimitRunsNoHandler() async throws {
        let (api, id) = try await open()
        var view = try await send(api, id, "stepper", "4")
        XCTAssertEqual(try calls(view), "calls ")
        view = try await send(api, id, "stepper", "-1")
        XCTAssertEqual(try calls(view), "calls ")
        XCTAssertEqual(try XCTUnwrap(find("stepper", in: try XCTUnwrap(view.root))).value, "3")
        view = try await send(api, id, "stepper", "2")
        XCTAssertEqual(try calls(view), "calls stepper:number:2")
        api.close(id)
    }

    // S4
    func testADatePickerGivesTheIsoDate() async throws {
        let (api, id) = try await open()
        var view = try await send(api, id, "datepicker", "2026-12-24")
        XCTAssertEqual(try calls(view), "calls date:2026-12-24")
        view = try await send(api, id, "datepicker", "2026-02-31")
        XCTAssertEqual(try calls(view), "calls date:2026-12-24", "an impossible date ran the handler")
        api.close(id)
    }

    // S5
    func testASliderGivesNumbersInItsRange() async throws {
        let (api, id) = try await open()
        var view = try await send(api, id, "slider", "42.5")
        XCTAssertEqual(try calls(view), "calls slider:number:42.5")
        view = try await send(api, id, "slider", "101")
        XCTAssertEqual(try calls(view), "calls slider:number:42.5")
        view = try await send(api, id, "slider", "abc")
        XCTAssertEqual(try calls(view), "calls slider:number:42.5")
        api.close(id)
    }

    func testControlsSaveNothing() async throws {
        let (api, id) = try await open()
        _ = try await send(api, id, "toggle", "true")
        XCTAssertEqual(api.store.data(id) as NSDictionary, [:] as NSDictionary)
        api.close(id)
    }

    func testAnObjectDashboardCanUseAControl() async throws {
        let tree = try await DashboardRuntime.render(
            script: "export default { view(ctx) { return Column([Toggle({ label: 'On', value: ctx.data.on, onChange: (v) => ironpet.setData({ on: v }) })]); } };",
            data: ["on": true], allowed: [], host: DashboardRuntime.Host()).root
        let toggle = try XCTUnwrap(tree.children?.first)
        XCTAssertEqual(toggle.type, "toggle"); XCTAssertEqual(toggle.value, "true"); XCTAssertNotNil(toggle.action)
    }

    func testDefaultsForAStepperAndASlider() async throws {
        let tree = try await DashboardRuntime.render(script: "export default { view() { return Column([Stepper({}), Slider({ value: 500 })]); } };", data: [:], allowed: [], host: DashboardRuntime.Host()).root
        let stepper = try XCTUnwrap(tree.children?.first), slider = try XCTUnwrap(tree.children?.last)
        XCTAssertEqual(stepper.value, "0"); XCTAssertNil(stepper.min); XCTAssertEqual(stepper.step, 1)
        XCTAssertEqual(slider.value, "100", "a value past max is cut to it"); XCTAssertEqual(slider.min, 0); XCTAssertEqual(slider.max, 100)
    }
}
