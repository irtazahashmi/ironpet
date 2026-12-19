import XCTest
@testable import IronPetCore

/// Part AW's experiment: the twelve ways to send a drag (S497, S498, S536) and the runner behind "Try drag variants..." (S499).
final class DesktopDragVariantTests: XCTestCase {
    private let start = DesktopPoint(x: 2577, y: 860)
    private let end = DesktopPoint(x: 2983, y: 860)
    private let centre = DesktopPoint(x: 2610, y: 872)

    private func plan(_ number: Int) -> DesktopDragVariant.Plan {
        DesktopDragVariant.experiments[number - 1].plan(from: start, to: end, centre: centre)
    }

    private func downToUp(_ steps: [DesktopDragStep]) -> TimeInterval {
        guard let down = steps.firstIndex(where: { $0.event.phase == .down }) else { return 0 }
        return steps[down...].reduce(0) { $0 + $1.pause }
    }

    /// S497, S536: twelve variants, numbered 1 to 12, the first today's default, and no two alike.
    func testTheTwelveVariantsAreFixedAndDistinct() {
        let list = DesktopDragVariant.experiments
        XCTAssertEqual(list.map(\.number), Array(1...12))
        XCTAssertEqual(Set(list.map(\.name)).count, 12)
        for (a, b) in zip(list.indices, list.indices.dropFirst()) { XCTAssertNotEqual(list[a], list[b]) }
        for i in list.indices { for j in list.indices where i < j { XCTAssertNotEqual(list[i], list[j], "variants \(i + 1) and \(j + 1) are alike") } }
        // The plans they make differ too, whatever the variant's fields say.
        let plans = (1...12).map { plan($0) }
        for i in plans.indices { for j in plans.indices where i < j { XCTAssertNotEqual(plans[i], plans[j], "plans \(i + 1) and \(j + 1) are alike") } }
    }

    func testTheFirstVariantIsTheDefaultDrag() {
        XCTAssertEqual(plan(1).steps, DesktopMouse.dragPlan(from: start, to: end))
        XCTAssertEqual(plan(1).source, .privateState)
        XCTAssertNil(plan(1).selectAt)
        XCTAssertNil(plan(1).pressAt)
    }

    func testVariantsTwoAndElevenAndTwelveUseTheCombinedSession() {
        XCTAssertEqual(plan(2).source, .combinedSession)
        XCTAssertEqual(plan(2).steps, plan(1).steps, "only the source changes")
        XCTAssertEqual(plan(11).source, .combinedSession)
        XCTAssertEqual(plan(12).source, .combinedSession)
        for number in [1, 3, 4, 5, 6, 7, 8, 9, 10] { XCTAssertEqual(plan(number).source, .privateState, "variant \(number)") }
    }

    /// Variant 3: press, 30 ms, 20 drags over 500 ms, the last held 50 ms, release.
    func testVariantThreeIsTheTwentyDragTiming() {
        let steps = plan(3).steps
        XCTAssertEqual(steps.filter { $0.event.phase == .drag }.count, 20)
        XCTAssertEqual(steps[1].pause, 0.03, accuracy: 1e-9)
        let drags = steps.filter { $0.event.phase == .drag }
        XCTAssertEqual(drags.dropLast().reduce(0) { $0 + $1.pause }, 0.475, accuracy: 1e-9, "19 gaps of 25 ms")
        XCTAssertEqual(drags.last?.pause ?? 0, 0.05, accuracy: 1e-9)
        XCTAssertEqual(steps.last?.event.point, end)
    }

    /// S498: variant 4 sets the non-coalesced bit on every event, and no other variant does.
    func testOnlyVariantFourAndTwelveSetTheNonCoalescedBit() {
        for number in 1...12 {
            let all = plan(number).steps.map(\.event.flags.rawValue)
            let expected: UInt64 = [4, 12].contains(number) ? 0x100 : 0
            XCTAssertTrue(all.allSatisfy { $0 == expected }, "variant \(number)")
        }
    }

