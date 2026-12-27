import XCTest
@testable import IronPetKit

@MainActor
final class LoadedSnapshotTests: XCTestCase {
    private func until(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 2_000_000) }
    }

    func testNotLoadedUntilTheFirstReloadFinishes() async {
        let snapshot = LoadedSnapshot(initial: 0)
        XCTAssertFalse(snapshot.isLoaded)
        snapshot.reload { try await Task.sleep(nanoseconds: 50_000_000); return 5 }
        XCTAssertFalse(snapshot.isLoaded)
        await until { snapshot.isLoaded }
        XCTAssertEqual(snapshot.value, 5)
    }

    func testReloadsAppliedCountsOnlyAppliedLoads() async {
        let snapshot = LoadedSnapshot(initial: 0)
        XCTAssertEqual(snapshot.reloadsApplied, 0)
        snapshot.reload { try await Task.sleep(nanoseconds: 100_000_000); return 1 }
        snapshot.reload { 2 }
        await until { snapshot.reloadsApplied > 0 }
        try? await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(snapshot.reloadsApplied, 1, "the superseded load never applies")
        snapshot.change { $0 += 1 }
        XCTAssertEqual(snapshot.reloadsApplied, 1, "a change is not a load")
        snapshot.applyLoaded(9)
        XCTAssertEqual(snapshot.reloadsApplied, 2)
        XCTAssertEqual(snapshot.value, 9)
        XCTAssertTrue(snapshot.isLoaded)
    }

    func testAChangeDuringAReloadIsNotOverwritten() async {
        let snapshot = LoadedSnapshot(initial: 0)
        let calls = Counter()
        // The first load returns stale data slowly; the second sees the change.
        snapshot.reload {
            let n = calls.next()
            if n == 1 { try await Task.sleep(nanoseconds: 100_000_000); return 1 }
            return 2
        }
        snapshot.change { $0 += 10 }
        await until { snapshot.isLoaded }
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(snapshot.value, 2)
        XCTAssertTrue(snapshot.isLoaded)
    }

    func testOnlyTheNewerReloadApplies() async {
        let snapshot = LoadedSnapshot(initial: 0)
        snapshot.reload { try await Task.sleep(nanoseconds: 150_000_000); return 1 }
        snapshot.reload { 2 }
        await until { snapshot.isLoaded }
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(snapshot.value, 2)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock(); private(set) var count = 0
        func next() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; return count }
    }
}
