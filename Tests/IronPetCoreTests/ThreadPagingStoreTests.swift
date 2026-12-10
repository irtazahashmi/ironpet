import XCTest
@testable import IronPetCore

/// A thread is stored as a header file and chunk files of items, so a chat reads and writes its newest page and never the whole
/// transcript (#806).
final class ThreadPagingStoreTests: XCTestCase {
    private var directory: URL!
    private var threadsBefore: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-paging-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        threadsBefore = ThreadStore.directory
        ThreadStore.directory = directory.appendingPathComponent("threads")
    }

    override func tearDown() {
        ThreadStore.directory = threadsBefore
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func items(_ count: Int, prefix: String = "m") -> [ChatSession.Item] {
        (0..<count).map { ChatSession.Item(kind: $0 % 2 == 0 ? .user("\(prefix)\($0)") : .assistant("\(prefix)\($0)")) }
    }

    private func thread(_ id: String = "t1", items: [ChatSession.Item]) -> ChatThread {
        ChatThread(id: id, title: "First", workspace: directory.path, updatedAt: Date(timeIntervalSinceNow: -50), items: items, agent: "claude")
    }

    /// A file as the release before paging wrote it: every item inline, no count.
    private func writeOldFormat(_ thread: ChatThread) throws {
        try FileManager.default.createDirectory(at: ThreadStore.directory, withIntermediateDirectories: true)
        var old = thread
        old.storedCount = nil
        try ThreadStore.encoder.encode(old).write(to: ThreadStore.legacyFile(thread.id))
    }

    // MARK: S1

    func testReadingTheNewestPageOfALongThreadDecodesOnePage() throws {
        let all = items(2000)
        ThreadStore.save(thread(items: all))
        let before = ThreadStore.itemDecodeCount
        let tail = try XCTUnwrap(ThreadStore.tail("t1"))
        XCTAssertEqual(tail.items.map(\.id), all.suffix(ThreadStore.pageSize).map(\.id))
        XCTAssertEqual(tail.storedCount, 2000)
        XCTAssertEqual(tail.windowStart, 2000 - ThreadStore.pageSize)
        XCTAssertLessThanOrEqual(ThreadStore.itemDecodeCount - before, ThreadStore.chunkSize * 2)
    }

    func testPagingBackReachesEveryItemOnceInOrder() throws {
        let all = items(230)
        ThreadStore.save(thread(items: all))
        var collected: [ChatSession.Item] = []
        var before: UUID?
        var pages = 0
        while true {
            let page = try XCTUnwrap(ThreadStore.page("t1", before: before, limit: 50))
            collected = page.items + collected
            pages += 1
            guard page.hasMore, let first = page.items.first else { break }
            before = first.id
        }
        XCTAssertEqual(collected.map(\.id), all.map(\.id))
        XCTAssertEqual(pages, 5)
    }

    func testAPageBeforeAnUnknownItemIsNil() {
        ThreadStore.save(thread(items: items(10)))
        XCTAssertNil(ThreadStore.page("t1", before: UUID(), limit: 5))
    }

    func testAPageCountsOnlyTheItemsItsFilterAccepts() throws {
        let all = items(100)
        ThreadStore.save(thread(items: all))
        let users: (ChatSession.Item) -> Bool = { if case .user = $0.kind { true } else { false } }
        let page = try XCTUnwrap(ThreadStore.page("t1", before: nil, limit: 10, visible: users))
        XCTAssertEqual(page.items.count, 10)
        XCTAssertTrue(page.items.allSatisfy(users))
        XCTAssertTrue(page.hasMore)
        XCTAssertEqual(page.items.last?.id, all[98].id)
    }

    // MARK: S3

    func testAFileFromTheReleaseBeforePagingLoadsWithEveryItemInOrder() throws {
        let all = items(120)
        try writeOldFormat(thread(items: all))
        let tail = try XCTUnwrap(ThreadStore.tail("t1"))
        XCTAssertEqual(tail.items.map(\.id), all.suffix(50).map(\.id))
        XCTAssertEqual(try XCTUnwrap(ThreadStore.load("t1")).items.map(\.id), all.map(\.id))
        // The read split the file: the header has a count and no items, and the chunks hold them.
        let header = try XCTUnwrap(ThreadStore.decode(Data(contentsOf: ThreadStore.file("t1"))))
        XCTAssertEqual(header.storedCount, 120)
        XCTAssertTrue(header.items.isEmpty)
    }

    func testAnOldFileSavedFromAWindowKeepsTheItemsBeforeIt() throws {
        let all = items(120)
        try writeOldFormat(thread(items: all))
        var window = thread(items: Array(all.suffix(30)))
        window.windowStart = 90
        window.items.append(ChatSession.Item(kind: .user("new")))
        ThreadStore.save(window)
        let loaded = try XCTUnwrap(ThreadStore.load("t1"))
        XCTAssertEqual(loaded.items.count, 121)
        XCTAssertEqual(loaded.items.prefix(90).map(\.id), all.prefix(90).map(\.id))
        XCTAssertEqual(loaded.items.last?.kind, .user("new"))
    }

    func testAnEmptyOldThreadStillLoads() throws {
        try writeOldFormat(thread(items: []))
        XCTAssertEqual(ThreadStore.tail("t1")?.items.count, 0)
        XCTAssertEqual(ThreadStore.header("t1")?.storedCount, 0)
    }

    // MARK: S5

    func testAnEditToTheLastItemWritesOneChunkAndDecodesNothing() throws {
        let all = items(2000)
        ThreadStore.save(thread(items: all))
        var tail = try XCTUnwrap(ThreadStore.tail("t1", track: true))
        let decoded = ThreadStore.itemDecodeCount, written = ThreadStore.chunkWriteCount, headers = ThreadStore.decodeCount
        tail.items[tail.items.count - 1].kind = .assistant("edited")
        ThreadStore.save(tail)
        XCTAssertEqual(ThreadStore.chunkWriteCount - written, 1)
        XCTAssertEqual(ThreadStore.itemDecodeCount, decoded)
        XCTAssertEqual(ThreadStore.decodeCount, headers)
        let again = try XCTUnwrap(ThreadStore.tail("t1"))
        XCTAssertEqual(again.items.last?.kind, .assistant("edited"))
        XCTAssertEqual(again.storedCount, 2000)
    }

    func testASaveWithNothingChangedWritesNoChunk() throws {
        ThreadStore.save(thread(items: items(500)))
        let tail = try XCTUnwrap(ThreadStore.tail("t1", track: true))
        let written = ThreadStore.chunkWriteCount
        ThreadStore.save(tail)
        XCTAssertEqual(ThreadStore.chunkWriteCount, written)
    }

    func testAppendingPastAChunkBoundaryAddsAChunkAndKeepsTheOlderOnes() throws {
        let all = items(100)
        ThreadStore.save(thread(items: all))
        var tail = try XCTUnwrap(ThreadStore.tail("t1", track: true))
        let written = ThreadStore.chunkWriteCount
        tail.items.append(ChatSession.Item(kind: .user("one more")))
        ThreadStore.save(tail)
        XCTAssertEqual(ThreadStore.chunkWriteCount - written, 1)
        let loaded = try XCTUnwrap(ThreadStore.load("t1"))
        XCTAssertEqual(loaded.items.map(\.id), all.map(\.id) + [tail.items.last!.id])
    }

    func testRemovingAnItemFromTheWindowShiftsOnlyTheChunksAfterIt() throws {
        let all = items(200)
        ThreadStore.save(thread(items: all))
        var tail = try XCTUnwrap(ThreadStore.tail("t1", limit: 80, track: true))
        let written = ThreadStore.chunkWriteCount
        let removed = tail.items.remove(at: 10)
        ThreadStore.save(tail)
        XCTAssertLessThanOrEqual(ThreadStore.chunkWriteCount - written, 3)
        let loaded = try XCTUnwrap(ThreadStore.load("t1"))
        XCTAssertEqual(loaded.items.count, 199)
        XCTAssertFalse(loaded.items.contains { $0.id == removed.id })
        XCTAssertEqual(loaded.items.prefix(120).map(\.id), all.prefix(120).map(\.id))
    }

    func testAShorterThreadDropsTheChunksPastItsEnd() throws {
        ThreadStore.save(thread(items: items(160)))
        ThreadStore.save(thread(items: items(40)))
        XCTAssertEqual(try XCTUnwrap(ThreadStore.load("t1")).items.count, 40)
        let files = try FileManager.default.contentsOfDirectory(atPath: ThreadStore.directory.appendingPathComponent("t1.d").path)
        XCTAssertEqual(files.sorted(), ["000000.json", "header.json"])
    }

    func testAChangedItemInAnOlderLoadedChunkIsWritten() throws {
        let all = items(300)
        ThreadStore.save(thread(items: all))
        var tail = try XCTUnwrap(ThreadStore.tail("t1", limit: 300, track: true))
        tail.items[5].kind = .assistant("changed early")
        ThreadStore.save(tail)
        XCTAssertEqual(try XCTUnwrap(ThreadStore.load("t1")).items[5].kind, .assistant("changed early"))
    }

    func testTheSaveReportsOnlyTheItemsThatChanged() throws {
        ThreadStore.save(thread(items: items(120)))
        var tail = try XCTUnwrap(ThreadStore.tail("t1", track: true))
        var reported: (items: [ChatSession.Item], removed: [UUID])?
        let before = ThreadStore.didSave
        ThreadStore.didSave = { thread, removed in reported = (thread.items, removed) }
        defer { ThreadStore.didSave = before }
        let gone = tail.items.removeFirst().id
        tail.windowStart += 1
        tail.items[3].kind = .assistant("edited")
        tail.items.append(ChatSession.Item(kind: .user("added")))
        ThreadStore.save(tail)
        XCTAssertEqual(reported?.items.map(\.kind), [.assistant("edited"), .user("added")])
        XCTAssertEqual(reported?.removed, [gone])
    }

    // MARK: S6, S7

    func testTheCountCoversTheWholeThreadWhileOnePageIsHeld() throws {
        var all = items(2000)
        all[7].kind = .assistant("a needle from long ago")
        all[1500].kind = .user("another needle")
        ThreadStore.save(thread(items: all))
        let found = ThreadStore.search("t1") { ChatFind.matches(query: "needle", in: [$0]).isEmpty == false }
        XCTAssertEqual(found, [all[7].id, all[1500].id])
        XCTAssertEqual(ThreadStore.position(of: all[7].id, in: "t1"), 7)
    }

    func testTheItemsFromAPositionBackToAnOldMatchAreReadAsOneRange() throws {
        let all = items(500)
        ThreadStore.save(thread(items: all))
        let range = try XCTUnwrap(ThreadStore.items("t1", from: 95, to: 230))
        XCTAssertEqual(range.map(\.id), all[95..<230].map(\.id))
    }

    func testAThreadReadAfterTheFilesChangedUnderItIsNotServedFromMemory() throws {
        ThreadStore.save(thread(items: items(60)))
        _ = ThreadStore.tail("t1", track: true)
        ThreadStore.delete("t1")
        ThreadStore.save(thread(items: items(60, prefix: "fresh")))
        XCTAssertEqual(ThreadStore.tail("t1")?.items.last?.kind, .assistant("fresh59"))
        XCTAssertEqual(try XCTUnwrap(ThreadStore.load("t1")).items.count, 60)
    }
}