    func testVariantFiveSendsAPointEveryFourPointsInUnder150Ms() {
        let steps = plan(5).steps
        let drags = steps.filter { $0.event.phase == .drag }
        XCTAssertEqual(drags.count, 102, "406 points / 4, rounded up")
        XCTAssertEqual(drags.dropLast().reduce(0) { $0 + $1.pause }, 0.150 * 101 / 102, accuracy: 1e-6)
        XCTAssertEqual(plan(1).steps.filter { $0.event.phase == .drag }.count, 37, "the default stops at 37")
    }

    func testVariantSixHoversTwoTenthsBeforeThePress() {
        let steps = plan(6).steps
        XCTAssertEqual(steps[0].event.phase, .move)
        XCTAssertEqual(steps[0].pause, 0.2, accuracy: 1e-9)
        XCTAssertEqual(plan(1).steps[0].pause, 0)
    }

    func testVariantsSevenAndEightAddAStepBeforeTheDrag() {
        XCTAssertEqual(plan(7).pressAt, start)
        XCTAssertEqual(plan(7).pressWait, 0.3, accuracy: 1e-9)
        XCTAssertNil(plan(7).selectAt)
        XCTAssertEqual(plan(8).selectAt, start)
        XCTAssertNil(plan(8).pressAt)
        XCTAssertEqual(plan(7).steps, plan(1).steps)
        XCTAssertEqual(plan(8).steps, plan(1).steps)
    }

    /// S498: variant 9 presses on the block's centre and moves the end by the same offset.
    func testVariantNinePressesOnTheCentreAndKeepsTheDisplacement() {
        let p = plan(9)
        XCTAssertEqual(p.start, centre)
        XCTAssertEqual(p.end, DesktopPoint(x: end.x + 33, y: end.y + 12))
        XCTAssertEqual(p.steps[1].event.point, centre)
        XCTAssertEqual(p.steps.last?.event.point, p.end)
        // With no centre known the variant presses where it was asked to.
        let without = DesktopDragVariant.experiments[8].plan(from: start, to: end, centre: nil)
        XCTAssertEqual(without.start, start)
    }

    /// S498: variant 10 gives the dragged events click state 0 and leaves the press and the release at 1.
    func testVariantTenSetsClickStateZeroOnTheDraggedEvents() {
        let steps = plan(10).steps
        XCTAssertTrue(steps.filter { $0.event.phase == .drag }.allSatisfy { $0.event.clickState == 0 })
        XCTAssertEqual(steps.first { $0.event.phase == .down }?.event.clickState, 1)
        XCTAssertEqual(steps.first { $0.event.phase == .up }?.event.clickState, 1)
        XCTAssertTrue(plan(1).steps.filter { $0.event.phase == .drag }.allSatisfy { $0.event.clickState == 1 })
    }

    /// Variant 11 is the slow timing of an earlier build: hold 0.30 s, 33 steps over 0.60 s, 0.15 s at the end.
    func testVariantElevenIsTheSlowTiming() {
        let steps = plan(11).steps
        XCTAssertEqual(steps[1].pause, 0.30, accuracy: 1e-9)
        let drags = steps.filter { $0.event.phase == .drag }
        XCTAssertEqual(drags.count, 33)
        XCTAssertEqual(drags.dropLast().reduce(0) { $0 + $1.pause }, 0.6, accuracy: 1e-9)
        XCTAssertEqual(drags.last?.pause ?? 0, 0.15, accuracy: 1e-9)
        XCTAssertEqual(drags[0].event.point.x - start.x, 6, accuracy: 1e-9, "the first step is 6 points")
        XCTAssertGreaterThan(downToUp(steps), 1.0)
        XCTAssertLessThan(downToUp(plan(1).steps), 0.25)
    }

