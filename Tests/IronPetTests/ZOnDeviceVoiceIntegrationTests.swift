import AVFoundation
import XCTest
@testable import IronPet
@testable import IronPetCore
import IronPetKit

/// Downloads the real on-device models (about 850 MB), runs them, and removes them. Runs only with `IRONPET_REAL_MODELS=1`.
/// `IRONPET_COMPARE_URL` (for example `http://127.0.0.1:8178/v1`) adds the same clips through an OpenAI-compatible server for a
/// speed and quality comparison. The Z prefix makes it run last, after the tests that must not see Core ML loaded.
@MainActor
final class ZOnDeviceVoiceIntegrationTests: XCTestCase {
    private let reference = "Good morning everyone. Thanks for joining the call today. I want to start with the plan for the next release, because the schedule has moved and a few things depend on it."

    private func say(_ text: String, to url: URL) throws -> [Int16] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        process.arguments = ["-v", "Samantha", "-o", url.path, "--data-format=LEI16@16000", text]
        try process.run()
        process.waitUntilExit()
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let data = try XCTUnwrap(buffer.floatChannelData)
        return UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength)).map { Int16(max(-1, min(1, $0)) * 32767) }
    }

    /// Word error rate against `reference`, ignoring case and punctuation.
    private func wer(_ hypothesis: String) -> Double {
        func words(_ s: String) -> [String] {
            s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        }
        let r = words(reference), h = words(hypothesis)
        var row = Array(0...h.count)
        for i in 1...r.count {
            var previous = row[0]
            row[0] = i
            for j in 1...max(h.count, 1) where j <= h.count {
                let current = row[j]
                row[j] = min(row[j] + 1, row[j - 1] + 1, previous + (r[i - 1] == h[j - 1] ? 0 : 1))
                previous = current
            }
        }
        return Double(row[h.count]) / Double(r.count)
    }

    private func seconds(_ block: () async throws -> Void) async rethrows -> Double {
        let start = Date()
        try await block()
        return Date().timeIntervalSince(start)
    }

    private func report(_ line: String) {
        print("ONDEVICE-REPORT \(line)")
    }

    func testRealModelsDownloadResumeTranscribeSpeakAndRemove() async throws {
        guard ProcessInfo.processInfo.environment["IRONPET_REAL_MODELS"] == "1" else { throw XCTSkip("Set IRONPET_REAL_MODELS=1 to download the models.") }
        let suite = "ironpet.test.real." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let engine = FluidSpeechEngine()
        let models = OnDeviceVoiceModels(defaults: defaults, engine: engine)
        XCTAssertEqual(models.totalBytesOnDisk, 0, "start from a Mac without the models")
        let mb = { (bytes: Int64) in String(format: "%.0f MB", Double(bytes) / 1_000_000) }

        // S5: interrupt a real download part way, then resume it.
        models.download(.transcription)
        try await Task.sleep(for: .seconds(20))
        models.cancel()
        await models.waitForDownloads()
        let partial = models.bytesOnDisk(.transcription)
        report("S5 interrupted after 20 s: state=\(models.state(.transcription)) kept=\(mb(partial))")
        XCTAssertGreaterThan(partial, 0)
        let resumeSeconds = await seconds {
            models.downloadAll()
            await models.waitForDownloads()
        }
        report("S5 resumed and finished both in \(Int(resumeSeconds)) s: stt=\(models.state(.transcription)) tts=\(models.state(.speech))")
        XCTAssertTrue(models.isReady)
        let sttBytes = models.bytesOnDisk(.transcription), ttsBytes = models.bytesOnDisk(.speech)
        report("S4 on disk after download: stt=\(mb(sttBytes)) tts=\(mb(ttsBytes)) total=\(mb(models.totalBytesOnDisk))")
        XCTAssertNotNil(OnDeviceSpeech.shared.engine)

        // Quality and speed: one spoken clip, on this Mac and (when given) on the server.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-real-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let clip = try say(reference, to: dir.appendingPathComponent("a.wav"))
        let clipWav = WAV.encode(clip)
        let clipSeconds = Double(clip.count) / 16_000
        let local = Transcriber(baseURL: "http://unused.invalid/v1", model: "m", onDevice: OnDeviceSpeech.shared)
        _ = try await local.transcribe(wav: clipWav) // loads the model; not timed
        var localText = ""
        let localTime = try await seconds { localText = try await local.transcribe(wav: clipWav) }
        report("QUALITY on-device (\(String(format: "%.1f", clipSeconds)) s clip) \(String(format: "%.2f", localTime)) s WER=\(String(format: "%.3f", wer(localText))) text=\"\(localText)\"")

        let compare = ProcessInfo.processInfo.environment["IRONPET_COMPARE_URL"]
        if let compare {
            let server = Transcriber(baseURL: compare, model: "mlx-community/parakeet-tdt-0.6b-v3", timeout: 600)
            _ = try? await server.transcribe(wav: clipWav) // loads the model on the server
            var serverText = ""
            let serverTime = try await seconds { serverText = try await server.transcribe(wav: clipWav) }
            report("QUALITY server same model \(String(format: "%.2f", serverTime)) s WER=\(String(format: "%.3f", wer(serverText))) text=\"\(serverText)\"")
        }

        // S2: a 30-minute recording, built from the clip with a pause between repeats.
        let pause = [Int16](repeating: 0, count: 16_000 * 2)
        var long: [Int16] = []
        while long.count < 16_000 * 60 * 30 { long += clip + pause }
        let longWav = WAV.encode(long)
        let longMinutes = Double(long.count) / 16_000 / 60
        var segments: [TimedSegment] = []
        let longTime = try await seconds { segments = try await local.transcribeSegments(wav: longWav) }
        report("S2 on-device \(String(format: "%.1f", longMinutes)) min of audio transcribed in \(String(format: "%.1f", longTime)) s (\(String(format: "%.0f", longMinutes * 60 / longTime))x real time), \(segments.count) segments, last segment ends \(String(format: "%.0f", segments.last?.end ?? 0)) s")
        // The same audio the way a meeting sends it: 30-second chunks.
        var chunked = 0
        let chunkTime = try await seconds {
            for start in stride(from: 0, to: long.count, by: 16_000 * 30) {
                chunked += try await local.transcribeSegments(wav: WAV.encode(Array(long[start..<min(long.count, start + 16_000 * 30)]))).count
            }
        }
        report("S2 on-device in 30 s chunks: \(Int(chunkTime)) s, \(chunked) segments")
        if let compare {
            let server = Transcriber(baseURL: compare, model: "mlx-community/parakeet-tdt-0.6b-v3", timeout: 1800)
            var serverChunks = 0
            let serverChunkTime = try await seconds {
                for start in stride(from: 0, to: long.count, by: 16_000 * 30) {
                    serverChunks += try await server.transcribeSegments(wav: WAV.encode(Array(long[start..<min(long.count, start + 16_000 * 30)]))).count
                }
            }
            report("S2 server in 30 s chunks: \(Int(serverChunkTime)) s, \(serverChunks) segments")
        }

        // Speech.
        let speaker = Synthesizer(baseURL: "http://unused.invalid/v1", model: "m", voice: "am_puck", onDevice: OnDeviceSpeech.shared)
        _ = try await speaker.speak("Warm up.")
        var audio = Data()
        let speakTime = try await seconds { audio = try await speaker.speak("The build finished and all tests passed.") }
        let spoken = WAV.duration(of: audio) ?? 0
        report("TTS on-device \(String(format: "%.2f", speakTime)) s for \(String(format: "%.1f", spoken)) s of audio")
        XCTAssertGreaterThan(spoken, 1)
        if let compare {
            let server = Synthesizer(baseURL: compare, model: "mlx-community/Kokoro-82M-bf16", voice: "am_puck", timeout: 300)
            _ = try? await server.speak("Warm up.")
            var serverAudio = Data()
            let serverSpeak = try await seconds { serverAudio = try await server.speak("The build finished and all tests passed.") }
            report("TTS server \(String(format: "%.2f", serverSpeak)) s for \(String(format: "%.1f", WAV.duration(of: serverAudio) ?? 0)) s of audio")
        }

        // S4: Remove frees the space and voice shows as not set up.
        await models.removeAll()
        report("S4 after Remove: on disk=\(mb(models.totalBytesOnDisk)) isReady=\(models.isReady) engine=\(OnDeviceSpeech.shared.engine == nil ? "none" : "still set")")
        XCTAssertEqual(models.totalBytesOnDisk, 0)
        XCTAssertFalse(models.isReady)
        XCTAssertNil(OnDeviceSpeech.shared.engine)
        do {
            _ = try await local.transcribe(wav: clipWav)
            XCTFail("expected notSetUp after Remove")
        } catch {
            XCTAssertEqual(error as? OnDeviceSpeechError, .notSetUp)
        }
    }
}
