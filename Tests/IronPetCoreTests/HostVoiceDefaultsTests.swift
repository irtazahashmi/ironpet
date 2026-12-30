import XCTest
import IronPetKit
@testable import IronPetCore

/// A Windows or Linux host with no voice provider in its config and no voice key runs speech on its own computer. A key, or a named
/// provider, keeps what the host had before.
final class HostVoiceDefaultsTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("host-voice-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func file(_ json: String?) throws -> URL {
        let url = directory.appendingPathComponent("config.json")
        if let json { try Data(json.utf8).write(to: url) }
        return url
    }

    func testNoProviderAndNoKeyUsesTheModelsOnThisComputer() throws {
        for json in [nil, "{}", #"{"voice": {"enabled": true}}"#] {
            let (config, error) = Config.load(from: try file(json), hostVoiceKeyIsSet: { false })
            XCTAssertNil(error)
            XCTAssertEqual(config.voice.provider, .onDevice, json ?? "no file")
            XCTAssertEqual(config.voice.transcriptionModel, .whisperSmall)
            XCTAssertEqual(config.speech.onDeviceModel, .supertonic3)
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("config.json"))
        }
    }

    func testAVoiceKeyKeepsTheVoiceServer() throws {
        let (config, _) = Config.load(from: try file("{}"), hostVoiceKeyIsSet: { true })
        XCTAssertEqual(config.voice.provider, .server)
        XCTAssertEqual(config.voice.transcriptionModel, .parakeetUltra)
        XCTAssertEqual(config.speech.onDeviceModel, .kokoro)
    }

    func testANamedProviderIsKept() throws {
        let (server, _) = Config.load(from: try file(#"{"voice": {"provider": "server"}}"#), hostVoiceKeyIsSet: { false })
        XCTAssertEqual(server.voice.provider, .server)
        let (device, _) = Config.load(from: try file(#"{"voice": {"provider": "onDevice", "transcriptionModel": "whisper-turbo"}}"#), hostVoiceKeyIsSet: { false })
        XCTAssertEqual(device.voice.provider, .onDevice)
        XCTAssertEqual(device.voice.transcriptionModel, .whisperTurbo, "a model the file names stays")
    }

    func testTheMacAndThePhoneKeepTheServerDefault() throws {
        let (config, _) = Config.load(from: try file("{}"))
        XCTAssertEqual(config.voice.provider, .server)
        XCTAssertEqual(Config().voice.provider, .server)
    }
}