    func testVariantTwelveCombinesTheSlowTimingTheHoverTheBitAndTheCentre() {
        let p = plan(12)
        XCTAssertEqual(p.start, centre)
        XCTAssertEqual(p.steps[0].pause, 0.5, accuracy: 1e-9)
        XCTAssertEqual(p.steps[1].pause, 0.30, accuracy: 1e-9)
        XCTAssertTrue(p.steps.allSatisfy { $0.event.flags.rawValue == 0x100 })
        XCTAssertEqual(p.steps.filter { $0.event.phase == .drag }.count, 33)
    }

    /// Every variant ends with the button up on its end point.
    func testEveryPlanPressesAndReleasesOnce() {
        for number in 1...12 {
            let steps = plan(number).steps
            XCTAssertEqual(steps.filter { $0.event.phase == .down }.count, 1, "variant \(number)")
            XCTAssertEqual(steps.filter { $0.event.phase == .up }.count, 1, "variant \(number)")
            XCTAssertEqual(steps.last?.event.phase, .up)
            XCTAssertEqual(steps.last?.event.point, plan(number).end)
        }
    }

    func testTheQuestionNamesTheAppThePointsAndTheRealPointer() {
        XCTAssertEqual(DesktopDragVariant.question(app: "Calendar", from: start, to: end),
                       "Try 12 ways to drag in Calendar from (2577, 860) to (2983, 860)? Each try moves the real pointer. Use a test event; a try that works moves it.")
    }

    // MARK: The runner

    private final class FakePointer: DesktopPointerDriver {
        var events: [DesktopMouseEvent] = []
        var waits: [TimeInterval] = []
        var fail = false
        func location() -> DesktopPoint? { nil }
        func post(_ event: DesktopMouseEvent) -> Bool {
            if fail { return false }
            events.append(event)
            return true
        }
        func scroll(_ event: DesktopScrollEvent) -> Bool { true }
        func warp(to point: DesktopPoint) {}
        func pause(_ seconds: TimeInterval) { waits.append(seconds) }
        func display(at point: DesktopPoint) -> DesktopDisplay? { nil }
    }

    /// A fake Mac: a crop is flat grey unless the try is the one that moves the event.
    private final class World {
        let private_ = FakePointer(), combined = FakePointer()
        var moves: Int?
        var current = 0
        var cropCalls = 0
        var pictures: [String] = []
        var jsons: [String: Data] = [:]
        var lines: [String] = []
        var waits: [TimeInterval] = []
        var pressed: [DesktopPoint] = []
        var pressWorks = true
        var stopAfter: Int?
        var started = 0
        var clock = Date(timeIntervalSince1970: 1_000)

        func hooks() -> DesktopDragVariantHooks {
            DesktopDragVariantHooks(
                pointer: { [self] in $0 == .combinedSession ? combined : private_ },
                press: { [self] in pressed.append($0); return pressWorks },
                crop: { [self] rect in
                    cropCalls += 1
                    let before = cropCalls % 2 == 1
                    let moved = !before && moves == (cropCalls / 2)
                    var crop = DesktopCrop(rect: rect, width: 20, height: 20, grey: 100, capturedAt: before ? Date(timeIntervalSince1970: 0) : Date(timeIntervalSince1970: 100_000))
                    if moved { for i in 0..<(20 * 20) { crop.pixels[i * 4] = 250; crop.pixels[i * 4 + 1] = 250; crop.pixels[i * 4 + 2] = 250 } }
                    return crop
                },
                savePicture: { [self] in pictures.append($0) },
                saveJSON: { [self] in jsons[$0] = $1 },
                log: { [self] in lines.append($0) },
                cancelled: { [self] in stopAfter.map { started >= $0 } ?? false },
                mayStart: { [self] in started += 1; return true },
                now: { [self] in clock = clock.addingTimeInterval(0.01); return clock },
                wait: { [self] in waits.append($0) })
        }
    }

