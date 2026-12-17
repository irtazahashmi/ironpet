import AVFoundation
import IronPetCore
import IronPetKit
import SoundAnalysis
import XCTest
@testable import IronPet

/// The real SoundAnalysis adapter on audio made in the test, and the bench that picks the confidence threshold.
///
/// `IRONPET_SOUND_BENCH=/path/to/folder` adds every WAV, CAF and M4A in the folder to the table. A file name starting with `snap-`,
/// `double-` or `clap-` is a sound that should fire. Anything else is noise that should not.
@MainActor
final class LiveSoundClassifierTests: XCTestCase {
    static let rate = 16_000
    static let thresholds = [0.5, 0.6, 0.7, 0.8, 0.9, 0.95]

    // MARK: Audio made at run time

    private struct Noise {
        var state: UInt32
        mutating func next() -> Float {
            state = state &* 1_664_525 &+ 1_013_904_223
            return (Float(state >> 8) / Float(1 << 24) - 0.5) * 2
        }
    }

    private static func quiet(_ seconds: Double) -> [Float] {
        var noise = Noise(state: 99)
        return (0..<Int(seconds * Double(rate))).map { _ in noise.next() * 0.002 }
    }

    /// Noise through a one-pole filter, with an exponential decay. `smooth` near 1 is dull, near 0 is sharp.
    private static func add(_ samples: inout [Float], at seconds: Double, length: Double, decay: Double, peak: Float, smooth: Float, seed: UInt32) {
        var noise = Noise(state: seed)
        var last: Float = 0
        let start = Int(seconds * Double(rate))
        for index in 0..<Int(length * Double(rate)) where start + index < samples.count {
            last = smooth * last + (1 - smooth) * noise.next()
            samples[start + index] += last * peak * Float(exp(-Double(index) / (decay * Double(rate))))
        }
    }

    private static func tone(_ samples: inout [Float], at seconds: Double, length: Double, hertz: Double, decay: Double, peak: Float) {
        let start = Int(seconds * Double(rate))
        for index in 0..<Int(length * Double(rate)) where start + index < samples.count {
            let t = Double(index) / Double(rate)
            samples[start + index] += peak * Float(sin(2 * .pi * hertz * t) * exp(-t / decay))
        }
    }

    static func typing() -> [Float] {
        var samples = quiet(6)
        var jitter = Noise(state: 5)
        var time = 0.5
        var seed: UInt32 = 1
        while time < 5.5 {
            seed += 1
            add(&samples, at: time, length: 0.03, decay: 0.006, peak: 0.12 + 0.1 * abs(jitter.next()), smooth: 0.5, seed: seed)
            tone(&samples, at: time, length: 0.04, hertz: 1_800, decay: 0.01, peak: 0.05)
            time += 0.12 + 0.1 * Double(abs(jitter.next()))
        }
        return samples
    }

    static func mouseClicks() -> [Float] {
        var samples = quiet(6)
        for (index, time) in [0.8, 2.2, 3.6, 5.0].enumerated() {
            add(&samples, at: time, length: 0.01, decay: 0.002, peak: 0.35, smooth: 0.1, seed: UInt32(30 + index))
            add(&samples, at: time + 0.09, length: 0.01, decay: 0.002, peak: 0.25, smooth: 0.2, seed: UInt32(60 + index))
        }
        return samples
    }

    static func cup() -> [Float] {
        var samples = quiet(6)
        for (index, time) in [1.0, 3.5].enumerated() {
            tone(&samples, at: time, length: 0.4, hertz: 140, decay: 0.08, peak: 0.5)
            tone(&samples, at: time, length: 0.3, hertz: 310, decay: 0.05, peak: 0.25)
            add(&samples, at: time, length: 0.02, decay: 0.004, peak: 0.3, smooth: 0.85, seed: UInt32(90 + index))
        }
        return samples
    }

    static func music() -> [Float] {
        var samples = quiet(6)
        let chords: [[Double]] = [[220, 261.6, 329.6], [196, 246.9, 293.7], [174.6, 220, 261.6], [196, 246.9, 293.7]]
        for (index, chord) in chords.enumerated() {
            for hertz in chord {
                for harmonic in 1...3 { tone(&samples, at: Double(index) * 1.5, length: 1.5, hertz: hertz * Double(harmonic), decay: 0.9, peak: 0.08 / Float(harmonic)) }
            }
        }
        for beat in 0..<12 {
            let time = Double(beat) * 0.5
            tone(&samples, at: time, length: 0.2, hertz: 55, decay: 0.07, peak: 0.5)
            if beat % 2 == 1 { add(&samples, at: time, length: 0.12, decay: 0.03, peak: 0.25, smooth: 0.3, seed: UInt32(120 + beat)) }
        }
        return samples
    }

