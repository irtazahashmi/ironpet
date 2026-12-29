import IronPetKit
import XCTest
@testable import IronPetRemote

/// The chat's Files picker (#1285): the size is checked from the file's attributes, a file over the limit is not read, and the others
/// are read off the main thread and attached in picked order.
@MainActor
final class PickedFilesTests: XCTestCase {
    private var dir: URL!
    private var server: MockIronPetServer!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-picked-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        server = MockIronPetServer()
        try server.start()
    }

    override func tearDown() async throws {
        server.stop()
        try? FileManager.default.removeItem(at: dir)
    }

    private func write(_ name: String, bytes: Int) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(repeating: 7, count: bytes).write(to: url)
        return url
    }

    private func started() async -> ChatModel {
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token)
        let events = SharedEventSource(EventConnection(client: client, backoff: .init(initial: .milliseconds(20), maximum: .milliseconds(100))))
        let model = ChatModel(client: client, events: events, onUnauthorized: {})
        model.start()
        let end = Date().addingTimeInterval(30)
        while Date() < end, !(model.loaded && model.snapshot != nil) { try? await Task.sleep(for: .milliseconds(20)) }
        return model
    }

    func testFilesWithinTheLimitAreReadInPickedOrderWithNamesAndTypes() async throws {
        let urls = [try write("c.pdf", bytes: 30), try write("a.png", bytes: 10), try write("b", bytes: 20)]
        let picked = await PickedFiles.load(urls)
        XCTAssertEqual(picked.map(\.fileName), ["c.pdf", "a.png", "b"])
        XCTAssertEqual(picked.map(\.contentType), ["application/pdf", "image/png", "application/octet-stream"])
        XCTAssertEqual(picked.map { $0.data?.count }, [30, 10, 20])
        XCTAssertFalse(picked.contains { $0.oversize })
        let model = await started()
        model.attach(picked: picked)
        XCTAssertEqual(model.attachments.map(\.fileName), ["c.pdf", "a.png", "b"])
        model.stop()
    }

    func testAFileOverTheLimitIsRefusedWithoutBeingRead() async throws {
        let urls = [try write("small.txt", bytes: 5), try write("big.mov", bytes: 101), try write("after.txt", bytes: 6)]
        let picked = await PickedFiles.load(urls, limit: 100)
        XCTAssertEqual(picked.map(\.fileName), ["small.txt", "big.mov", "after.txt"])
        XCTAssertNil(picked[1].data, "its bytes are not read")
        XCTAssertTrue(picked[1].oversize)
        let model = await started()
        model.attach(picked: [picked[1]])
        XCTAssertTrue(model.attachments.isEmpty)
        XCTAssertEqual(model.errorMessage, "big.mov is larger than 20 MB, which the Mac does not accept.")
        model.errorMessage = nil
        model.attach(picked: [picked[0], picked[2]])
        XCTAssertEqual(model.attachments.map(\.fileName), ["small.txt", "after.txt"])
        model.stop()
    }

    func testAFileThatCannotBeReadIsLeftOut() async throws {
        let picked = await PickedFiles.load([dir.appendingPathComponent("missing.txt"), try write("ok.txt", bytes: 3)])
        XCTAssertEqual(picked.map(\.fileName), ["ok.txt"])
    }
}
