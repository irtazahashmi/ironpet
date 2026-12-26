import XCTest
@testable import IronPetCore

/// `RecordRefs.refs` reads first and opens a write only for keys that have no ref (#1220).
final class RecordRefsReadFirstTests: XCTestCase {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func bump() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    private func rig() throws -> (RecordRefs, Counter) {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        let counter = Counter()
        database.observeCommits { counter.bump() }
        return (RecordRefs(database: database), counter)
    }

    func testKeysThatHaveRefsOpenNoWrite() throws {
        let (refs, commits) = try rig()
        let first = refs.refs(.auto, ["a", "b", "c"])
        XCTAssertEqual(first.count, 3)
        let before = commits.count
        XCTAssertEqual(refs.refs(.auto, ["a", "b", "c"]), first)
        XCTAssertEqual(refs.ref(.auto, "a"), first["a"])
        XCTAssertEqual(commits.count, before)
    }

    func testAMixOpensOneWriteAndAssignsOnlyTheMissing() throws {
        let (refs, commits) = try rig()
        let known = refs.refs(.auto, ["a", "b"])
        let before = commits.count
        let mixed = refs.refs(.auto, ["a", "b", "c", "d"])
        XCTAssertEqual(commits.count, before + 1)
        XCTAssertEqual(mixed["a"], known["a"])
        XCTAssertEqual(mixed["b"], known["b"])
        XCTAssertEqual(Set(mixed.values).count, 4)
    }

    func testTwoCallersAskingForTheSameMissingKeyGetTheSameRef() throws {
        let (refs, _) = try rig()
        let results = NSMutableArray()
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            let ref = refs.ref(.auto, "shared") ?? "none"
            lock.withLock { results.add(ref) }
        }
        XCTAssertEqual(Set(results.compactMap { $0 as? String }).count, 1)
        XCTAssertNotEqual(results.firstObject as? String, "none")
    }

    func testACacheAnswersWithoutTheDatabase() throws {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        let cache = RecordRefs.Cache()
        let ref = RecordRefs(database: database, cache: cache).ref(.auto, "a")
        let commits = Counter()
        database.observeCommits { commits.bump() }
        XCTAssertEqual(RecordRefs(database: database, cache: cache).ref(.auto, "a"), ref)
        XCTAssertEqual(commits.count, 0)
    }
}
