import XCTest
@testable import IronPet
@testable import IronPetCore
@testable import IronPetKit

/// Answers each transcription request after `delay`, with "part1", "part2" and so on in the order the requests arrived, and
/// notes when each one arrived.
final class SlowTranscriptionStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var delay: TimeInterval = 0.3
    nonisolated(unsafe) static var failFirst = 0
    nonisolated(unsafe) private static var arrivals: [Date] = []
    nonisolated(unsafe) private static var sizes: [Int] = []
    private static let lock = NSLock()

    static func reset(delay: TimeInterval = 0.3, failFirst: Int = 0) {
        lock.withLock { arrivals = []; sizes = [] }
        self.delay = delay
        self.failFirst = failFirst
    }

    static var arrivalTimes: [Date] { lock.withLock { arrivals } }
    static var bodySizes: [Int] { lock.withLock { sizes } }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SlowTranscriptionStub.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var size = 0
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 8192)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                size += count
            }
            stream.close()
        } else {
            size = request.httpBody?.count ?? 0
        }
        let number = Self.lock.withLock { () -> Int in
            Self.arrivals.append(Date())
            Self.sizes.append(size)
            return Self.arrivals.count
        }
        let failing = number <= Self.failFirst
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.delay) { [self] in
            let status = failing ? 500 : 200
            let body = failing ? Data(#"{"error":"too short"}"#.utf8) : Data(#"{"text":"part\#(number)"}"#.utf8)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

/// A recording that is played in real time: 4.3 s of tone, a 0.4 s pause, 3.3 s of tone.
func writeStreamingTestClip() throws -> URL {
    func tone(_ seconds: Double) -> [Int16] { (0..<Int(seconds * 16_000)).map { Int16(6_000 * sin(Double($0) * 0.3)) } }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
    try WAV.encode(tone(4.3) + [Int16](repeating: 4, count: 6_400) + tone(3.3)).write(to: url)
    return url
}

/// Voice notes recorded in the chat, with a transcriber that takes 300 ms per request.
@MainActor
final class VoiceStreamingTests: XCTestCase {
    private var clip: URL!

    override func setUp() async throws {
        clip = try writeStreamingTestClip()
        SlowTranscriptionStub.reset()
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: clip) }

    private func controller() -> VoiceController {
        let voice = VoiceController()
        voice.isEnabled = { true }
        voice.correct = { $0 }
        voice.makeTranscriber = {
            Transcriber(baseURL: "http://stub.test/v1", model: "m", apiKey: nil, session: SlowTranscriptionStub.session())
        }
        return voice
    }

    /// Waits up to `seconds` of wall-clock time. The clip plays in real time, and a loop that counts 20 ms sleeps can take
    /// several times longer than `seconds` on a loaded CI runner, so the limit is a deadline.
    private func waitFor(_ condition: @escaping () -> Bool, seconds: Double = 40) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition())
    }

    // S7
    func testPiecesAreSentWhileRecordingAndTheTextIsReadyWithinASecondOfStopping() async throws {
        let voice = controller()
        var text: String?
        voice.onTranscript = { text = $0 }
        voice.start(.file(clip))
        try await waitFor { voice.phase == .recording }
        // The file plays in real time and a loaded machine plays it slowly, so wait for the first piece instead of a fixed time.
        try await waitFor({ SlowTranscriptionStub.arrivalTimes.count >= 1 }, seconds: 40)
        XCTAssertEqual(voice.phase, .recording, "the first piece was sent while the user was still talking")
        try await Task.sleep(for: .seconds(1.5))
        let stopped = Date()
        voice.stop()
        try await waitFor { text != nil }
        XCTAssertLessThan(Date().timeIntervalSince(stopped), 1, "stop to text")
        XCTAssertEqual(text, "part1 part2")
        XCTAssertEqual(SlowTranscriptionStub.arrivalTimes.count, 2)
    }

    // S5
    /// The first piece and the last stretch are refused; the third request is the whole recording. The rule lives in
    /// `StreamedClip`, so the test feeds it two pieces directly. Going through a clip that plays in real time made the
    /// number of pieces, and so of requests, depend on how fast the machine ran the playback.
    func testAServerThatRejectsPiecesGetsTheWholeRecording() async throws {
        struct Rejected: Error {}
        var sizes: [Int] = []
        let clip = StreamedClip { wav in
            sizes.append(wav.count)
            if sizes.count <= 2 { throw Rejected() }
            return "part\(sizes.count)"
        }
        let rate = WAV.sampleRate
        clip.add(WAV.encode([Int16](repeating: 3_000, count: 4 * rate)))
        clip.add(WAV.encode([Int16](repeating: 3_000, count: 3 * rate)))
        let text = try await clip.text()
        XCTAssertEqual(sizes.count, 3)
        XCTAssertGreaterThan(sizes.last ?? 0, sizes.dropLast().max() ?? 0, "the last request carried the whole recording")
        XCTAssertEqual(text, "part3")
    }

    func testAShortRecordingIsOneRequestLikeBefore() async throws {
        let voice = controller()
        var text: String?
        voice.onTranscript = { text = $0 }
        voice.start(.file(clip))
        try await waitFor { voice.phase == .recording }
        try await Task.sleep(for: .seconds(2))
        voice.stop()
        try await waitFor { text != nil }
        XCTAssertEqual(text, "part1")
        XCTAssertEqual(SlowTranscriptionStub.arrivalTimes.count, 1)
    }
}
