import SwiftUI
import XCTest
@testable import IronPet
@testable import IronPetCore

/// The entry cache hands the table only the rows that changed. Each test applies the result the way the table does (keep the first
/// `sharedPrefix` rows, take the tail) and compares it with the rows built from scratch.
final class TranscriptEntryCacheTests: XCTestCase {
    private let context = TranscriptEntryCache.Context(finds: [:], highlighted: nil, expanded: [], deviceOnline: false,
                                                       voiceRetry: nil, speaking: nil, canSpeak: false)

    private func build(_ group: TranscriptGroup) -> TranscriptEntry {
        TranscriptEntry(id: group.id, key: TranscriptRowKey(items: group.items, finds: group.items.map { _ in nil }), content: { AnyView(EmptyView()) })
    }

    private func scratch(_ items: [ChatSession.Item]) -> [TranscriptEntry] {
        TranscriptGroup.make(items[...]).map(build)
    }

    /// The table's copy of the rows, advanced one update at a time.
    private struct Table {
        var entries: [TranscriptEntry] = []
        var generation = -1
        var rebuilt = 0

        mutating func apply(_ result: TranscriptEntryCache.Result, full: [TranscriptEntry]) {
            if result.base == generation, result.sharedPrefix <= entries.count {
                entries.replaceSubrange(result.sharedPrefix..., with: result.tail)
            } else {
                entries = full
            }
            rebuilt = result.tail.count
            generation = result.generation
        }
    }

    private func check(_ cache: TranscriptEntryCache, _ table: inout Table, _ items: [ChatSession.Item], context: TranscriptEntryCache.Context? = nil,
                       file: StaticString = #filePath, line: UInt = #line) {
        let result = cache.update(items: items, context: context ?? self.context, build: build)
        table.apply(result, full: cache.all)
        let expected = scratch(items)
        XCTAssertEqual(table.entries.map(\.id), expected.map(\.id), "row ids", file: file, line: line)
        XCTAssertEqual(table.entries.map(\.key), expected.map(\.key), "row keys", file: file, line: line)
        XCTAssertEqual(cache.all.map(\.key), expected.map(\.key), "cache", file: file, line: line)
    }

    private func chat(_ count: Int) -> [ChatSession.Item] {
        (0..<count).map { $0 % 2 == 0 ? .init(kind: .user("q\($0)")) : .init(kind: .assistant("a\($0)")) }
    }

    /// The group before the changed item is rebuilt too, because a run of tool steps may take the changed item in. So two rows at most.
    func testAStreamedTokenRebuildsOnlyTheLastGroups() {
        var items = chat(200) + [.init(kind: .assistant("t"))]
        let cache = TranscriptEntryCache()
        var table = Table()
        check(cache, &table, items)
        for step in 0..<5 {
            items[items.count - 1].kind = .assistant("t\(step)")
            check(cache, &table, items)
            XCTAssertLessThanOrEqual(table.rebuilt, 2)
        }
        // Nothing changed: nothing is rebuilt and the generation stays.
        let generation = table.generation
        check(cache, &table, items)
        XCTAssertEqual(table.rebuilt, 0)
        XCTAssertEqual(table.generation, generation)
    }

    func testAToolStepAppendedToATrailingRunJoinsIt() {
        var items = chat(10) + [.init(kind: .tool("t1", ok: true))]
        let cache = TranscriptEntryCache()
        var table = Table()
        check(cache, &table, items)
        items.append(.init(kind: .tool("t2", ok: nil)))
        check(cache, &table, items)
        XCTAssertEqual(table.entries.count, 11, "the new step opened a second block instead of joining the run")
        items.append(.init(kind: .assistant("done")))
        check(cache, &table, items)
        items[items.count - 2].kind = .tool("t2", ok: true)
        check(cache, &table, items)
    }

    func testAChangeInTheMiddleOfARunOrAtItsEdges() {
        var items: [ChatSession.Item] = chat(4) + (0..<4).map { .init(kind: .tool("t\($0)", ok: true)) } + chat(4)
        let cache = TranscriptEntryCache()
        var table = Table()
        check(cache, &table, items)
        // A step in the run turns into a message: the run splits in two.
        items[6].kind = .assistant("now a message")
        check(cache, &table, items)
        // The first item after a run turns into a step: the run takes it in.
        items[8].kind = .tool("late", ok: true)
        check(cache, &table, items)
        // The message that split the run turns back into a step: the run is whole again.
        items[6].kind = .tool("t2", ok: true)
        check(cache, &table, items)
        // An item is removed from inside the run and one is inserted before it.
        items.remove(at: 5)
        check(cache, &table, items)
        items.insert(.init(kind: .tool("new", ok: true)), at: 3)
        check(cache, &table, items)
    }

    func testOlderItemsPrependedAndItemsRemoved() {
        let all = chat(60)
        let cache = TranscriptEntryCache()
        var table = Table()
        check(cache, &table, Array(all[30...]))
        check(cache, &table, all)
        check(cache, &table, Array(all[..<10]))
        check(cache, &table, [])
        check(cache, &table, all)
    }

    func testAChangeOfContextRebuildsEveryRow() {
        let items = chat(20)
        let cache = TranscriptEntryCache()
        var table = Table()
        check(cache, &table, items)
        var expanded = context
        expanded.expanded = [items[0].id]
        check(cache, &table, items, context: expanded)
        XCTAssertEqual(table.rebuilt, 20)
    }

    /// The table did not see an update (SwiftUI evaluated the body and dropped it): its base no longer matches, so it takes every row.
    func testATableThatMissedAGenerationTakesAllRows() {
        var items = chat(30)
        let cache = TranscriptEntryCache()
        var table = Table()
        check(cache, &table, items)
        items[29].kind = .assistant("missed")
        _ = cache.update(items: items, context: context, build: build) // never applied
        items[3].kind = .user("also changed, above the last row")
        let result = cache.update(items: items, context: context, build: build)
        XCTAssertNotEqual(result.base, table.generation)
        table.apply(result, full: cache.all)
        XCTAssertEqual(table.entries.map(\.key), scratch(items).map(\.key))
    }

    func testRandomEditsMatchABuildFromScratch() {
        var generator = SystemRandomNumberGenerator()
        var items = chat(40)
        let cache = TranscriptEntryCache()
        var table = Table()
        check(cache, &table, items)
        for _ in 0..<300 {
            switch Int.random(in: 0..<6, using: &generator) {
            case 0: items.append(.init(kind: .tool("s", ok: true)))
            case 1: items.append(.init(kind: .assistant("m")))
            case 2 where !items.isEmpty: items.remove(at: Int.random(in: 0..<items.count, using: &generator))
            case 3 where !items.isEmpty:
                items[Int.random(in: 0..<items.count, using: &generator)].kind = .tool("x\(Int.random(in: 0..<1000, using: &generator))", ok: nil)
            case 4 where !items.isEmpty:
                items[Int.random(in: 0..<items.count, using: &generator)].kind = .assistant("y\(Int.random(in: 0..<1000, using: &generator))")
            default: items.insert(.init(kind: .tool("i", ok: true)), at: Int.random(in: 0...items.count, using: &generator))
            }
            check(cache, &table, items)
        }
    }
}
