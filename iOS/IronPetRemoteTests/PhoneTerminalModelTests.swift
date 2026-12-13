import XCTest
import IronPetKit
@testable import IronPetRemote

/// The phone's side of the terminal socket, with a fake socket: what it asks the Mac for, what it sends back, and what the card says.
@MainActor
final class PhoneTerminalModelTests: XCTestCase {
    final class FakeChannel: TerminalChannel, @unchecked Sendable {
        private let lock = NSLock()
        private var texts: [String] = []
        private var frames: [Data] = []
        private(set) var closed = false
        private var continuation: AsyncThrowingStream<VoiceInbound, Error>.Continuation?
        private lazy var stream = AsyncThrowingStream<VoiceInbound, Error> { self.continuation = $0 }

        var sentTexts: [String] { lock.lock(); defer { lock.unlock() }; return texts }
        var sentFrames: [Data] { lock.lock(); defer { lock.unlock() }; return frames }

        func send(text: String) async throws { lock.lock(); texts.append(text); lock.unlock() }
        func send(binary: Data) async throws { lock.lock(); frames.append(binary); lock.unlock() }
        func incoming() -> AsyncThrowingStream<VoiceInbound, Error> { stream }
        func close() { lock.lock(); closed = true; lock.unlock(); continuation?.finish() }

        func deliver(_ message: TerminalServerMessage) { continuation?.yield(.text(message.json)) }
        func deliver(output: String) { continuation?.yield(.binary(Data(output.utf8))) }
        func drop() { continuation?.finish(throwing: URLError(.networkConnectionLost)) }
    }

    private var channels: [FakeChannel] = []

    private func model(command: [String] = ["hc", "attach", "t5"]) -> PhoneTerminalModel {
        PhoneTerminalModel(dashboard: "work", command: command, makeChannel: { [self] in
            let channel = FakeChannel()
            channels.append(channel)
            return channel
        })
    }

    private func settle() async { try? await Task.sleep(nanoseconds: 80_000_000) }

    func testTheFirstSizeOpensTheSocketAndAsksForTheCommandAtThatSize() async throws {
        let model = model()
        XCTAssertTrue(channels.isEmpty, "nothing opens before the view has a size")
        model.sizeChanged(cols: 64, rows: 20)
        await settle()
        let channel = try XCTUnwrap(channels.first)
        XCTAssertEqual(channel.sentTexts.compactMap(TerminalClientMessage.parse),
                       [.open(dashboard: "work", command: ["hc", "attach", "t5"], cols: 64, rows: 20)])
        XCTAssertEqual(model.state, .connecting)
        XCTAssertFalse(model.accepts)
    }

    // S2: a process that joined a terminal another client sized is told the phone's size, even when the open already carried it.
    func testThePhonesSizeIsSentOnceTheProcessRunsEvenWhenTheOpenCarriedIt() async throws {
        let model = model()
        model.sizeChanged(cols: 50, rows: 16)
        await settle()
        let channel = try XCTUnwrap(channels.first)
        channel.deliver(.opened)
        await settle()
        XCTAssertEqual(channel.sentTexts.compactMap(TerminalClientMessage.parse).last, .resize(cols: 50, rows: 16))
    }

    // S1, S2: the phone's grid is the size the pseudo-terminal ends up with, however often the view changed while the Mac started it.
    func testASizeThatChangedWhileTheMacStartedTheProcessIsSentOnceItRuns() async throws {
        let model = model()
        model.sizeChanged(cols: 40, rows: 20)
        await settle()
        model.sizeChanged(cols: 52, rows: 14)
        model.sizeChanged(cols: 53, rows: 14)
        await settle()
        let channel = try XCTUnwrap(channels.first)
        XCTAssertEqual(channel.sentTexts.compactMap(TerminalClientMessage.parse).count, 1, "nothing but the open goes out before the process runs")
        channel.deliver(.opened)
        await settle()
        XCTAssertEqual(channel.sentTexts.compactMap(TerminalClientMessage.parse).last, .resize(cols: 53, rows: 14))
        model.sizeChanged(cols: 53, rows: 14)
        model.sizeChanged(cols: 60, rows: 14)
        await settle()
        let sent = channel.sentTexts.compactMap(TerminalClientMessage.parse)
        XCTAssertEqual(sent.suffix(2), [.resize(cols: 53, rows: 14), .resize(cols: 60, rows: 14)], "an unchanged size is not sent again, a change is")
    }

