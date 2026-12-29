import AppKit
import CoreImage
import CoreVideo
import XCTest
import IronPetKit
@testable import IronPetMacServer

/// Opt-in: runs one speech action many times and prints the graphics footprint after each run. Set `IRONPET_GPU_LEAK_LIVE` to the
/// action (`parakeet`, `parakeet-reload`, `switch`, `kokoro`, `kokoro-reload`). Needs the models in FluidAudio's cache. Without the
/// variable the test is skipped.
final class GraphicsLeakLiveTests: XCTestCase {
    private static let runs = Int(ProcessInfo.processInfo.environment["IRONPET_GPU_LEAK_RUNS"] ?? "") ?? 6

    /// Speech from `say`, cut or repeated to `seconds`, so the decoders run on words and not on a tone.
    private func clip(seconds: Double, seed: Int = 0) -> [Float] {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("gpu-leak-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", "Samantha", "-o", url.path, "--data-format=LEI16@16000", String(repeating: "Good morning everyone, thanks for joining the call today. ", count: max(1, Int(seconds / 4)))]
        try? say.run()
        say.waitUntilExit()
        guard let data = try? Data(contentsOf: url), let range = data.range(of: Data("data".utf8)) else { return [] }
        return data[(range.upperBound + 4)...].withUnsafeBytes { raw in
            (0..<(raw.count / 2)).map { Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))) / 32768 }
        }
    }

    private func measure(_ label: String, _ action: (Int) async throws -> Void) async throws -> [GraphicsFootprintProbe.Reading] {
        var readings: [GraphicsFootprintProbe.Reading] = []
        let before = try XCTUnwrap(GraphicsFootprintProbe.read())
        print("GPU-LEAK \(label) start: \(before)")
        for run in 1...Self.runs {
            try await action(run)
            let reading = try XCTUnwrap(GraphicsFootprintProbe.read())
            readings.append(reading)
            print("GPU-LEAK \(label) run \(run): \(reading), regions of 185.9M: \(GraphicsFootprintProbe.regionCount(sizePrefix: "185.9M"))")
        }
        return readings
    }

    /// A picture of text, `width` by `height` pixels, as a window screenshot would be.
    private func picture(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let graphics = NSGraphicsContext(cgContext: context, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        for line in 0..<max(1, height / 40) {
            ("Meeting notes about the release plan, line \(line)" as NSString).draw(at: NSPoint(x: 20, y: height - 40 * (line + 1)),
                withAttributes: [.font: NSFont.systemFont(ofSize: 18), .foregroundColor: NSColor.black])
        }
        NSGraphicsContext.restoreGraphicsState()
        return try XCTUnwrap(context.makeImage())
    }

    func testLive() async throws {
        guard let action = ProcessInfo.processInfo.environment["IRONPET_GPU_LEAK_LIVE"] else { throw XCTSkip("Set IRONPET_GPU_LEAK_LIVE to run") }
        let parakeet = ParakeetV3Transcriber()
        switch action {
        case "parakeet":
            _ = try await measure(action) { _ in _ = try await parakeet.transcribe(samples: clip(seconds: 5)) }
        case "parakeet-lengths":
            _ = try await measure(action) { run in _ = try await parakeet.transcribe(samples: clip(seconds: Double(2 + run * 3))) }
        case "parakeet-reload":
            _ = try await measure(action) { _ in
                _ = try await parakeet.transcribe(samples: clip(seconds: 5))
                await parakeet.unload()
            }
        case "ocr-same":
            let image = try picture(width: 1600, height: 1000)
            _ = try await measure(action) { _ in XCTAssertNotNil(ScreenOCR.recognize(image)) }
        case "ocr-sizes":
            _ = try await measure(action) { run in XCTAssertNotNil(ScreenOCR.recognize(try picture(width: 1200 + run * 37, height: 800 + run * 23))) }
        case "diarize", "diarize-sizes", "diarize-cycle":
            let diarizer = FluidDiarizer()
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("gpu-leak-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            _ = try await measure(action) { run in
                let wav = folder.appendingPathComponent("chunk-\(run).wav")
                let words = String(repeating: "Good morning everyone, thanks for joining the call today. ", count: action == "diarize" ? 4 : action == "diarize-cycle" ? [6, 2, 4, 3][run % 4] : 2 + run * 2)
                let say = Process()
                say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
                say.arguments = ["-v", run % 2 == 0 ? "Samantha" : "Daniel", "-o", wav.path, "--data-format=LEI16@16000", words]
                try say.run()
                say.waitUntilExit()
                let result = try await diarizer.diarize(wav: wav)
                print("GPU-LEAK diarize run \(run): \(result.speakers.count) speakers")
            }
        case "ciimage-new-context", "ciimage-shared-context":
            let shared = CIContext(options: [.useSoftwareRenderer: false])
            _ = try await measure(action) { _ in
                var buffer: CVPixelBuffer?
                CVPixelBufferCreate(nil, 5120, 2880, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
                let image = CIImage(cvPixelBuffer: try XCTUnwrap(buffer))
                let context = action == "ciimage-new-context" ? CIContext() : shared
                XCTAssertNotNil(context.createCGImage(image, from: image.extent))
            }
        case "concurrent":
            #if canImport(WhisperKit)
            let whisper = WhisperTranscriber(store: .turbo)
            if !WhisperModelStore.turbo.isDownloaded() { try await WhisperModelStore.turbo.download { _ in } }
            let diarizer = FluidDiarizer()
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("gpu-leak-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let wav = folder.appendingPathComponent("chunk.wav")
            let say = Process()
            say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            say.arguments = ["-o", wav.path, "--data-format=LEI16@16000", String(repeating: "Good morning everyone, thanks for joining the call today. ", count: 4)]
            try say.run()
            say.waitUntilExit()
            let samples = clip(seconds: 12)
            _ = try await measure(action) { _ in
                async let a = whisper.transcribe(samples: samples)
                async let b = parakeet.transcribe(samples: samples)
                async let c = parakeet.transcribeText(samples: samples)
                async let d = diarizer.diarize(wav: wav)
                _ = try await (a, b, c, d)
            }
            #else
            throw XCTSkip("WhisperKit is not linked")
            #endif
        case "supertonic":
            if !SupertonicModelStore.isDownloaded() { try await SupertonicModelStore.download { _ in } }
            let voice = SupertonicSynthesizer()
            _ = try await measure(action) { _ in _ = try await voice.synthesize("This is a short test sentence.") }
        case "supertonic-reload":
            let voice = SupertonicSynthesizer()
            _ = try await measure(action) { _ in
                _ = try await voice.synthesize("This is a short test sentence.")
                await voice.unload()
            }
        case "screen-display", "screen-display-sizes", "screen-ocr":
            let display = CGMainDisplayID()
            _ = try await measure(action) { run in
                let size: (width: Int, height: Int)? = action == "screen-display-sizes" ? (1000 + run * 61, 700 + run * 37) : nil
                let image = await Task.detached { ScreenOCR.screenshot(ofDisplay: display, size: size) }.value
                XCTAssertNotNil(image)
                if action == "screen-ocr", let image { _ = ScreenOCR.recognize(image) }
            }
        case "preflight":
            print("GPU-LEAK screen capture preflight: \(CGPreflightScreenCaptureAccess())")
        case "kokoro":
            let kokoro = MacKokoroVoice()
            _ = try await measure(action) { _ in _ = try await kokoro.synthesize("This is a short test sentence.") }
        case "kokoro-reload":
            let kokoro = MacKokoroVoice()
            _ = try await measure(action) { _ in
                _ = try await kokoro.synthesize("This is a short test sentence.")
                await kokoro.unload()
            }
        case "whisper", "whisper-reload", "switch", "whisper-large":
            #if canImport(WhisperKit)
            let store = action == "whisper-large" ? WhisperModelStore.largeV3 : WhisperModelStore.turbo
            if !store.isDownloaded() { try await store.download { _ in } }
            let whisper = WhisperTranscriber(store: store)
            if action == "whisper" || action == "whisper-large" {
                _ = try await measure(action) { _ in _ = try await whisper.transcribe(samples: clip(seconds: 5)) }
            } else if action == "whisper-reload" {
                _ = try await measure(action) { _ in
                    _ = try await whisper.transcribe(samples: clip(seconds: 5))
                    await whisper.unload()
                }
            } else {
                let switcher = SwitchingTranscriber(engines: [.parakeetUltra: parakeet, .whisperTurbo: whisper], model: { .parakeetUltra })
                _ = try await measure(action) { _ in
                    _ = try await switcher.transcribe(samples: clip(seconds: 5), using: .whisperTurbo)
                    _ = try await switcher.transcribe(samples: clip(seconds: 5), using: .parakeetUltra)
                }
            }
            #else
            throw XCTSkip("WhisperKit is not linked")
            #endif
        default:
            XCTFail("Unknown action \(action)")
        }
    }
}
