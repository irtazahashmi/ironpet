import XCTest
@testable import IronPetKit

final class ClientTests: XCTestCase {
    var server: MockIronPetServer!

    override func setUpWithError() throws {
        server = MockIronPetServer()
        try server.start()
    }

    override func tearDown() { server.stop() }

    func paired() -> IronPetClient { IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token) }

    // S8 (client): the cursor of the last answer goes out as `after` and `epoch`, and the answer's cursor and delta flag decode.
    func testAChatReadSendsTheCursorAndDecodesTheDelta() async throws {
        server.chat.items = [RemoteChatItem(id: "a", kind: "user", text: "one")]
        _ = try await paired().chatIfChanged(etag: nil, limit: 50, after: 41, epoch: "launch-1")
        let request = try XCTUnwrap(server.requests.last { $0.path == "/v1/chat/current" })
        XCTAssertTrue(request.query.contains("after=41"))
        XCTAssertTrue(request.query.contains("epoch=launch-1"))
        let page = try JSONDecoder().decode(RemoteChatSnapshot.self, from: Data(#"{"title":"t","state":"idle","running":false,"folder_label":"f","agent":{"id":"claude","name":"Claude"},"items":[],"approvals":[],"forms":[],"queue":[],"options":{},"epoch":"e","seq":9,"delta":true}"#.utf8))
        XCTAssertEqual(page.seq, 9)
        XCTAssertEqual(page.epoch, "e")
        XCTAssertEqual(page.delta, true)
    }

    // MARK: Pairing

    func testPairsAfterAllow() async throws {
        let link = try PairingLink(parsing: server.pairingLink)
        let waiting = expectation(description: "waiting")
        let device = try await PairingFlow(link: link, deviceName: "Test phone", pollInterval: .milliseconds(10)).run { waiting.fulfill() }
        await fulfillment(of: [waiting], timeout: 1)
        XCTAssertEqual(device.token, server.token)
        XCTAssertEqual(device.deviceID, server.deviceID)
        XCTAssertEqual(server.requests.first?.json["device_name"] as? String, "Test phone")
        XCTAssertEqual(server.requests.first?.json["code"] as? String, server.code)
        XCTAssertEqual(server.count("GET /v1/pair/pairing-1"), 2, "one pending poll, then allowed")
    }

    /// #664: the phone sends its node id and kind, and keeps the Mac's node id, name, address and pin.
    func testPairingExchangesNodeIDs() async throws {
        let link = try PairingLink(parsing: server.pairingLink)
        let device = try await PairingFlow(link: link, deviceName: "Test phone", nodeID: "node_00000000000000ab", pollInterval: .milliseconds(10)).run()
        let pair = try XCTUnwrap(server.requests.first { $0.line == "POST /v1/pair" })
        XCTAssertEqual(pair.json["node_id"] as? String, "node_00000000000000ab")
        XCTAssertEqual(pair.json["device_kind"] as? String, "phone")
        XCTAssertEqual(device.nodeID, server.macNodeID)
        XCTAssertEqual(device.name, server.macName)
        let record = try XCTUnwrap(device.peerRecord)
        XCTAssertEqual(record, SyncPeerRecord(nodeID: server.macNodeID, name: server.macName, kind: .mac, direction: .outbound, deviceID: server.deviceID,
                                              endpoint: device.endpoint.baseURL, pin: device.endpoint.pin))
    }

    /// A phone in remote mode that never ran standalone has no node id and sends none.
    func testPairingWithoutANodeIDSendsNone() async throws {
        let link = try PairingLink(parsing: server.pairingLink)
        _ = try await PairingFlow(link: link, deviceName: "Test phone", pollInterval: .milliseconds(10)).run()
        let pair = try XCTUnwrap(server.requests.first { $0.line == "POST /v1/pair" })
        XCTAssertNil(pair.json["node_id"])
    }

    func testDenied() async throws {
        server.outcome = .deny
        let flow = PairingFlow(link: try PairingLink(parsing: server.pairingLink), deviceName: "Phone", pollInterval: .milliseconds(10))
        do { _ = try await flow.run(); XCTFail("expected a denial") } catch { XCTAssertEqual(error as? ClientError, .pairingDenied) }
    }

    func testWrongCodeIsRefused() async throws {
        let flow = PairingFlow(link: try PairingLink(parsing: "ironpet://pair?u=\(server.baseURL.absoluteString)&c=wrong"), deviceName: "Phone")
        do { _ = try await flow.run(); XCTFail("expected a refusal") } catch {
            guard case .api(let status, _, _) = error as? ClientError else { return XCTFail("\(error)") }
            XCTAssertEqual(status, 401)
        }
    }

    // MARK: Requests

    func testListsTheInboxWithTheToken() async throws {
        let items = try await paired().suggestions()
        XCTAssertEqual(items.count, MockIronPetServer.sampleSuggestions.count)
        let request = try XCTUnwrap(server.requests.last)
        XCTAssertEqual(request.headers["authorization"], "Bearer \(server.token)")
        XCTAssertEqual(request.line, "GET /v1/suggestions")
    }

    func testUnauthorizedWithAToken() async throws {
        server.tokenValid = false
        do { _ = try await paired().suggestions(); XCTFail("expected 401") } catch { XCTAssertEqual(error as? ClientError, .unauthorized) }
    }

    func testProtocolClassesAnswerInsteadOfTheNetwork() async throws {
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "https://answered.invalid")!), token: "t", protocolClasses: [CannedProtocol.self])
        let items = try await client.suggestions()
        XCTAssertEqual(items.map(\.id), ["canned"])
        XCTAssertEqual(CannedProtocol.seen.last, "GET /v1/suggestions")
    }

    func testDoneAndRemove() async throws {
        let client = paired()
        try await client.acceptSuggestion(id: "s-1")
        try await client.rejectSuggestion(id: "s-2")
        XCTAssertEqual(server.requests.map(\.line), ["POST /v1/suggestions/s-1/accept", "POST /v1/suggestions/s-2/reject"])
        XCTAssertEqual(server.suggestions.count, MockIronPetServer.sampleSuggestions.count - 2)
    }

    // MARK: File previews

    func testFilePreviewReadsTextImagesAndTheTruncationHeader() async throws {
        let client = paired()
        server.setFilePreview(Data("let a = 1\n".utf8), path: "/Users/dev/demo-app/src/a b+c.swift")
        server.setFilePreview(Data("start".utf8), path: "/Users/dev/demo-app/big.log", truncated: true)
        server.setFilePreview(Data([1, 2, 3]), path: "/Users/dev/demo-app/shot.png", contentType: "image/png")

        let text = try await client.filePreview(path: "/Users/dev/demo-app/src/a b+c.swift")
        XCTAssertEqual(text.text, "let a = 1\n")
        XCTAssertFalse(text.truncated)
        XCTAssertEqual(server.previewRequests.last, "/Users/dev/demo-app/src/a b+c.swift", "a space and a plus reach the Mac as typed")
        let big = try await client.filePreview(path: "/Users/dev/demo-app/big.log")
        XCTAssertTrue(big.truncated)
        let image = try await client.filePreview(path: "/Users/dev/demo-app/shot.png")
        XCTAssertTrue(image.isImage)
        XCTAssertEqual(image.data, Data([1, 2, 3]))
    }

    func testFilePreviewOfAVideoAnswersOnePartWithTheFilesSize() async throws {
        let client = paired()
        server.setFilePreview(Data(0..<100), path: "/Users/dev/demo-app/clip.mp4", contentType: "video/mp4")

        let part = try await client.filePreview(path: "/Users/dev/demo-app/clip.mp4", bytes: 10..<20)
        XCTAssertTrue(part.isVideo)
        XCTAssertNil(part.text, "a video is never read as text")
        XCTAssertEqual(part.data, Data(10..<20))
        XCTAssertEqual(part.totalBytes, 100)
        let first = try await client.filePreview(path: "/Users/dev/demo-app/clip.mp4", bytes: 0..<1)
        XCTAssertEqual(first.data.count, 1)
        XCTAssertEqual(first.totalBytes, 100)
    }

    func testFilePreviewThrowsTheMacsReasonForAPathItRefuses() async throws {
        let client = paired()
        do {
            _ = try await client.filePreview(path: "/Users/dev/.ssh/id_ed25519")
            XCTFail("expected a refusal")
        } catch ClientError.api(let status, let code, let message) {
            XCTAssertEqual(status, 403)
            XCTAssertEqual(code, "forbidden")
            XCTAssertEqual(message, "the Mac does not send keys or .env files to the phone")
        }
        do {
            _ = try await client.filePreview(path: "/Users/dev/demo-app/gone.swift")
            XCTFail("expected a 404")
        } catch ClientError.api(let status, _, let message) {
            XCTAssertEqual(status, 404)
            XCTAssertEqual(message, "there is no such file on the Mac")
        }
    }

    func testRevokeSelf() async throws {
        try await paired().revokeSelf()
        XCTAssertEqual(server.requests.last?.line, "DELETE /v1/devices/me")
    }

    func testApiErrorKeepsTheMessage() async throws {
        do { try await paired().acceptSuggestion(id: "gone"); XCTFail("expected 404") } catch {
            XCTAssertEqual(error as? ClientError, .api(status: 404, code: "not_found", message: "no suggestion gone"))
        }
    }

    // #701: the phone's Add and Edit forms.
    func testAddingAndEditingAnItemSendTheFormAndReadTheMacsAnswer() async throws {
        let client = paired()
        let added = try await client.addSuggestion(title: "Book the MOT", notes: "Winter tyres", due: "2026-12-24", labels: ["car"])
        let add = try XCTUnwrap(server.requests.last { $0.line == "POST /v1/suggestions/manual" })
        XCTAssertEqual(add.json["title"] as? String, "Book the MOT")
        XCTAssertEqual(add.json["notes"] as? String, "Winter tyres")
        XCTAssertEqual(add.json["due"] as? String, "2026-12-24")
        XCTAssertEqual(add.json["labels"] as? [String], ["car"])
        XCTAssertEqual(added.labels, ["car"])
        let listed = try await client.suggestions()
        XCTAssertTrue(listed.contains { $0.id == added.id })

        let edited = try await client.editSuggestion(id: added.id, title: "Book the MOT and service", notes: "", due: nil, labels: ["car", "home"])
        let edit = try XCTUnwrap(server.requests.last { $0.line == "POST /v1/suggestions/\(added.id)/edit" })
        XCTAssertEqual(edit.json["due"] as? String, "", "no date is sent as a blank, which clears it")
        XCTAssertEqual(edited.title, "Book the MOT and service")
        XCTAssertNil(edited.due)
        XCTAssertEqual(edited.labels, ["car", "home"])
    }

    func testAClientIDAndAPartialEditAreSentAsGiven() async throws {
        let client = paired()
        let id = "inbox_0123456789ab"
        let first = try await client.addSuggestion(title: "Pay rent", notes: "", due: "2027-01-05", labels: [], id: id)
        let second = try await client.addSuggestion(title: "Pay rent", notes: "", due: "2027-01-05", labels: [], id: id)
        XCTAssertEqual([first.id, second.id], [id, id])
        let listed = try await client.suggestions()
        XCTAssertEqual(listed.filter { $0.id == id }.count, 1)
        let renamed = try await client.changeSuggestion(id: id, title: "Pay the rent")
        let sent = try XCTUnwrap(server.requests.last { $0.line == "POST /v1/suggestions/\(id)/edit" })
        XCTAssertEqual(Set(sent.json.keys), ["title"])
        XCTAssertEqual([renamed.title, renamed.due ?? ""], ["Pay the rent", "2027-01-05"])
        let cleared = try await client.changeSuggestion(id: id, due: .some(nil))
        let clearedBody = try XCTUnwrap(server.requests.last { $0.line == "POST /v1/suggestions/\(id)/edit" })
        XCTAssertEqual(clearedBody.json["due"] as? String, "")
        XCTAssertEqual([cleared.title, cleared.due ?? "none"], ["Pay the rent", "none"])
    }

    func testEditingAnItemTheMacDoesNotHaveIs404() async throws {
        do { _ = try await paired().editSuggestion(id: "gone", title: "x", notes: "", due: nil, labels: []); XCTFail("expected 404") } catch {
            guard case .api(let status, _, _) = error as? ClientError else { return XCTFail("\(error)") }
            XCTAssertEqual(status, 404)
        }
    }

    func testInboxIdIsPercentEncodedExactlyOnce() async throws {
        let client = paired()
        let request = client.request("POST", APIPath.acceptSuggestion("ask-süd-nord"))
        XCTAssertTrue(request.url!.absoluteString.hasSuffix("/v1/suggestions/ask-s%C3%BCd-nord/accept"), request.url!.absoluteString)
        let percent = client.request("POST", APIPath.rejectSuggestion("50%-done"))
        XCTAssertTrue(percent.url!.absoluteString.hasSuffix("/v1/suggestions/50%25-done/reject"), percent.url!.absoluteString)
    }
}

/// Answers every request with one inbox item, and records what it was asked.
private final class CannedProtocol: URLProtocol {
    nonisolated(unsafe) static var seen: [String] = [] // Written by one request at a time in the one test that uses it.

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.seen.append("\(request.httpMethod ?? "GET") \(request.url?.path ?? "")")
        let body = Data(#"{"suggestions":[{"id":"canned","title":"From the stub","created":"2026-01-01T00:00:00Z","origin":"meeting","notes":""}]}"#.utf8)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
