import AppKit
import XCTest
@testable import IronPetKit
@testable import IronPet
@testable import IronPetCore

/// The pet gallery routes of the desktop app: the list with hashes, choosing, Reset, adding a sheet and the "Build a new pet" prompt,
/// for the first pet and for a second one, over a real listener and in-memory stores.
@MainActor
final class RemotePetGalleryTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var registry: AgentRegistry!
    private var token = ""
    private var root: URL!
    private var seen: [APIEvent] = []

    override func setUp() async throws {
        TestMemory.isolate()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-pet-gallery-\(UUID().uuidString)")
        for name in ["bundled", "pets", "backgrounds"] { try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true) }
        registry = AgentRegistry(database: APITestSupport.memoryDatabase())
        h = RemoteServerHarness(petAssets: MacPetAssets(library: root.appendingPathComponent("pets"), bundled: root.appendingPathComponent("bundled"),
                                                        backgrounds: root.appendingPathComponent("backgrounds")), agents: registry)
        seen = []
        h.events.subscribe { [unowned self] in seen.append($0) }
        try await h.start()
        token = try await h.pairDevice().token
        // The controller closes a listener the settings do not ask for, and every settings change makes it look. Ask for this one.
        h.api.settings.update { $0.remote.enabled = true; $0.remote.port = h.port }
        await h.controller.settled()
        _ = try sheet("ghost.png", in: "bundled", shade: 10)
    }

    override func tearDown() async throws {
        await h.stop()
        try? FileManager.default.removeItem(at: root)
    }

    private func sheetData(width: Int = 1536, height: Int = 2288, shade: UInt8 = 0) throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                                                 hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        if let data = rep.bitmapData { data[0] = shade; data[3] = 255 }
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    @discardableResult
    private func sheet(_ name: String, in folder: String, shade: UInt8 = 0) throws -> URL {
        let url = root.appendingPathComponent(folder).appendingPathComponent(name)
        try sheetData(shade: shade).write(to: url)
        return url
    }

    private func secondPet() throws -> String { try registry.create(name: "Bunny", agentCli: "claude").id }

    private func list(agent: String? = nil) async throws -> [String: Any] {
        let reply = try await h.request("GET", "/v1/settings/pets" + (agent.map { "?agent=\($0)" } ?? ""), token: token)
        XCTAssertEqual(reply.status, 200)
        return reply.json
    }

    private func entries(_ json: [String: Any]) -> [[String: Any]] { json["pets"] as? [[String: Any]] ?? [] }

    private func id(of name: String, in json: [String: Any]) throws -> String {
        try XCTUnwrap(entries(json).first { $0["name"] as? String == name }?["id"] as? String)
    }

    private func upload(_ data: Data, name: String = "red fox.png", agent: String? = nil, token: String? = nil) async throws -> RemoteReply {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(h.port)/v1/settings/pets" + (agent.map { "?agent=\($0)" } ?? ""))!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token ?? self.token)", forHTTPHeaderField: "Authorization")
        request.setValue(name.addingPercentEncoding(withAllowedCharacters: .alphanumerics), forHTTPHeaderField: "X-File-Name")
        request.httpBody = data
        let (body, response) = try await h.session.data(for: request)
        return RemoteReply(status: (response as! HTTPURLResponse).statusCode, data: body, headers: [:])
    }

    private var petFiles: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("pets").path)) ?? []).sorted() }

    // MARK: S1

    func testTheListHasAHashPerSheetTheFormatsAndMarksTheCurrentPetOfEachPet() async throws {
        let fox = try sheet("fox.png", in: "pets", shade: 20)
        let second = try secondPet()
        h.api.settings.update { $0.pet.sprite = PetLibrary.tildePath(fox) }
        try registry.update(second, AgentRecordPatch(pet: .some(PetLibrary.tildePath(root.appendingPathComponent("bundled/ghost.png")))))
        let first = try await list()
        XCTAssertEqual(first["formats"] as? [String], ["PNG", "WebP"])
        XCTAssertEqual(entries(first).filter { $0["selected"] as? Bool == true }.compactMap { $0["name"] as? String }, ["Fox"])
        XCTAssertEqual(first["has_image"] as? Bool, true)
        let hashes = entries(first).compactMap { $0["sha256"] as? String }
        XCTAssertEqual(hashes.count, 2)
        let manifest = try await h.request("GET", "/v1/assets/manifest", token: token)
        let manifestHashes = (manifest.json["assets"] as? [[String: Any]] ?? []).compactMap { $0["sha256"] as? String }
        XCTAssertTrue(hashes.allSatisfy(manifestHashes.contains), "a tile's hash is the one the asset route serves")
        let other = try await list(agent: second)
        XCTAssertEqual(entries(other).filter { $0["selected"] as? Bool == true }.compactMap { $0["name"] as? String }, ["Ghost"])
        XCTAssertEqual(entries(other).map { $0["id"] as? String }, entries(first).map { $0["id"] as? String }, "ids are the same for every pet")
        XCTAssertFalse(String(decoding: try JSONSerialization.data(withJSONObject: first), as: UTF8.self).contains(root.path), "no path on the wire")
        let unknown = try await h.request("GET", "/v1/settings/pets?agent=nope", token: token)
        XCTAssertEqual(unknown.status, 404)
    }

    // MARK: S2

    func testChoosingASheetForTheFirstPetSetsTheSpriteAndOneForASecondPetWritesItsTildePath() async throws {
        let fox = try sheet("fox.png", in: "pets", shade: 20)
        let second = try secondPet()
        let foxID = try id(of: "Fox", in: try await list())
        seen = []
        let old = try await h.request("POST", "/v1/settings/pet", token: token, body: ["id": foxID])
        XCTAssertEqual(old.status, 200, "an old phone that sends only the id keeps working")
        XCTAssertEqual(h.api.settings.config.pet.sprite.map(PetLibrary.standardized), PetLibrary.standardized(fox.path))
        XCTAssertEqual(seen.filter { $0.kind == .assetsChanged }.count, 1)
        seen = []
        let reply = try await h.request("POST", "/v1/settings/pet", token: token, body: ["id": foxID, "agent": second])
        XCTAssertEqual(reply.status, 200)
        let written = try XCTUnwrap(try registry.get(second)?.pet)
        XCTAssertEqual(PetLibrary.standardized(written), PetLibrary.standardized(fox.path), "the record gets the sheet's path, not the opaque id")
        XCTAssertTrue(written.hasSuffix("/pets/fox.png"), written)
        XCTAssertEqual(seen.filter { $0.kind == .assetsChanged }.count, 1)
        let other = try await list(agent: second)
        XCTAssertEqual(entries(other).filter { $0["selected"] as? Bool == true }.compactMap { $0["name"] as? String }, ["Fox"])
        let missing = try await h.request("POST", "/v1/settings/pet", token: token, body: ["id": "nope", "agent": second])
        XCTAssertEqual(missing.status, 404)
    }

    // MARK: S3

    func testBuildAnswersThePromptAndRefusesAnEmptyDescription() async throws {
        let reply = try await h.request("POST", "/v1/settings/pets/build", token: token, body: ["description": "  a red fox with a scarf "])
        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual(reply.json["prompt"] as? String, "/ironpet-pets a red fox with a scarf")
        for body in [[:], ["description": "   "]] as [[String: Any]] {
            let bad = try await h.request("POST", "/v1/settings/pets/build", token: token, body: body)
            XCTAssertEqual(bad.status, 400)
        }
        let none = try await h.request("POST", "/v1/settings/pets/build", body: ["description": "x"])
        XCTAssertEqual(none.status, 401)
    }

    // MARK: S4, S7

    func testAnUploadedSheetLandsInThePetsFolderIsListedAndSelectedForTheFirstPet() async throws {
        let reply = try await upload(try sheetData(height: 2288, shade: 40))
        XCTAssertEqual(reply.status, 200, String(decoding: reply.data, as: UTF8.self))
        XCTAssertEqual(petFiles, ["red-fox.png"], "the copy is named after the sanitized file name")
        let json = try await list()
        let fox = try XCTUnwrap(entries(json).first { $0["name"] as? String == "Red fox" })
        XCTAssertEqual(fox["selected"] as? Bool, true)
        XCTAssertEqual(h.api.settings.config.pet.sprite.map { ($0 as NSString).lastPathComponent }, "red-fox.png")
        // A second device sees it too.
        let second = try await h.pairDevice()
        let seenByOther = try await h.request("GET", "/v1/settings/pets", token: second.token)
        XCTAssertTrue(entries(seenByOther.json).contains { $0["name"] as? String == "Red fox" })
        // The same name again is copied under an unused name, never over the first.
        let again = try await upload(try sheetData(shade: 50))
        XCTAssertEqual(again.status, 200)
        XCTAssertEqual(petFiles, ["red-fox-2.png", "red-fox.png"])
    }

    func testAnUploadForASecondPetSetsItsRecordAndLeavesTheFirstPetAlone() async throws {
        let second = try secondPet()
        let reply = try await upload(try sheetData(shade: 60), agent: second)
        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual((try registry.get(second)?.pet).map { ($0 as NSString).lastPathComponent }, "red-fox.png")
        XCTAssertNil(h.api.settings.config.pet.sprite)
    }

    // MARK: S5

    func testAWrongFileChangesNothing() async throws {
        let text = try await upload(Data("hello".utf8), name: "notes.txt")
        XCTAssertEqual(text.status, 415)
        XCTAssertTrue(String(decoding: text.data, as: UTF8.self).contains("PNG or WebP"))
        let small = try await upload(try sheetData(height: 2000), name: "small.png")
        XCTAssertEqual(small.status, 422)
        XCTAssertTrue(String(decoding: small.data, as: UTF8.self).contains("1536 px wide, 8 columns of 192×208 cells"))
        let empty = try await upload(Data())
        XCTAssertEqual(empty.status, 400)
        XCTAssertEqual(petFiles, [])
        XCTAssertNil(h.api.settings.config.pet.sprite)
    }

    func testASheetOverOneMiBReachesTheRouteInsteadOfTheBodyLimit() async throws {
        var big = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        big.append(Data(repeating: 7, count: 2 << 20))
        let reply = try await upload(big, name: "big.png")
        XCTAssertEqual(reply.status, 422, "the route answers, not the general body limit")
        XCTAssertEqual(petFiles, [])
    }

    // MARK: S6

    func testResetPutsTheFirstPetAndASecondPetBackOnTheDefaultImage() async throws {
        let fox = try sheet("fox.png", in: "pets", shade: 20)
        let second = try secondPet()
        h.api.settings.update { $0.pet.sprite = PetLibrary.tildePath(fox) }
        try registry.update(second, AgentRecordPatch(pet: .some(PetLibrary.tildePath(fox))))
        seen = []
        let first = try await h.request("POST", "/v1/settings/pet", token: token, body: ["reset": true])
        XCTAssertEqual(first.status, 200)
        XCTAssertNil(h.api.settings.config.pet.sprite)
        XCTAssertEqual(seen.filter { $0.kind == .assetsChanged }.count, 1)
        seen = []
        let other = try await h.request("POST", "/v1/settings/pet", token: token, body: ["reset": true, "agent": second])
        XCTAssertEqual(other.status, 200)
        XCTAssertNil(try registry.get(second)?.pet)
        XCTAssertEqual(seen.filter { $0.kind == .assetsChanged }.count, 1)
        let after = try await list(agent: second)
        XCTAssertEqual(after["has_image"] as? Bool, false)
        XCTAssertEqual(FileManager.default.fileExists(atPath: fox.path), true, "Reset never deletes a sheet")
    }
}
