import SwiftUI
import XCTest
import IronPetKit
@testable import IronPetRemote

/// A `sheet` node and a pending `confirm` on the phone.
@MainActor
final class DashboardSheetConfirmTests: XCTestCase {
    var server: MockIronPetServer!
    var client: IronPetClient!
    var events: SharedEventSource!

    private let dashboard = RemoteDashboard(id: "d-1", title: "Build", icon: "hammer")

    override func setUpWithError() throws {
        server = MockIronPetServer()
        try server.start()
        client = IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token)
        events = SharedEventSource(EventConnection(client: client, backoff: .init(initial: .milliseconds(20), maximum: .milliseconds(100))))
    }

    override func tearDown() { server.stop() }

    private func height(of node: DashboardNode) -> CGFloat {
        let view = DashboardNodeView(node: DashboardNode(type: "column", children: [node])) { _ in }.frame(width: 320, alignment: .leading)
        return ImageRenderer(content: view).uiImage?.size.height ?? .zero
    }

    func testASheetTakesNoRoomInTheListItsInside() {
        let sheet = DashboardNode(type: "sheet", text: "Edit", action: "g1h0", children: [DashboardNode(type: "text", text: "Inside")])
        XCTAssertEqual(height(of: sheet), 0, accuracy: 1)
    }

    func testTheSheetsContentDrawsItsTitleAndChildren() {
        let sheet = DashboardNode(type: "sheet", text: "Edit", action: "g1h0", children: [DashboardNode(type: "text", text: "Inside"), DashboardNode(type: "stat", label: "Open", value: "4")])
        let renderer = ImageRenderer(content: DashboardSheet(node: sheet, onAction: { _ in }).content.frame(width: 320, height: 300))
        XCTAssertEqual(renderer.uiImage?.size.height ?? 0, 300, accuracy: 1)
    }

    func testTheWireCarriesAPendingQuestionAndTheAnswerGoesBack() async throws {
        let view = RemoteDashboardView(dashboard: dashboard, root: DashboardNode(type: "text", text: "x"), confirm: DashboardConfirm(id: "q1", text: "Delete it?"))
        server.dashboardViews = ["d-1": view]
        let model = DashboardViewModel(id: "d-1", client: client, events: events, onUnauthorized: {})
        await model.reload()
        let question = try XCTUnwrap(model.view?.confirm)
        XCTAssertEqual(question.text, "Delete it?")

        await model.answer(question, yes: true)
        XCTAssertNil(model.view?.confirm, "the dialog goes away at once")
        let request = try XCTUnwrap(server.requests.last { $0.path == "/v1/dashboards/d-1/answer" })
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        XCTAssertEqual(body["confirm"] as? String, "q1")
        XCTAssertEqual(body["yes"] as? Bool, true)
    }

    func testAnOlderMacsViewDecodesWithoutAQuestion() throws {
        let old = Data(#"{"dashboard":{"id":"d","title":"T","icon":"star","color":"blue","shows_count":false,"approval":"approved","capabilities":[]}}"#.utf8)
        let decoded = try JSONDecoder().decode(RemoteDashboardView.self, from: old)
        XCTAssertNil(decoded.confirm)
    }
}
