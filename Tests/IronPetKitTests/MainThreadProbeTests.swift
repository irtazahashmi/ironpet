import XCTest
@testable import IronPetKit

final class MainThreadProbeTests: XCTestCase {
    private func database() throws -> Database {
        try Database(path: nil, migrations: [Database.Migration(1, "t", sql: "CREATE TABLE t (id INTEGER);")])
    }

    func testTheProbeIsOffByDefault() {
        XCTAssertFalse(MainThreadIOProbe.isActive)
        XCTAssertNil(MainThreadIOProbe.hook)
        XCTAssertFalse(MainThreadProbe.startIfRequested(environment: [:]))
        XCTAssertFalse(MainThreadProbe.startIfRequested(environment: [MainThreadProbe.environmentKey: ""]))
        XCTAssertFalse(MainThreadProbe.isRunning)
        XCTAssertFalse(MainThreadIOProbe.isActive, "an off probe installs no observer")
    }

    func testRecordReturnsAMainThreadReadAndNothingFromABackgroundQueue() throws {
        let db = try database()
        let onMain = MainThreadIOProbe.record { _ = try? db.read { try $0.rows("SELECT 1") } }
        XCTAssertEqual(onMain.count, 1)
        XCTAssertEqual(onMain.first?.kind, .read)
        XCTAssertFalse(MainThreadIOProbe.isActive, "record removes its observer")

        let onBackground = MainThreadIOProbe.record {
            // `sync` from the main thread can run the closure on the main thread, so `async` and wait.
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async { _ = try? db.read { try $0.rows("SELECT 1") }; done.signal() }
            done.wait()
        }
        XCTAssertEqual(onBackground, [])
    }

    func testRecordNamesAWriteAndTheCallingFunction() throws {
        let db = try database()
        let calls = MainThreadIOProbe.record { self.insertRow(db) }
        XCTAssertEqual(calls.map(\.kind), [.write])
        #if canImport(Darwin)
        XCTAssertTrue(calls.first?.function?.contains("insertRow") == true, "got \(String(describing: calls.first?.function))")
        #endif
    }

    @MainActor
    func testRecordCollectsCallsOfABodyThatAwaits() async throws {
        let db = try database()
        let calls = await MainThreadIOProbe.record {
            await Task.yield()
            _ = try? db.read { try $0.rows("SELECT 1") }
        }
        XCTAssertEqual(calls.count, 1)
    }

    #if canImport(Darwin)
    @MainActor
    func testAPassOf20MillisecondsIsOneJSONLineWithItsDatabaseCall() throws {
        let db = try database()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("probe-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertTrue(MainThreadProbe.start(file: file))
        defer { MainThreadProbe.stop() }
        XCTAssertTrue(MainThreadProbe.isRunning)
        XCTAssertFalse(MainThreadProbe.start(file: file), "a second start does nothing")

        DispatchQueue.main.async {
            _ = try? db.read { _ in usleep(20_000) }
        }
        let done = expectation(description: "the pass ended")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { done.fulfill() }
        wait(for: [done], timeout: 5)
        MainThreadProbe.flush()

        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        let passes = try lines.map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] ?? [:] }
        let slow = passes.filter { ($0["milliseconds"] as? Double ?? 0) >= 20 }
        XCTAssertEqual(slow.count, 1, "lines: \(lines)")
        let pass = try XCTUnwrap(slow.first)
        XCTAssertNotNil(pass["start"] as? Double)
        let calls = try XCTUnwrap(pass["database"] as? [[String: Any]])
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?["kind"] as? String, "read")
        XCTAssertGreaterThanOrEqual(calls.first?["milliseconds"] as? Double ?? 0, 19)
        XCTAssertNotNil(calls.first?["function"] as? String)
    }
    #endif

    private func insertRow(_ db: Database) {
        _ = try? db.write { try $0.script("INSERT INTO t VALUES (1);") }
    }

    func testAPassBelowTheThresholdWritesNothing() throws {
        #if canImport(Darwin)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("probe-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertTrue(MainThreadProbe.start(file: file, thresholdMilliseconds: 5_000))
        defer { MainThreadProbe.stop() }
        let done = expectation(description: "idle")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { done.fulfill() }
        wait(for: [done], timeout: 5)
        MainThreadProbe.flush()
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "")
        #endif
    }
}
