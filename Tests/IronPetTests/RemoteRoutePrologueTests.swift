import XCTest
@testable import IronPet
@testable import IronPetCore
@testable import IronPetKit
@testable import IronPetServer

/// The prologues that route handlers share: the 401 for a request with no device, and the gate of the desktop-agent routes.
@MainActor
final class RemoteRoutePrologueTests: XCTestCase {
    private var h: RemoteServerHarness!

    override func setUp() async throws { h = RemoteServerHarness() }

    private func assertUnauthorized(_ response: Response, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(response.status.code, 401, file: file, line: line)
        let object = try JSONSerialization.jsonObject(with: Data(response.body.buffer.readableBytesView)) as? [String: Any]
        let error = object?["error"] as? [String: String]
        XCTAssertEqual(error, ["code": "unauthorized", "message": "unauthorized"], file: file, line: line)
    }

    func testWithDeviceAnswers401WhenThereIsNoDevice() async throws {
        var ran = false
        let response = await RemoteServer.withDevice(RemoteContext()) { _ in ran = true; return RemoteServer.json(200, [:]) }
        try assertUnauthorized(response)
        XCTAssertFalse(ran, "the body does not run without a device")
    }

    func testWithDeviceHandsTheDeviceToTheBody() async throws {
        let device = RemoteDevice(id: "dev-1", name: "Phone", created: Date(), kind: .phone)
        var context = RemoteContext()
        context.device = device
        let response = await RemoteServer.withDevice(context) { RemoteServer.json(200, ["id": $0.id]) }
        XCTAssertEqual(response.status.code, 200)
    }

    func testDesktopHostAnswers401WhenThereIsNoDevice() async throws {
        let server = try XCTUnwrap(h.controller.server)
        let response = await server.desktopHost(RemoteContext()) { _ in [:] }
        try assertUnauthorized(response)
    }

    func testDesktopAgentCallAnswers401WhenThereIsNoDevice() async throws {
        let server = try XCTUnwrap(h.controller.server)
        var ran = false
        let response = try await server.desktopAgentCall(RemoteContext()) { _, _ in ran = true; return RemoteServer.json(200, [:]) }
        try assertUnauthorized(response)
        XCTAssertFalse(ran)
    }

    func testDesktopAgentCallRefusesAPhoneWith403() async throws {
        let server = try XCTUnwrap(h.controller.server)
        var context = RemoteContext()
        context.device = RemoteDevice(id: "dev-1", name: "Phone", created: Date(), kind: .phone)
        let response = try await server.desktopAgentCall(context) { _, _ in RemoteServer.json(200, [:]) }
        XCTAssertEqual(response.status.code, 403)
        let object = try JSONSerialization.jsonObject(with: Data(response.body.buffer.readableBytesView)) as? [String: Any]
        XCTAssertEqual((object?["error"] as? [String: String])?["message"], "only the ironpet desktop app can use the voice agent")
    }
}
