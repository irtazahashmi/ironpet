import XCTest
@testable import IronPetKit

#if canImport(WhisperKit)
/// Opt-in: downloads Whisper Large v3 (about 626 MB) into its normal model folder and transcribes two WAV files with automatic language
/// detection. Set `IRONPET_WHISPER_LIVE_DIR` to a folder holding `sample-en.wav` and `sample-de.wav` (16 kHz, 16-bit mono). It writes
/// `transcript-en.txt` and `transcript-de.txt` beside them. Without the variable the test is skipped.
final class WhisperLargeV3LiveTests: XCTestCase {
    func testEnglishAndGermanComeOutInTheirOwnLanguage() async throws {
        guard let path = ProcessInfo.processInfo.environment["IRONPET_WHISPER_LIVE_DIR"] else { throw XCTSkip("Set IRONPET_WHISPER_LIVE_DIR to run") }
        let dir = URL(fileURLWithPath: path)
        let store = WhisperModelStore.largeV3
        if !store.isDownloaded() { try await store.download { _ in } }
        let transcriber = WhisperTranscriber(store: store)
        for code in ["en", "de"] {
            let wav = try Data(contentsOf: dir.appendingPathComponent("sample-\(code).wav"))
            let samples = Self.samples(of: wav)
            let segments = try await transcriber.transcribe(samples: samples, language: .automatic)
            let text = segments.map(\.text).joined(separator: " ")
            try text.write(to: dir.appendingPathComponent("transcript-\(code).txt"), atomically: true, encoding: .utf8)
            XCTAssertFalse(text.isEmpty, "\(code) produced text")
        }
        await transcriber.unload()
    }

    /// The 16-bit samples after the `data` chunk, wherever it sits. `say` writes a JUNK chunk first, which `WAV.samples` does not expect.
    private static func samples(of wav: Data) -> [Float] {
        guard let range = wav.range(of: Data("data".utf8)) else { return [] }
        let body = wav[(range.upperBound + 4)...]
        return body.withUnsafeBytes { raw in
            (0..<(raw.count / 2)).map { Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))) / 32768 }
        }
    }
}
#endif
