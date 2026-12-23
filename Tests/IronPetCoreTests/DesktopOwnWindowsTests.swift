import XCTest
@testable import IronPetCore

/// Part AS (S443, S444, S445, S449, S453): ironpet's own windows as the helper sees them.
final class DesktopOwnWindowsTests: XCTestCase {
    private let own = "dev.ironpet.app"

    private func ref(_ id: UInt32, _ bundle: String, _ x: Double, _ width: Double, layer: Int? = 0) -> DesktopWindowRef {
        DesktopWindowRef(app: CaptureApp(bundleId: bundle, name: bundle, pid: 1), title: "", windowID: id,
                         frame: DesktopRect(x: x, y: 0, width: width, height: 300), displayID: 1, isFront: false, layer: layer)
    }

    func testARegisteredCoveringWindowBecomesACoveredBoxAndAPassThroughOneIsLeftOut() {
        let list = [ref(10, own, 0, 500), ref(11, own, 600, 100, layer: 3), ref(12, "com.example.notes", 0, 900)]
        let registry = [DesktopOwnWindow(number: 10, name: "IronPet window", role: .covering), DesktopOwnWindow(number: 11, name: "pet", role: .passThrough)]
        let split = DesktopOwnWindows.classify(list: list, registry: registry, ownBundleId: own)
        XCTAssertEqual(split.covering.map(\.ref.windowID), [10])
        XCTAssertEqual(split.covering.first?.name, "IronPet window")
        XCTAssertEqual(split.passThrough.map(\.windowID), [11])
        XCTAssertTrue(split.unregistered.isEmpty)
    }

    func testAnUnregisteredOwnWindowIsPassThroughAndNamedOnce() {
        let split = DesktopOwnWindows.classify(list: [ref(20, own, 0, 3440, layer: 1000)], registry: [], ownBundleId: own)
        XCTAssertTrue(split.covering.isEmpty)
        XCTAssertEqual(split.passThrough.map(\.windowID), [20])
        XCTAssertEqual(split.unregistered.map(DesktopOwnWindows.unregisteredLine), ["Unregistered ironpet window 20, layer 1000, left out"])
    }

    func testSizeAndLayerNeverDecideTheRole() {
        // A window as large as the display on layer 1000 is pass-through when the app says so, and a small one on layer 0 is covering.
        let list = [ref(30, own, 0, 3440, layer: 1000), ref(31, own, 0, 40, layer: 0)]
        let registry = [DesktopOwnWindow(number: 30, name: "flame overlay", role: .passThrough), DesktopOwnWindow(number: 31, name: "IronPet window", role: .covering)]
        let split = DesktopOwnWindows.classify(list: list, registry: registry, ownBundleId: own)
        XCTAssertEqual(split.covering.map(\.ref.windowID), [31])
        XCTAssertEqual(split.passThrough.map(\.windowID), [30])
    }

    func testAWindowOfAnotherAppWithARegisteredNumberIsNotOwn() {
        let split = DesktopOwnWindows.classify(list: [ref(40, "com.example.notes", 0, 500)], registry: [DesktopOwnWindow(number: 40, name: "x", role: .covering)], ownBundleId: own)
        XCTAssertTrue(split.covering.isEmpty && split.passThrough.isEmpty)
    }

    func testTheOwnBundleIdIsWhateverTheBuildIs() {
        for bundle in ["dev.ironpet.app", "com.ironpet.app"] {
            let split = DesktopOwnWindows.classify(list: [ref(50, bundle, 0, 400)], registry: [DesktopOwnWindow(number: 50, name: "IronPet window", role: .covering)], ownBundleId: bundle)
            XCTAssertEqual(split.covering.count, 1, bundle)
        }
    }

    func testTheBlockLineSaysWhatIsCoveredAndThatActingThereHidesTheWindow() {
        let box = DesktopCoveredBox(x: 120, y: 80, width: 500, height: 620, name: "IronPet window")
        XCTAssertEqual(DesktopOwnWindows.blockLine(box),
                       "Covered by the IronPet window at 120,80 to 620,700 (pixels). What is behind it is not visible; acting there hides the window first.")
    }

    func testTheBoxIsNeitherBlackNorAPrivacyBlank() {
        XCTAssertEqual(DesktopOwnWindows.fillHex, "6E6E73")
        XCTAssertNotEqual(DesktopOwnWindows.fillHex, "000000")
    }

    func testCoveringFindsOnlyTheWindowsThatHoldThePoint() {
        let list = [ref(60, own, 0, 500), ref(61, own, 600, 200)]
        let registry = [DesktopOwnWindow(number: 60, name: "a", role: .covering), DesktopOwnWindow(number: 61, name: "b", role: .covering)]
        let split = DesktopOwnWindows.classify(list: list, registry: registry, ownBundleId: own)
        XCTAssertEqual(DesktopOwnWindows.covering(point: DesktopPoint(x: 100, y: 100), in: split).map(\.ref.windowID), [60])
        XCTAssertTrue(DesktopOwnWindows.covering(point: DesktopPoint(x: 550, y: 100), in: split).isEmpty)
    }

    // MARK: S445

    private func print(_ value: (Int, Int) -> UInt8) -> DesktopPixelPrint {
        var cells: [UInt8] = []
        for row in 0..<32 { for column in 0..<32 { cells.append(value(column, row)) } }
        return DesktopPixelPrint(width: 32, height: 32, cells: cells)
    }