    private let target = DesktopDragVariantTarget(appName: "Calendar", start: DesktopPoint(x: 2577, y: 860), end: DesktopPoint(x: 2983, y: 860),
                                                  centre: DesktopPoint(x: 2610, y: 872))

    /// S499: the runner stops at the first variant that moved something, saves before and after pictures and a JSON, and logs a line per try.
    func testTheRunnerStopsAtTheFirstVariantThatMovesTheEvent() {
        let world = World()
        world.moves = 4
        let results = DesktopDragVariantRunner.run(target, caseName: "case", hooks: world.hooks())
        XCTAssertEqual(results.map(\.number), [1, 2, 3, 4])
        XCTAssertEqual(results.map(\.outcome), [.noEffect, .noEffect, .noEffect, .moved])
        XCTAssertEqual(world.lines, [
            "Drag variant 1 (default timing): no effect",
            "Drag variant 2 (combined session source): no effect",
            "Drag variant 3 (press, 30 ms, 20 drags over 500 ms): no effect",
            "Drag variant 4 (non-coalesced flag bit): moved",
        ])
        XCTAssertEqual(world.pictures, (1...4).flatMap { ["case-\($0)-before", "case-\($0)-after"] }.sorted { a, b in
            let na = Int(a.split(separator: "-")[1])!, nb = Int(b.split(separator: "-")[1])!
            return na == nb ? a.hasSuffix("before") && b.hasSuffix("after") : na < nb })
        XCTAssertEqual(Set(world.jsons.keys), Set((1...4).map { "case-\($0)-after" }))
    }