    /// The system voice, or nil when it cannot run here.
    static func talking(into folder: URL) -> [Float]? {
        let file = folder.appendingPathComponent("talk.aiff")
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", file.path, "Please send the report to the team before lunch, and then we can talk about the plan for next week."]
        say.standardError = FileHandle.nullDevice
        guard (try? say.run()) != nil else { return nil }
        say.waitUntilExit()
        guard say.terminationStatus == 0 else { return nil }
        return samples(of: file)
    }

    /// What a snap may sound like: a 3 ms broadband burst with a fast decay. The classifier may not call it one.
    static func syntheticSnaps() -> [Float] {
        var samples = quiet(4)
        add(&samples, at: 1.0, length: 0.02, decay: 0.003, peak: 0.6, smooth: 0.15, seed: 7)
        add(&samples, at: 2.5, length: 0.02, decay: 0.003, peak: 0.6, smooth: 0.15, seed: 8)
        return samples
    }

    static func syntheticClaps() -> [Float] {
        var samples = quiet(4)
        for (index, time) in [1.0, 2.5].enumerated() {
            add(&samples, at: time, length: 0.06, decay: 0.012, peak: 0.6, smooth: 0.3, seed: UInt32(11 + index))
            add(&samples, at: time + 0.01, length: 0.15, decay: 0.05, peak: 0.1, smooth: 0.6, seed: UInt32(21 + index))
        }
        return samples
    }

