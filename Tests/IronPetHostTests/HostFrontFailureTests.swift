import Foundation
import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import IronPetCore
@testable import IronPetHostKit

/// The host's front listener sits on the port after `--port`. When something holds that port, the host says which port and why.
@MainActor
final class HostFrontFailureTests: XCTestCase {
    private var host: HostApp?
    private var held: [Int32] = []

    override func setUp() async throws {
        // `Paths.root` reads this once. The host must never open the real data folder.
        if ProcessInfo.processInfo.environment["IRONPET_ROOT"] == nil {
            setEnvironment("IRONPET_ROOT", FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-front-failure-\(UUID().uuidString)").path)
        }
    }

    override func tearDown() async throws {
        await host?.stop()
        host = nil
        AgentRegistry.live = nil
        #if !os(Windows)
        for fd in held { close(fd) }
        #endif
        held = []
    }

    private func hold(_ port: Int) -> (fd: Int32, port: Int)? {
        guard let result = holdLoopbackPort(port) else { return nil }
        held.append(result.fd)
        return result
    }

    func testAFrontPortThatIsTakenIsNamedWithTheSystemError() async throws {
        #if os(Windows)
        throw XCTSkip("the port is held with POSIX sockets")
        #else
        var pair: (first: Int, second: Int)?
        for _ in 0..<50 {
            guard let probe = hold(0) else { continue }
            let free = probe.port - 1
            // The first port of the pair must be free, so the host binds it and only the front fails.
            if free > 1024, let test = hold(free) {
                close(test.fd)
                held.removeAll { $0 == test.fd }
                pair = (free, probe.port)
                break
            }
            close(probe.fd)
            held.removeAll { $0 == probe.fd }
        }
        let chosen = try XCTUnwrap(pair, "no free port followed by a port the test could hold")
        let app = try HostApp(settings: HostSettings(port: chosen.first, bindAddress: "none", name: "Front failure host", autoAllowPairing: true))
        try await app.start()
        host = app
        XCTAssertNil(app.server.frontPort, "the front bound a port the test holds")
        let failure = try XCTUnwrap(app.server.frontFailure)
        XCTAssertTrue(failure.contains("port \(chosen.second)"), failure)
        XCTAssertFalse(failure.contains("error 1"), failure)
        #if canImport(Darwin) || os(Linux)
        XCTAssertTrue(failure.contains("Address already in use"), failure)
        #endif
        #endif
    }
}

#if canImport(Darwin)
private let systemBind = Darwin.bind
#elseif canImport(Glibc)
private let systemBind = Glibc.bind
#endif

/// Listens on 127.0.0.1 and returns the descriptor and the port, so the test keeps the port busy until `tearDown`.
private func holdLoopbackPort(_ port: Int) -> (fd: Int32, port: Int)? {
    #if os(Windows)
    return nil
    #else
    #if canImport(Darwin)
    let stream = SOCK_STREAM
    #else
    let stream = Int32(SOCK_STREAM.rawValue)
    #endif
    let fd = socket(AF_INET, stream, 0)
    guard fd >= 0 else { return nil }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = in_port_t(port).bigEndian
    address.sin_addr.s_addr = in_addr_t(0x7f00_0001).bigEndian
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { systemBind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard bound == 0, listen(fd, 1) == 0 else { close(fd); return nil }
    var actual = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &actual) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
    }
    return (fd, Int(UInt16(bigEndian: actual.sin_port)))
    #endif
}