    func testTheJSONNamesTheVariantAndWhatWasMeasured() throws {
        let world = World()
        world.moves = 1
        DesktopDragVariantRunner.run(target, caseName: "case", hooks: world.hooks())
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(world.jsons["case-1-after"])) as? [String: Any])
        XCTAssertEqual(object["number"] as? Int, 1)
        XCTAssertEqual(object["verdict"] as? String, "changed")
        XCTAssertEqual(object["source"] as? String, "privateState")
        XCTAssertEqual(object["startX"] as? Double, 2577)
        XCTAssertNotNil(object["changedPixels"])
    }

    func testTheRunnerWaitsHalfASecondBeforeTheAfterPicture() {
        let world = World()
        world.moves = 1
        DesktopDragVariantRunner.run(target, caseName: "case", hooks: world.hooks())
        XCTAssertEqual(world.waits, [0.5])
    }

    /// With no variant moving anything all twelve run, in order, and none is called a failure.
    func testWhenNothingMovesAllTwelveRunInOrder() {
        let world = World()
        let results = DesktopDragVariantRunner.run(target, caseName: "case", hooks: world.hooks())
        XCTAssertEqual(results.map(\.number), Array(1...12))
        XCTAssertTrue(results.allSatisfy { $0.outcome == .noEffect })
        XCTAssertEqual(world.combined.events.filter { $0.phase == .down }.count, 3, "variants 2, 11 and 12 use the combined session")
        XCTAssertEqual(world.private_.events.filter { $0.phase == .down }.count, 10, "nine drags and the click that variant 8 sends first")
    }

    func testSelectFirstClicksTheStartAndAnAXPressIsSentWhereAsked() {
        let world = World()
        DesktopDragVariantRunner.run(target, caseName: "case", hooks: world.hooks())
        XCTAssertEqual(world.pressed, [target.start], "only variant 7 presses")
        // Variant 8 clicks before it drags, so the private pointer sees one more press than it has drags.
        XCTAssertEqual(world.private_.events.filter { $0.phase == .down }.count, 10)
        XCTAssertTrue(world.waits.contains(DesktopDragVariant.selectWait))
        XCTAssertTrue(world.waits.contains(0.3))
    }

    func testAMissingAXPressStillWaitsAndSaysSo() {
        let world = World()
        world.pressWorks = false
        DesktopDragVariantRunner.run(target, caseName: "case", hooks: world.hooks(), variants: [DesktopDragVariant.experiments[6]])
        XCTAssertTrue(world.lines.contains { $0.contains("nothing to press") })
        XCTAssertTrue(world.waits.contains(0.3))
    }

    /// Esc: the run stops before the next try and the pointer's button is let go.
    func testStoppingEndsTheRunBetweenTries() {
        let world = World()
        world.stopAfter = 2
        let results = DesktopDragVariantRunner.run(target, caseName: "case", hooks: world.hooks())
        XCTAssertEqual(results.last?.outcome, .stopped)
        XCTAssertLessThan(results.count, 12)
        for pointer in [world.private_, world.combined] {
            XCTAssertEqual(pointer.events.filter { $0.phase == .down }.count, pointer.events.filter { $0.phase == .up }.count)
        }
    }

    func testAPointerThatCannotPostEndsTheRunWithAFailure() {
        let world = World()
        world.private_.fail = true
        let results = DesktopDragVariantRunner.run(target, caseName: "case", hooks: world.hooks())
        XCTAssertEqual(results.map(\.outcome), [.failed])
        XCTAssertEqual(world.lines, ["Drag variant 1 (default timing): the events could not be sent"])
    }

    func testAStaleCaptureIsCannotTellAndTheRunGoesOn() {
        let world = World()
        var hooks = world.hooks()
        hooks.crop = { rect in DesktopCrop(rect: rect, width: 20, height: 20, grey: 100, capturedAt: Date(timeIntervalSince1970: 0)) }
        let results = DesktopDragVariantRunner.run(target, caseName: "case", hooks: hooks, variants: Array(DesktopDragVariant.experiments.prefix(2)))
        XCTAssertEqual(results.map(\.outcome), [.cannotTell, .cannotTell])
    }

    // MARK: Files and the log card

    func testTheFilesAreWrittenToTheFolderAndNeverOutsideIt() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("drag-probe-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = DesktopDragProbeFiles(folder: folder) { _ in Data([1, 2, 3]) }
        XCTAssertTrue(files.save(DesktopPicture(data: Data([9]), mediaType: "image/jpeg", width: 1, height: 1), as: "a-1-before"))
        XCTAssertTrue(files.saveJSON(Data("{}".utf8), as: "a-1-after"))
        XCTAssertFalse(files.saveJSON(Data("{}".utf8), as: "../escape"))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("a-1-before.png")), Data([1, 2, 3]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["a-1-after.json", "a-1-before.png"])
        XCTAssertEqual(DesktopDragProbeFiles.defaultFolder.path, "/Users/Shared/pr1092-frames/drag-probe")
    }

    func testTheCaseNameHoldsTheTimeAndTheApp() {
        let date = Date(timeIntervalSince1970: 1_797_678_192)
        XCTAssertEqual(DesktopDragProbeFiles.caseName(app: "Calendar", at: date, timeZone: TimeZone(identifier: "UTC")!), "20261219-110312-calendar")
    }

    func testTheHelperLogCardShowsOneLinePerTry() throws {
        let log = DesktopDragProbeLog()
        XCTAssertNil(log.row(now: Date()))
        let at = Date(timeIntervalSince1970: 1_000_000)
        log.begin(title: "Try drag variants in Calendar", at: at)
        log.add("Drag variant 1 (default timing): no effect")
        let running = try XCTUnwrap(log.row(now: at))
        XCTAssertEqual(running.ending, "Running")
        XCTAssertEqual(running.actions, ["Drag variant 1 (default timing): no effect"])
        log.end()
        XCTAssertEqual(try XCTUnwrap(log.row(now: at.addingTimeInterval(300))).ending, "Done")
        XCTAssertEqual(try XCTUnwrap(log.row(now: at.addingTimeInterval(300))).ago, "5 min ago")
    }
}