    /// 16 kHz mono floats of an audio file, converted when it is another rate or has more channels.
    static func samples(of url: URL) -> [Float]? {
        guard let file = try? AVAudioFile(forReading: url),
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(rate), channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: file.processingFormat, to: target),
              let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else { return nil }
        do { try file.read(into: input) } catch { return nil }
        let capacity = AVAudioFrameCount(Double(file.length) * Double(rate) / file.processingFormat.sampleRate) + 1_024
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
        var fed = false
        var failure: NSError?
        converter.convert(to: output, error: &failure) { _, status in
            if fed { status.pointee = .endOfStream; return nil }
            fed = true
            status.pointee = .haveData
            return input
        }
        guard failure == nil, let channel = output.floatChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }

    // MARK: The bench

    struct Row {
        var name: String
        var kind: String
        /// Gate hits, and for each threshold the windows (0.5 s, every 0.25 s) whose best score reaches it.
        var hits: Int
        var windows: [Int]
        var hitsAbove: [Int]
        var best: Double
    }

    private func row(_ name: String, kind: String, samples: [Float], classifier: LiveSoundClassifier) async -> Row {
        var scores: [Double] = []
        let size = 8_000
        for start in stride(from: 0, to: max(samples.count - size, 1), by: 4_000) {
            let result = await classifier.classify(Array(samples[start..<min(start + size, samples.count)]), sampleRate: Double(Self.rate))
            scores.append(max(result[DesktopSoundTriggers.snapClass] ?? 0, result[DesktopSoundTriggers.clapClass] ?? 0))
        }
        var gate = DesktopSoundGate()
        var hitScores: [Double] = []
        for offset in stride(from: 0, to: samples.count, by: 1_600) {
            for hit in gate.feed(Array(samples[offset..<min(offset + 1_600, samples.count)]), now: Date()) {
                let result = await classifier.classify(hit.window, sampleRate: Double(Self.rate))
                hitScores.append(max(result[DesktopSoundTriggers.snapClass] ?? 0, result[DesktopSoundTriggers.clapClass] ?? 0))
            }
        }
        return Row(name: name, kind: kind, hits: hitScores.count,
                   windows: Self.thresholds.map { limit in scores.filter { $0 >= limit }.count },
                   hitsAbove: Self.thresholds.map { limit in hitScores.filter { $0 >= limit }.count },
                   best: scores.max() ?? 0)
    }

    private func table(_ rows: [Row]) -> String {
        func pad(_ text: String, _ width: Int) -> String { text.count >= width ? text : text + String(repeating: " ", count: width - text.count) }
        var lines = [pad("file", 26) + pad("kind", 8) + pad("gate hits", 10) + "windows >= threshold (" + Self.thresholds.map { String($0) }.joined(separator: ", ")
                     + ")   gate hits >= threshold   best"]
        for row in rows {
            lines.append(pad(row.name, 26) + pad(row.kind, 8) + pad(String(row.hits), 10) + pad(row.windows.map(String.init).joined(separator: ", "), 24)
                         + pad(row.hitsAbove.map(String.init).joined(separator: ", "), 26) + String(format: "%.2f", row.best))
        }
        return lines.joined(separator: "\n")
    }

    /// The lowest threshold with no false trigger on the noise rows, and never below 0.8.
    static func chosen(from rows: [Row]) -> Double {
        let noise = rows.filter { $0.kind == "noise" }
        for (index, limit) in thresholds.enumerated() where limit >= 0.8 {
            if noise.allSatisfy({ $0.windows[index] == 0 }) { return limit }
        }
        return thresholds.last ?? 0.95
    }

    private func classifier() throws -> LiveSoundClassifier {
        guard let classifier = LiveSoundClassifier() else {
            throw XCTSkip("SNClassifySoundRequest(classifierIdentifier: .version1) cannot be built on this machine.")
        }
        return classifier
    }

    // MARK: Tests

    func testTheAdapterClassifiesAnAudioFileInMemoryAndReportsBothClasses() async throws {
        let classifier = try classifier()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-sound-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("snaps.wav")
        let pcm = Self.syntheticSnaps().map { Int16(max(-1, min(1, $0)) * 32_767) }
        try WAV.encode(pcm).write(to: url)
        let samples = try XCTUnwrap(Self.samples(of: url))
        XCTAssertEqual(samples.count, Self.rate * 4, accuracy: 2)
        let around = Array(samples[Int(0.9 * 16_000)..<Int(1.4 * 16_000)])
        let scores = await classifier.classify(around, sampleRate: Double(Self.rate))
        print("SOUND window of the classifier: \(classifier.window) s. A synthetic snap scored \(scores)")
        for name in DesktopSoundTriggers.classes {
            let value = try XCTUnwrap(scores[name], "the classifier gave no score for \(name)")
            XCTAssertTrue((0...1).contains(value))
        }
        // The same file through the detector with the real classifier. Whether the model calls the burst a snap is reported, not asserted.
        let sounds = DesktopSoundTriggers(classifier: classifier)
        var events: [DesktopTriggerEvent] = []
        sounds.isActive = { true }
        sounds.hasRule = { $0 == .snap }
        sounds.emit = { events.append($0) }
        for offset in stride(from: 0, to: samples.count, by: 1_600) {
            sounds.feed(Array(samples[offset..<min(offset + 1_600, samples.count)]))
            await sounds.settle()
        }
        print("SOUND the synthetic snaps fired \(events.count) snap event(s) through the whole pipeline")
        XCTAssertLessThanOrEqual(sounds.bufferedCount, DesktopSoundGate.capacity)
    }

    func testBenchPrintsFalseTriggersPerFileAndThresholdAndTheConstantFollowsFromIt() async throws {
        let classifier = try classifier()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-sound-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var built: [(String, [Float])] = [("typing", Self.typing()), ("mouse-clicks", Self.mouseClicks()), ("cup", Self.cup()), ("music", Self.music())]
        if let talk = Self.talking(into: folder) { built.append(("talking", talk)) } else { print("SOUND talking skipped: /usr/bin/say did not run") }
        var rows: [Row] = []
        for (name, samples) in built { rows.append(await row(name, kind: "noise", samples: samples, classifier: classifier)) }
        let synthetic = rows
        // Synthetic sounds that should fire. What the model says is reported and never tuned for.
        rows.append(await row("synthetic-snaps", kind: "snap", samples: Self.syntheticSnaps(), classifier: classifier))
        rows.append(await row("synthetic-claps", kind: "clap", samples: Self.syntheticClaps(), classifier: classifier))
        if let path = ProcessInfo.processInfo.environment["IRONPET_SOUND_BENCH"], !path.isEmpty {
            let urls = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: path), includingPropertiesForKeys: nil)) ?? []
            for url in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where ["wav", "caf", "m4a"].contains(url.pathExtension.lowercased()) {
                guard let samples = Self.samples(of: url) else { print("SOUND could not read \(url.lastPathComponent)"); continue }
                let name = url.lastPathComponent
                let kind = ["snap-": "snap", "double-": "double", "clap-": "clap"].first { name.hasPrefix($0.key) }?.value ?? "noise"
                rows.append(await row(name, kind: kind, samples: samples, classifier: classifier))
            }
        }
        let chosen = Self.chosen(from: synthetic)
        print("SOUND bench table (a false trigger is a noise window or gate hit at or above the threshold)\n" + table(rows))
        print("SOUND chosen threshold from the synthetic noise files: \(chosen)")
        XCTAssertFalse(synthetic.isEmpty)
        XCTAssertGreaterThanOrEqual(DesktopSoundTriggers.confidence, 0.8)
        XCTAssertEqual(DesktopSoundTriggers.confidence, chosen, "the constant is the lowest threshold from 0.8 up with no false trigger on the noise files")
    }
}
