import Foundation
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit

#if !os(Windows)
/// The start path of the built host: the lock on the data folder, the port and the name (S2, S3, S4).
final class HostStartTests: XCTestCase {
    private var folders: [URL] = []
    private var hosts: [HostProcess] = []

    private func newRoot() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-host-start-\(UUID().uuidString)")
        folders.append(url)
        return url
    }

    override func tearDown() async throws {
        hosts.forEach { $0.stop() }
        hosts = []
        folders.forEach { try? FileManager.default.removeItem(at: $0) }
    }

    private func freePort() throws -> Int {
        let holder = try PortHolder()
        defer { holder.close() }
        return holder.port
    }

    private func start(_ root: URL, _ arguments: [String], environment: [String: String] = [:]) throws -> HostProcess {
        let host = try HostProcess(root: root, arguments: arguments, environment: environment)
        hosts.append(host)
        return host
    }

    func testAnotherIronpetHoldingTheLockStopsTheHostBeforeItOpensAnything() async throws {
        let root = newRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard case .acquired(let lock) = SingleInstance.acquire(at: root.appendingPathComponent("instance.lock")) else { return XCTFail("no lock") }
        defer { withExtendedLifetime(lock) {} }
        let host = try start(root, ["--port", String(try freePort())])
        let status = await host.exitStatus(within: 10)
        XCTAssertEqual(status, 3)
        XCTAssertTrue(host.text.contains("ironpet host: another ironpet holds \(root.path) (pid \(getpid()))"), host.text)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("ironpet.db").path))
        XCTAssertFalse(host.text.contains("listening"))
        // The backup comes after the lock, so a host that did not get the lock made none and wrote no marker.
        XCTAssertFalse(host.text.contains("backup"), host.text)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(HostTakeover.markerName).path))
        let siblings = (try? FileManager.default.contentsOfDirectory(atPath: root.deletingLastPathComponent().path)) ?? []
        XCTAssertFalse(siblings.contains { $0.hasPrefix(root.lastPathComponent) && $0 != root.lastPathComponent }, "\(siblings)")
    }

    func testTheRunningHostHoldsTheLockWithItsPid() async throws {
        let root = newRoot()
        let host = try start(root, ["--port", String(try freePort())])
        let listening = await host.wait(for: "listening port=", seconds: 20)
        XCTAssertTrue(listening, host.text)
        guard case .running(let pid) = SingleInstance.acquire(at: root.appendingPathComponent("instance.lock")) else { return XCTFail("the lock was free") }
        XCTAssertEqual(pid, host.process.processIdentifier)
    }

    func testABusyPortIsRetriedUntilItIsFree() async throws {
        let holder = try PortHolder()
        let port = holder.port
        let host = try start(newRoot(), ["--port", String(port)])
        try await Task.sleep(nanoseconds: 2_000_000_000)
        holder.close()
        let listening = await host.wait(for: "listening port=\(port)", seconds: 10)
        XCTAssertTrue(listening, host.text)
    }

    func testABusyPortEndsWithAMessageAfterTheTimeout() async throws {
        let holder = try PortHolder()
        let host = try start(newRoot(), ["--port", String(holder.port)], environment: ["IRONPET_BIND_TIMEOUT": "2"])
        let status = await host.exitStatus(within: 15)
        XCTAssertEqual(status, 1)
        XCTAssertTrue(host.text.contains("could not listen on port \(holder.port)"), host.text)
        holder.close()
    }

    func testTheHostListensWithinTwoSecondsWithoutAName() async throws {
        let begin = Date()
        let host = try start(newRoot(), ["--port", String(try freePort())])
        let listening = await host.wait(for: "listening port=", seconds: 20)
        XCTAssertTrue(listening, host.text)
        // The first start of a debug build also loads the database and the agents, so the bound is the brief's two seconds plus the
        // time the process needs to start. A hostName lookup alone can take longer than that.
        XCTAssertLessThan(Date().timeIntervalSince(begin), 2.5)
    }

    func testTheNameComesFromTheSavedNameThenTheComputerNameAndNeverFromProcessInfo() {
        XCTAssertEqual(HostName.resolve(saved: "  My Mac ", computerName: { XCTFail("not asked"); return nil }), "My Mac")
        XCTAssertEqual(HostName.resolve(saved: " ", computerName: { "Studio" }), "Studio")
        XCTAssertEqual(HostName.resolve(saved: "", computerName: { nil }), "This computer")
        XCTAssertEqual(HostName.resolve(saved: "", computerName: { "  " }), "This computer")
        #if !os(Windows)
        XCTAssertFalse((HostName.systemName() ?? "").isEmpty)
        #endif
    }

    func testThePortComesFromTheArgumentThenTheEnvironment() {
        XCTAssertEqual(HostSettings(port: 5).port, 5)
        setenv("IRONPET_PORT", "47999", 1)
        defer { unsetenv("IRONPET_PORT") }
        XCTAssertEqual(HostSettings().port, 47999)
        XCTAssertEqual(HostSettings(port: 6).port, 6)
        setenv("IRONPET_PORT", "junk", 1)
        XCTAssertNil(HostSettings().port)
    }
}
#endif
