import XCTest
@testable import IronPet
@testable import IronPetCore
import IronPetKit

@MainActor
final class StreamedClipTests: XCTestCase {
    private func tone(_ seconds: Double, amplitude: Int16 = 8_000) -> [Int16] {
        (0..<Int(seconds * Double(WAV.sampleRate))).map { Int16(Double(amplitude) * sin(Double($0) * 0.3)) }
    }

    private func quiet(_ seconds: Double) -> [Int16] {
        [Int16](repeating: 5, count: Int(seconds * Double(WAV.sampleRate)))
    }

    func testPiecesAreJoinedInOrderWithoutDoubling() async throws {
        let clip = StreamedClip { String(decoding: $0, as: UTF8.self) }
        clip.add(Data("hello there".utf8))
        clip.add(Data(" how are you ".utf8))
        let text = try await clip.text()
        XCTAssertEqual(text, "hello there how are you")
    }

    func testEmptyPiecesAddNoExtraSpaces() {
        XCTAssertEqual(StreamedClip.join(["one", " ", "two"]), "one two")
    }

    func testAFailedPieceFallsBackToTheWholeClip() async throws {
        struct Rejected: Error {}
        var requests: [Int] = []
        let first = WAV.encode(tone(1)), second = WAV.encode(tone(2))
        let clip = StreamedClip { wav in
            let count = WAV.samples(of: wav).count
            requests.append(count)
            if count < 3 * WAV.sampleRate { throw Rejected() }
            return "whole clip"
        }
        clip.add(first)
        clip.add(second)
        let text = try await clip.text()
        XCTAssertEqual(text, "whole clip")
        XCTAssertEqual(requests.last, 3 * WAV.sampleRate, "the fallback sends every piece as one clip")
    }

    func testASinglePieceThatFailsThrows() async {
        struct Down: Error {}
        let clip = StreamedClip { _ in throw Down() }
        clip.add(WAV.encode(tone(1)))
        do { _ = try await clip.text(); XCTFail("expected a throw") } catch { XCTAssertTrue(error is Down) }
    }

    func testCutterCutsInTheGapAndLosesNoSamples() throws {
        var cutter = PieceCutter()
        let audio = tone(3) + quiet(0.5) + tone(3)
        var pieces: [Data] = []
        for start in stride(from: 0, to: audio.count, by: 1024) {
            if let piece = cutter.feed(Array(audio[start..<min(start + 1024, audio.count)])) { pieces.append(piece) }
        }
        let tail = try XCTUnwrap(cutter.flush())
        XCTAssertEqual(pieces.count, 1)
        let all = (pieces + [tail]).flatMap { WAV.samples(of: $0) }
        XCTAssertEqual(all, audio, "pieces do not overlap and leave no gap")
        let cut = WAV.samples(of: pieces[0]).count
        XCTAssertEqual(Double(cut) / Double(WAV.sampleRate), 3.25, accuracy: 0.3, "the cut is in the middle of the gap")
    }

    func testShortAudioIsNotCut() {
        var cutter = PieceCutter()
        XCTAssertNil(cutter.feed(tone(2) + quiet(0.5)))
    }

    func testUtteranceCutterEmitsPiecesThenTheRest() {
        var cutter = UtteranceCutter()
        let frame = 1024
        var cuts: [UtteranceCutter.Cut] = []
        func run(_ samples: [Int16], level: Float) {
            for start in stride(from: 0, to: samples.count, by: frame) {
                if let cut = cutter.feed(Array(samples[start..<min(start + frame, samples.count)]), level: level) { cuts.append(cut) }
            }
        }
        run(quiet(1), level: 0.05)
        run(tone(3), level: 0.6)
        run(quiet(0.3), level: 0.6)   // a dip the detector still counts as speech
        run(tone(3), level: 0.6)
        run(quiet(1), level: 0.05)
        let pieces = cuts.filter { if case .piece = $0 { true } else { false } }
        XCTAssertEqual(pieces.count, 1)
        XCTAssertTrue(cuts.contains { if case .finished = $0 { true } else { false } })
    }
}
