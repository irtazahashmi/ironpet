import XCTest
@testable import IronPetCore
import IronPetKit

final class ThreadStoreDirectoryTests: XCTestCase {
    private var root: URL!
    private var folderA: URL!
    private var folderB: URL!
    private var directoryBefore: URL!
    private var databaseBefore: Database?

    override func setUp() {
        super.setUp()
        TestMemory.isolate()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-dir-\(UUID().uuidString)")
        folderA = root.appendingPathComponent("a")
        folderB = root.appendingPathComponent("b")
        directoryBefore = ThreadStore.directory
        databaseBefore = ThreadStore.database
        ThreadStore.database = nil
        ThreadStore.directory = folderA
    }

    override func tearDown() {
        ThreadStore.directory = directoryBefore
        ThreadStore.database = databaseBefore
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    /// A stress test: it fails reliably only when the read and the write overlap.
    func testReadingWhileAnotherThreadChangesTheDirectory() {
        let original = ThreadStore.directory
        defer { ThreadStore.directory = original }
        let done = DispatchSemaphore(value: 0)
        let finished = Atomic()
        DispatchQueue.global().async {
            while !finished.value {
                ThreadStore.directory = self.folderA
                ThreadStore.directory = self.folderB
            }
            done.signal()
        }
        DispatchQueue.concurrentPerform(iterations: 20_000) { _ in
            _ = ThreadStore.file("t1")
        }
        finished.value = true
        done.wait()
    }

    func testPendingSaveLandsInTheFolderItWasScheduledFor() {
        let thread = ChatThread(id: "pending", title: "Question", workspace: root.path, updatedAt: Date(),
                                items: [ChatSession.Item(kind: .user("Question"))], agent: "claude")
        ThreadSaver.shared.schedule(thread)
        ThreadStore.directory = folderB
        let header = "pending.d/header.json"
        XCTAssertTrue(FileManager.default.fileExists(atPath: folderA.appendingPathComponent(header).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folderB.appendingPathComponent(header).path))
    }
}

private final class Atomic: @unchecked Sendable { // every access to flag holds lock
    private let lock = NSLock()
    private var flag = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return flag }
        set { lock.lock(); flag = newValue; lock.unlock() }
    }
}