    // S1
    func testOutputReachesTheViewAndKeystrokesReachTheMac() async throws {
        let model = model()
        var drawn = ""
        model.onOutput = { drawn += String(decoding: $0, as: UTF8.self) }
        model.sizeChanged(cols: 80, rows: 24)
        await settle()
        let channel = try XCTUnwrap(channels.first)
        channel.deliver(.opened)
        channel.deliver(output: "$ ")
        await settle()
        XCTAssertEqual(model.state, .running)
        XCTAssertEqual(drawn, "$ ")
        model.send(Data("ls\r".utf8))
        await settle()
        XCTAssertEqual(channel.sentFrames, [Data("ls\r".utf8)])
    }

    func testKeystrokesBeforeTheProcessRunsAreDropped() async throws {
        let model = model()
        model.sizeChanged(cols: 80, rows: 24)
        await settle()
        model.send(Data("x".utf8))
        await settle()
        XCTAssertTrue(try XCTUnwrap(channels.first).sentFrames.isEmpty)
    }

    // S5
    func testARotationSendsTheNewSizeOnceAndOnlyWhileRunning() async throws {
        let model = model()
        model.sizeChanged(cols: 40, rows: 30)
        await settle()
        let channel = try XCTUnwrap(channels.first)
        // A size that changes before the Mac answered is sent when it does.
        model.sizeChanged(cols: 90, rows: 12)
        channel.deliver(.opened)
        await settle()
        model.sizeChanged(cols: 90, rows: 12)
        await settle()
        model.sizeChanged(cols: 91, rows: 12)
        await settle()
        let messages = channel.sentTexts.compactMap(TerminalClientMessage.parse)
        XCTAssertEqual(messages, [.open(dashboard: "work", command: ["hc", "attach", "t5"], cols: 40, rows: 30),
                                  .resize(cols: 90, rows: 12), .resize(cols: 91, rows: 12)])
        XCTAssertEqual(channels.count, 1, "a resize never opens a second socket")
    }

    // S2
    func testARefusalForApprovalShowsTheNeedsApprovalCardAndDrawsNothing() async throws {
        let model = model(command: ["zsh"])
        var drawn = false
        model.onOutput = { _ in drawn = true }
        model.sizeChanged(cols: 80, rows: 24)
        await settle()
        let channel = try XCTUnwrap(channels.first)
        channel.deliver(.refused(reason: TerminalServerMessage.needsApproval))
        channel.deliver(output: "ignored")
        await settle()
        XCTAssertEqual(model.state, .needsApproval)
        XCTAssertEqual(model.notice, "This dashboard needs approval to open a terminal")
        XCTAssertFalse(drawn)
        XCTAssertTrue(channel.closed)
    }

    func testAnExitShowsTheStatusAndAConnectionThatDropsSaysSo() async throws {
        let ended = model()
        ended.sizeChanged(cols: 80, rows: 24)
        await settle()
        channels[0].deliver(.opened)
        channels[0].deliver(.exited(status: 2))
        await settle()
        XCTAssertEqual(ended.state, .exited(2))
        XCTAssertEqual(ended.notice, "The process ended with status 2")

        let dropped = model()
        dropped.sizeChanged(cols: 80, rows: 24)
        await settle()
        channels[1].deliver(.opened)
        channels[1].drop()
        await settle()
        XCTAssertEqual(dropped.state, .failed("The terminal lost its connection to the Mac"))
    }

    // S4
    func testClosingTheCardTellsTheMacAndClosesTheSocket() async throws {
        let model = model()
        model.sizeChanged(cols: 80, rows: 24)
        await settle()
        let channel = try XCTUnwrap(channels.first)
        channel.deliver(.opened)
        await settle()
        model.close()
        await settle()
        XCTAssertEqual(channel.sentTexts.compactMap(TerminalClientMessage.parse).last, .close)
        XCTAssertTrue(channel.closed)
        model.sizeChanged(cols: 100, rows: 30)
        await settle()
        XCTAssertEqual(channels.count, 1, "a closed card does not open again")
    }

    func testAClosedCardClosesTheSocketEvenBeforeTheMacAnswered() async throws {
        let model = model()
        model.sizeChanged(cols: 80, rows: 24)
        await settle()
        model.close()
        await settle()
        XCTAssertTrue(try XCTUnwrap(channels.first).closed)
    }

    func testALargeKeystrokeBurstIsSplitIntoFramesTheMacTakes() async throws {
        let model = model()
        model.sizeChanged(cols: 80, rows: 24)
        await settle()
        let channel = try XCTUnwrap(channels.first)
        channel.deliver(.opened)
        await settle()
        model.send(Data(repeating: 0x61, count: TerminalWire.maxFrame * 2 + 5))
        await settle()
        XCTAssertEqual(channel.sentFrames.map(\.count).sorted(), [5, TerminalWire.maxFrame, TerminalWire.maxFrame])
    }
}
