import XCTest
@testable import IronPetCore
import IronPetKit

/// Image blocks from a device: they reach the agent's MCP result when they pass the checks, and a block that fails one is left out
/// with a text line. A device that sends text only (a phone) gets the same result as before.
@MainActor
final class DeviceToolsTests: XCTestCase {
    private func device(_ name: String = "Office PC") -> IronPetCore.RemoteDevice {
        IronPetCore.RemoteDevice(id: "11111111-aaaa", name: name, created: Date(), nodeID: nil, kind: .windows)
    }

    /// A desktop app that answers a call with the content blocks it is given.
    private func call(_ content: [[String: Any]], isError: Bool = false) async -> [String: Any] {
        let channels = DeviceToolChannels(macNode: { "node-server" }, serverName: { "Studio server" })
        let device = device()
        var link: UUID?
        link = channels.attach(device: device, send: { text in
            guard let frame = PhoneToolWire.decode(text), let id = frame["id"] as? String else { return }
            let reply: [String: Any]
            if frame["kind"] as? String == PhoneToolWire.list {
                reply = ["kind": PhoneToolWire.listResult, "id": id, "tools": [["name": "screen_capture", "description": "Takes a picture."]]]
            } else {
                reply = ["kind": PhoneToolWire.callResult, "id": id, "result": ["content": content, "isError": isError]]
            }
            let encoded = PhoneToolWire.encode(reply)
            Task { @MainActor in if let link { channels.receive(encoded, link: link) } }
        })
        let tools = DeviceTools(asker: { "node-server" }, approver: { _, _, _ in false }, targets: {
            channels.reachable.map { DeviceToolTarget(id: $0.id, name: $0.name, remote: ChannelDeviceRemote(channels: channels, device: $0)) }
        })
        _ = await tools.list()
        return await tools.call("office_pc__screen_capture", arguments: [:], agent: "claude").result
    }

    private func blocks(_ result: [String: Any]) -> [[String: Any]] { result["content"] as? [[String: Any]] ?? [] }

    private func jpeg(_ size: Int) -> String { Data(repeating: 0xFF, count: size).base64EncodedString() }

    func testAnImageBlockFromADeviceReachesTheAgentsResultByteForByte() async {
        let picture = jpeg(5000)
        let result = await call([
            ["type": "text", "text": "Display 1 of 2, 2560x1440, scaled to 1920x1080, JPEG 412 KB."],
            ["type": "image", "data": picture, "mimeType": "image/jpeg"],
        ])
        let content = blocks(result)
        XCTAssertEqual(content.count, 2)
        XCTAssertEqual(content[0]["type"] as? String, "text")
        XCTAssertEqual(content[0]["text"] as? String, "Display 1 of 2, 2560x1440, scaled to 1920x1080, JPEG 412 KB.")
        XCTAssertEqual(content[1]["type"] as? String, "image")
        XCTAssertEqual(content[1]["data"] as? String, picture)
        XCTAssertEqual(content[1]["mimeType"] as? String, "image/jpeg")
        XCTAssertEqual(result["isError"] as? Bool, false)
    }

    func testAPngPassesAndSeveralImagesKeepTheirOrder() async {
        let (a, b) = (jpeg(10), jpeg(20))
        let content = blocks(await call([["type": "image", "data": a, "mimeType": "image/png"], ["type": "image", "data": b, "mimeType": "image/jpeg"]]))
        XCTAssertEqual(content.compactMap { $0["data"] as? String }, [a, b])
    }

    func testABlockOfAnotherTypeOrWithBadDataIsLeftOutWithATextLine() async {
        let good = jpeg(100)
        let result = await call([
            ["type": "image", "data": good, "mimeType": "image/gif"],
            ["type": "image", "data": "not base64 !!", "mimeType": "image/jpeg"],
            ["type": "image", "data": "", "mimeType": "image/png"],
            ["type": "image", "mimeType": "image/png"],
            ["type": "image", "data": good],
            ["type": "resource", "text": "ignored"],
            ["type": "image", "data": good, "mimeType": "image/jpeg"],
        ])
        let content = blocks(result)
        XCTAssertEqual(content.filter { $0["type"] as? String == "image" }.count, 1)
        let text = content.first?["text"] as? String ?? ""
        XCTAssertEqual(text.components(separatedBy: "[an image was left out:").count - 1, 5, text)
        XCTAssertTrue(text.contains("[an image was left out: its type is not image/jpeg or image/png]"))
        XCTAssertTrue(text.contains("[an image was left out: its data is not valid base64]"))
        XCTAssertTrue(text.contains("[an image was left out: it has no data]"))
        XCTAssertEqual(content.map { $0["type"] as? String }, ["text", "image"], "no block of another type goes on")
    }

    func testAnImageOverOneMebibyteIsLeftOutAndOneAtTheLimitPasses() async {
        let over = jpeg(RemoteToolResult.maxImageBytes + 1)
        let atLimit = jpeg(RemoteToolResult.maxImageBytes)
        let rejected = blocks(await call([["type": "image", "data": over, "mimeType": "image/jpeg"]]))
        XCTAssertEqual(rejected.count, 1)
        XCTAssertEqual(rejected[0]["text"] as? String, "[an image was left out: it is larger than 1 MiB]")
        let accepted = blocks(await call([["type": "image", "data": atLimit, "mimeType": "image/jpeg"]]))
        XCTAssertEqual(accepted.last?["data"] as? String, atLimit)
        // A string far beyond the limit is refused before it is decoded.
        let huge = String(repeating: "A", count: 4 * 1024 * 1024)
        let refused = blocks(await call([["type": "image", "data": huge, "mimeType": "image/jpeg"]]))
        XCTAssertEqual(refused[0]["text"] as? String, "[an image was left out: it is larger than 1 MiB]")
    }

    func testATextOnlyResultStaysTheSameAsBefore() async {
        let result = await call([["type": "text", "text": "09:00 Dentist"]])
        XCTAssertEqual(blocks(result).count, 1)
        XCTAssertEqual(blocks(result)[0]["text"] as? String, "09:00 Dentist")
        XCTAssertNil(result["images"])
    }

    func testABlockWithWronglyTypedFieldsDoesNotFailTheResult() async throws {
        let json = #"{"content":[{"type":"text","text":"a"},{"type":"image","data":5,"mimeType":["x"]},{"type":7,"text":false}],"isError":false}"#
        let result = try JSONDecoder().decode(RemoteToolResult.self, from: Data(json.utf8))
        XCTAssertTrue(result.images.isEmpty)
        XCTAssertTrue(result.text.hasPrefix("a\n[an image was left out"))
    }

    func testTheResultDecodesAndEncodesAsTextOnly() async throws {
        let json = #"{"content":[{"type":"text","text":"a"},{"type":"image","data":"AAAA","mimeType":"image/png"}],"isError":false}"#
        let result = try JSONDecoder().decode(RemoteToolResult.self, from: Data(json.utf8))
        XCTAssertEqual(result.images, [RemoteToolImage(data: "AAAA", mimeType: "image/png")])
        XCTAssertEqual(result.text, "a")
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? [String: Any]
        XCTAssertEqual((encoded?["content"] as? [[String: Any]])?.count, 1, "the Mac-to-Mac route stays text only")
    }
}
