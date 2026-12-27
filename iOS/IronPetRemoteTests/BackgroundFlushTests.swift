import XCTest
@testable import IronPetRemote

final class BackgroundFlushTests: XCTestCase {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var begun = 0, ended: [Int] = []
        var expire: (@Sendable () -> Void)?
        func begin(_ e: @escaping @Sendable () -> Void) -> Int { lock.lock(); defer { lock.unlock() }; begun += 1; expire = e; return 7 }
        func end(_ id: Int) { lock.lock(); ended.append(id); lock.unlock() }
        var endedIDs: [Int] { lock.lock(); defer { lock.unlock() }; return ended }
    }

    func testItWaitsThenEndsTheTask() async {
        let recorder = Recorder()
        let box = Flag()
        let flush = BackgroundFlush(begin: recorder.begin, end: recorder.end, wait: { box.set() })
        await flush.flush().value
        XCTAssertEqual(recorder.begun, 1)
        XCTAssertTrue(box.value)
        XCTAssertEqual(recorder.endedIDs, [7])
    }

    func testTheExpirationHandlerEndsTheTaskOnce() async {
        let recorder = Recorder()
        let gate = Flag()
        let flush = BackgroundFlush(begin: recorder.begin, end: recorder.end, wait: { while !gate.value { try? await Task.sleep(nanoseconds: 1_000_000) } })
        let task = flush.flush()
        recorder.expire?()
        XCTAssertEqual(recorder.endedIDs, [7])
        gate.set()
        await task.value
        XCTAssertEqual(recorder.endedIDs, [7])
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock(); private var v = false
        func set() { lock.lock(); v = true; lock.unlock() }
        var value: Bool { lock.lock(); defer { lock.unlock() }; return v }
    }
}
