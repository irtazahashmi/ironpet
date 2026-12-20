import XCTest
@testable import IronPetCore

/// Part BC: the bench copy reads the helper's Anthropic key from one file, only when it is a plain file of the user with mode 600
/// (S656). The key never appears in a message.
#if !os(Windows)
final class BenchKeyFileTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("benchkey-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    private func write(_ text: String, mode: Int = 0o600, name: String = "anthropic.env") throws -> String {
        let url = folder.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        return url.path
    }

    func testAModeSixHundredFileGivesItsKey() throws {
        let path = try write("ANTHROPIC_API_KEY=sk-ant-test-0123456789\n")
        XCTAssertEqual(BenchKeyFile.read(path: path), .key("sk-ant-test-0123456789"))
    }

    func testQuotesExportAndOtherLinesAreHandled() throws {
        let path = try write("# the bench key\nOTHER=1\nexport ANTHROPIC_API_KEY=\"sk-ant-quoted-99\"\n")
        XCTAssertEqual(BenchKeyFile.read(path: path), .key("sk-ant-quoted-99"))
    }

    func testAnyOtherModeIsRefusedAndTheMessageNamesNeitherTheKeyNorItsText() throws {
        for mode in [0o644, 0o640, 0o660, 0o700, 0o400] {
            let path = try write("ANTHROPIC_API_KEY=sk-ant-secret-xyz\n", mode: mode, name: "m\(mode).env")
            guard case .refused(let message) = BenchKeyFile.read(path: path) else { return XCTFail("mode \(String(mode, radix: 8)) was read") }
            XCTAssertEqual(message, "Bench key file refused: \(path) is not mode 600")
            XCTAssertFalse(message.contains("secret"))
        }
    }

    func testASymlinkAndADirectoryAreRefused() throws {
        let real = try write("ANTHROPIC_API_KEY=sk-ant-real\n")
        let link = folder.appendingPathComponent("link.env").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: real)
        XCTAssertEqual(BenchKeyFile.read(path: link), .refused("Bench key file refused: \(link) is not a plain file"))
        XCTAssertEqual(BenchKeyFile.read(path: folder.path), .refused("Bench key file refused: \(folder.path) is not a plain file"))
    }

    func testAFileOfAnotherOwnerIsRefused() throws {
        let path = try write("ANTHROPIC_API_KEY=sk-ant-real\n")
        XCTAssertEqual(BenchKeyFile.read(path: path, owner: UInt32(getuid()) &+ 1), .refused("Bench key file refused: \(path) is not owned by this user"))
    }

    func testAMissingFileAndAFileWithoutTheLineAreNotKeys() throws {
        XCTAssertEqual(BenchKeyFile.read(path: folder.appendingPathComponent("none.env").path), .missing)
        let path = try write("SOMETHING_ELSE=1\n")
        XCTAssertEqual(BenchKeyFile.read(path: path), .refused("Bench key file refused: \(path) has no ANTHROPIC_API_KEY line"))
        let empty = try write("ANTHROPIC_API_KEY=\n", name: "empty.env")
        XCTAssertEqual(BenchKeyFile.read(path: empty), .refused("Bench key file refused: \(empty) has no ANTHROPIC_API_KEY line"))
    }
}

#endif

/// The WAV the bench feeds through the helper's speech path: 16 kHz, 16-bit, mono, as `say` writes it (S702).
final class BenchWavTests: XCTestCase {
    private func wav(rate: UInt32 = 16_000, bits: UInt16 = 16, channels: UInt16 = 1, samples: [Int16]) -> Data {
        func u32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * UInt32($0))) & 0xFF) } }
        func u16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
        let data = samples.flatMap { u16(UInt16(bitPattern: $0)) }
        var bytes = Array("RIFF".utf8) + u32(UInt32(36 + data.count)) + Array("WAVE".utf8)
        bytes += Array("fmt ".utf8) + u32(16) + u16(1) + u16(channels) + u32(rate) + u32(rate * UInt32(channels) * UInt32(bits / 8))
        bytes += u16(channels * bits / 8) + u16(bits) + Array("data".utf8) + u32(UInt32(data.count)) + data
        return Data(bytes)
    }

    func testSixteenBitMonoSixteenKilohertzBecomesFloats() throws {
        let floats = try BenchWav.samples(wav(samples: [0, 16_384, -16_384, 32_767]))
        XCTAssertEqual(floats.count, 4)
        XCTAssertEqual(floats[1], 0.5, accuracy: 0.0001)
        XCTAssertEqual(floats[2], -0.5, accuracy: 0.0001)
    }

    func testAnotherFormatIsRefusedWithTheReason() {
        XCTAssertThrowsError(try BenchWav.samples(wav(rate: 44_100, samples: [0]))) { XCTAssertEqual($0 as? BenchWav.Failure, .format("44100 Hz, 16-bit, 1 channel(s); it must be 16000 Hz, 16-bit, mono")) }
        XCTAssertThrowsError(try BenchWav.samples(wav(channels: 2, samples: [0, 0]))) { XCTAssertEqual($0 as? BenchWav.Failure, .format("16000 Hz, 16-bit, 2 channel(s); it must be 16000 Hz, 16-bit, mono")) }
        XCTAssertThrowsError(try BenchWav.samples(Data("not a wav".utf8))) { XCTAssertEqual($0 as? BenchWav.Failure, .notWav) }
    }

    func testAChunkBeforeTheDataChunkIsSkipped() throws {
        var data = wav(samples: [8_192])
        let list = Data(Array("LIST".utf8) + [4, 0, 0, 0, 1, 2, 3, 4])
        data.insert(contentsOf: list, at: 36)
        XCTAssertEqual(try BenchWav.samples(data).first ?? 0, 0.25, accuracy: 0.0001)
    }

    func testTheEndOfSpeechIsTheLastSampleAboveTheNoiseFloorNotTheEndOfTheFile() {
        var samples = [Float](repeating: 0, count: 16_000)           // 1 s of silence
        samples += [Float](repeating: 0.3, count: 8_000)             // 0.5 s of voice, ends at 1.5 s
        samples += [Float](repeating: 0.001, count: 16_000)          // 1 s of hiss below the floor
        XCTAssertEqual(BenchWav.speechEnd(samples), 1.5, accuracy: 0.001)
        XCTAssertEqual(BenchWav.speechEnd([Float](repeating: 0, count: 100)), 0)
        XCTAssertEqual(BenchWav.speechEnd([]), 0)
    }
}