    func testAFrameMostlyCoveredByTheChatWindowIsUsableAndReportsItsCoveredShare() {
        let stats = DesktopFrameCheck.Stats(width: 1280, height: 800)
        let cover = [DesktopRect(x: 0, y: 0, width: 960, height: 800)]
        // The grey box fills the cover; the rest is plain, so nothing but the covered area has content.
        let grey = print { column, _ in column < 24 ? 110 : 40 }
        let judgement = DesktopFrameCheck.usable(print: grey, stats: stats, blanked: [], onPurpose: false, covered: cover)
        XCTAssertEqual(judgement.coveredShare, 0.75, accuracy: 0.05)
        XCTAssertEqual(judgement.blankedShare, 0)
        // Without the covered rects the same frame is flat outside the grey and has one edge: still fine. A frame that is only the
        // grey box, covered whole, is not blank either.
        let all = DesktopFrameCheck.usable(print: print { _, _ in 110 }, stats: stats, blanked: [], onPurpose: false,
                                           covered: [DesktopRect(x: 0, y: 0, width: 1280, height: 800)])
        XCTAssertEqual(all.verdict, .usable)
        XCTAssertEqual(all.coveredShare, 1, accuracy: 0.001)
    }

    func testCoveredBoxesNeverStartTheRetakeButAFrameFlatOutsideThemStillCounts() {
        let stats = DesktopFrameCheck.Stats(width: 1280, height: 800)
        let cover = [DesktopRect(x: 0, y: 0, width: 640, height: 800)]
        let shot = DesktopFrameShot(picture: DesktopPicture(data: Data([1]), mediaType: "image/jpeg"), print: print { column, _ in column < 16 ? 110 : 0 })
        var takes = 0
        let outcome = DesktopFrameRetake(sleep: { _ in }).run(stats: stats, blanked: [], onPurpose: false, covered: cover) { _ in takes += 1; return shot }
        // The right half is flat black with no edge: that is a blank frame outside the box, so it is retaken, and the covered area did not save it.
        XCTAssertNil(outcome.picture)
        XCTAssertEqual(takes, DesktopFrameRetake.retakes + 2)
        let good = DesktopFrameShot(picture: DesktopPicture(data: Data([2]), mediaType: "image/jpeg"), print: print { column, row in column < 16 ? 110 : UInt8(30 + (row * 5) % 90) })
        takes = 0
        let ok = DesktopFrameRetake(sleep: { _ in }).run(stats: stats, blanked: [], onPurpose: false, covered: cover) { _ in takes += 1; return good }
        XCTAssertEqual(takes, 1, "a frame with content outside the box and a covered box is sent at once")
        XCTAssertEqual(ok.coveredShare, 0.5, accuracy: 0.05)
    }

    func testAFramePaintedAllOverWithNoReasonAndNoCoveredBoxStaysBlank() {
        let stats = DesktopFrameCheck.Stats(width: 1280, height: 800)
        let all = [DesktopRect(x: 0, y: 0, width: 1280, height: 800)]
        XCTAssertEqual(DesktopFrameCheck.usable(print: print { _, _ in 0 }, stats: stats, blanked: all, onPurpose: false).verdict, .blank)
    }

    // MARK: S453

    func testASavedFrameListsItsCoveredBoxesInTheJSON() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("covered-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let saver = DesktopFrameSaver(folder: folder, png: { _ in Data([0x89]) })
        var facts = DesktopFrameFacts(app: "Calendar", origin: .stream, brightness: nil, painted: .no, paintedShare: 0)
        facts.covered = [DesktopCoveredBox(x: 120, y: 80, width: 500, height: 620, name: "IronPet window")]
        let name = try XCTUnwrap(saver.save(picture: DesktopPicture(data: Data([1]), mediaType: "image/jpeg"), facts: facts, screenBlock: "", task: "20261219-002000", step: 1))
        let json = try Data(contentsOf: folder.appendingPathComponent(name + ".json"))
        let record = try JSONDecoder().decode(DesktopFrameRecord.self, from: json)
        XCTAssertEqual(record.covered, facts.covered)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        let first = try XCTUnwrap((object["covered"] as? [[String: Any]])?.first)
        XCTAssertEqual(first["name"] as? String, "IronPet window")
        XCTAssertEqual(first["width"] as? Double, 500)
    }

    // MARK: S449, the pointer-busy signal that makes the pet click-through

    func testThePointerBusySignalFiresOnTheFirstEventAndAfterTheTail() {
        let own = DesktopOwnInput()
        let started = expectation(description: "busy")
        let ended = expectation(description: "idle")
        let states = Locked<[Bool]>([])
        own.pointerBusyChanged = { busy in
            states.mutate { $0.append(busy) }
            if busy { started.fulfill() } else { ended.fulfill() }
        }
        own.beginPointer()
        own.beginPointer()
        own.endPointer()
        own.endPointer()
        wait(for: [started, ended], timeout: 3, enforceOrder: true)
        XCTAssertEqual(states.value, [true, false])
    }
}

private final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T { lock.lock(); defer { lock.unlock() }; return stored }
    func mutate(_ body: (inout T) -> Void) { lock.lock(); body(&stored); lock.unlock() }
}
