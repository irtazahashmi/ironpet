import NIOCore
import NIOPosix
import XCTest

/// The test clients fail within a deadline, naming the path and the step, when a server accepts a connection and never answers. Before
/// the deadlines such a test hung until the runner's own limit, and on Windows nothing in the log said what it waited for.
final class ClientDeadlineTests: XCTestCase {
    private var listener: Channel?

    /// A listener that accepts connections and reads and writes nothing.
    private func startSilentServer() async throws -> Int {
        let channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.autoRead, value: false)
            .bind(host: "127.0.0.1", port: 0).get()
        listener = channel
        return try XCTUnwrap(channel.localAddress?.port)
    }

    override func tearDown() async throws {
        try await listener?.close()
        listener = nil
    }

    func testASocketConnectToAServerThatNeverAnswersFailsNamingThePathAndTheStep() async throws {
        let port = try await startSilentServer()
        let started = ContinuousClock.now
        do {
            let socket = try await TestSocket.connect(port: port, path: "/v1/events", token: nil, upgradeTimeout: .milliseconds(500))
            socket.drop()
            XCTFail("a server that never answered upgraded the socket")
        } catch let timedOut as TestSocket.TimedOut {
            XCTAssertEqual(timedOut.path, "/v1/events")
            XCTAssertEqual(timedOut.step, "the answer to the upgrade request")
            XCTAssertTrue("\(timedOut)".contains("/v1/events"), "\(timedOut)")
        }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5), "the deadline did not end the connect")
    }

    func testTheDefaultDeadlinesAreTenSeconds() {
        XCTAssertEqual(TestSocket.connectTimeout, .seconds(10))
        XCTAssertEqual(TestSocket.upgradeTimeout, .seconds(10))
        XCTAssertEqual(RawClient.connectTimeout, .seconds(10))
    }
}
