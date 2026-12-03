import XCTest
@testable import IronPetCore

@MainActor
final class ThreadSaveTests: XCTestCase {
    private var directory: URL!
    private var threadsBefore: URL!

    override func setUp() async throws {
        try await super.setUp()
        TestMemory.isolate()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-save-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        threadsBefore = ThreadStore.directory
        ThreadStore.directory = directory.appendingPathComponent("threads")
    }

    override func tearDown() async throws {
        ThreadStore.directory = threadsBefore
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    private func thread(_ id: String = "t1", items: Int = 3, automation: String? = nil, job: String? = nil, voice: Bool? = nil) -> ChatThread {
        var thread = ChatThread(id: id, title: "First question", workspace: directory.path, updatedAt: Date(timeIntervalSinceNow: -100),
                                items: (0..<items).map { ChatSession.Item(kind: $0 == 0 ? .user("First question") : .assistant("reply \($0)")) },
                                agent: "claude")
        thread.automation = automation
        thread.automationName = automation.map { "Name of \($0)" }
        thread.runs = automation == nil ? nil : 4
        thread.job = job
        thread.voice = voice
        return thread
    }

    /// A session with `saved` open, as `restoreLastChat` leaves it. The saver waits `delay` seconds.
    private func session(opening saved: ChatThread, delay: TimeInterval = 0) -> ChatSession {
        ThreadStore.save(saved)
        let session = ChatSession(restore: false)
        session.threadSaver = ThreadSaver(delay: delay)
        session.open(ThreadStore.load(saved.id)!)
        return session
    }

    private func event(_ session: ChatSession, _ n: Int) {
        session.handleBackground(.toolFinished(id: "call-\(n)", ok: true))
    }

    private func wait(_ condition: @autoclosure () -> Bool, timeout: TimeInterval = 5) async {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    // MARK: S1

    func testSavingDuringATurnDoesNotDecodeTheThread() {
        let session = session(opening: thread(items: 20_000, automation: "daily"))
        let before = ThreadStore.decodeCount
        for n in 0..<10 { event(session, n) }
        session.threadSaver.flush()
        XCTAssertEqual(ThreadStore.decodeCount, before)
    }

    // MARK: S2

    func testSavesInOneWindowBecomeOneWrite() async {
        let writes = Writes()
        let saver = ThreadSaver(delay: 0.2) { writes.add($0) }
        for n in 0..<10 { saver.schedule(self.thread(items: n + 1)) }
        await wait(writes.count > 0)
        try? await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(writes.count, 1)
        XCTAssertEqual(writes.last?.items.count, 10)
        XCTAssertEqual(writes.onMainThread, 0)
    }

    func testTurnEndWritesTheLastStateWithoutWaiting() async {
        let writes = Writes()
        let saver = ThreadSaver(delay: 60) { writes.add($0) }
        saver.schedule(thread(items: 2))
        saver.scheduleNow(thread(items: 5))
        await wait(writes.count > 0)
        XCTAssertEqual(writes.last?.items.count, 5)
        XCTAssertEqual(writes.onMainThread, 0)
    }

    func testFlushWritesPendingSavesBeforeReturning() {
        let writes = Writes()
        let saver = ThreadSaver(delay: 60) { writes.add($0) }
        saver.schedule(thread("a", items: 2))
        saver.schedule(thread("b", items: 3))
        XCTAssertEqual(writes.count, 0)
        saver.flush()
        XCTAssertEqual(Set(writes.ids), ["a", "b"])
    }

    func testAnOlderSnapshotNeverOverwritesANewerOne() async {
        let writes = Writes()
        let saver = ThreadSaver(delay: 0.05) { writes.add($0) }
        for n in 1...200 {
            if n % 7 == 0 { saver.scheduleNow(thread(items: n)) } else { saver.schedule(thread(items: n)) }
        }
        saver.flush()
        let counts = writes.snapshots.map(\.items.count)
        XCTAssertEqual(counts, counts.sorted())
        XCTAssertEqual(counts.last, 200)
    }

    func testChatSavesReachTheFileOnlyAfterTheSaverRuns() {
        let session = session(opening: thread(items: 2), delay: 60)
        session.appendNotice("later")
        event(session, 1)
        XCTAssertEqual(ThreadStore.load("t1")?.items.count, 2)
        session.threadSaver.flush()
        XCTAssertEqual(ThreadStore.load("t1")?.items.count, 3)
    }

    // MARK: S3

    func testAnEventCostsTheMainThreadAFractionOfAWrite() {
        let big = thread(items: 20_000)
        let session = session(opening: big, delay: 60)
        let start = Date()
        for n in 0..<20 { event(session, n) }
        let perEvent = Date().timeIntervalSince(start) / 20
        // Encoding and writing 20,000 items took longer than this on the main thread before the write moved off it.
        XCTAssertLessThan(perEvent, 0.02)
        session.threadSaver.flush()
    }

    func testHistoryListsTheOpenThreadWithoutReadingFiles() {
        ThreadStore.save(thread("other", items: 2))
        let session = session(opening: thread("t1", items: 5), delay: 60)
        let before = ThreadStore.decodeCount
        event(session, 1)
        XCTAssertEqual(ThreadStore.decodeCount, before)
        XCTAssertEqual(session.history.first?.id, "t1")
        XCTAssertEqual(Set(session.history.map(\.id)), ["t1", "other"])
        session.threadSaver.flush()
    }

    func testOpeningAThreadFromHistoryKeepsItsItems() {
        let session = session(opening: thread("t1", items: 5), delay: 60)
        event(session, 1)
        let entry = session.history.first { $0.id == "t1" }!
        session.open(thread("t2", items: 1))
        session.open(entry)
        XCTAssertEqual(session.threadID, "t1")
        XCTAssertEqual(session.items.count, 5)
    }

    // MARK: S4

    private func assertKeepsKind(_ saved: ChatThread, file: StaticString = #filePath, line: UInt = #line) {
        let session = session(opening: saved)
        session.appendNotice("note")
        event(session, 1)
        session.threadSaver.flush()
        let after = ThreadStore.load(saved.id)
        XCTAssertEqual(after?.title, saved.title, file: file, line: line)
        XCTAssertEqual(after?.automation, saved.automation, file: file, line: line)
        XCTAssertEqual(after?.automationName, saved.automationName, file: file, line: line)
        XCTAssertEqual(after?.runs, saved.runs, file: file, line: line)
        XCTAssertEqual(after?.job, saved.job, file: file, line: line)
        XCTAssertEqual(after?.voice, saved.voice, file: file, line: line)
    }

    func testAutomationThreadKeepsItsMarksAfterASave() {
        var saved = thread(automation: "daily")
        saved.title = "Daily report"
        assertKeepsKind(saved)
    }

    func testJobThreadKeepsItsMarksAfterASave() {
        var saved = thread(job: "job-1")
        saved.title = "Job title"
        assertKeepsKind(saved)
    }

    func testVoiceThreadKeepsItsMarksAfterASave() {
        var saved = thread(voice: true)
        saved.title = "Voice title"
        assertKeepsKind(saved)
    }

    func testPlainThreadTitleComesFromTheFirstQuestion() {
        let session = session(opening: thread())
        event(session, 1)
        session.threadSaver.flush()
        XCTAssertEqual(ThreadStore.load("t1")?.title, "First question")
    }
}

private final class Writes: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [ChatThread] = []
    private var main = 0

    func add(_ thread: ChatThread) {
        lock.lock()
        all.append(thread)
        if Thread.isMainThread { main += 1 }
        lock.unlock()
    }

    var snapshots: [ChatThread] { lock.lock(); defer { lock.unlock() }; return all }
    var count: Int { snapshots.count }
    var last: ChatThread? { snapshots.last }
    var ids: [String] { snapshots.map(\.id) }
    var onMainThread: Int { lock.lock(); defer { lock.unlock() }; return main }
}
