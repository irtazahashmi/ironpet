import CoreGraphics
import IronPetCore
import XCTest
@testable import DragProbe

/// S500: DragProbe is built and unit-tested only. Nothing here posts an event or looks at a real display.
final class DragProbeTests: XCTestCase {
    func testTheArgumentsGiveTheDragTheCentreAndTheFolder() throws {
        let parsed = try ProbeArguments.parse(["--from", "2577,860", "--to", "2983, 860", "--centre", "2610,872", "--app", "Calendar", "--out", "/tmp/probe"]).get()
        XCTAssertEqual(parsed.start, DesktopPoint(x: 2577, y: 860))
        XCTAssertEqual(parsed.end, DesktopPoint(x: 2983, y: 860))
        XCTAssertEqual(parsed.centre, DesktopPoint(x: 2610, y: 872))
        XCTAssertEqual(parsed.folder.path, "/tmp/probe")
        XCTAssertEqual(parsed.appName, "Calendar")
    }

    func testTheDefaultsAreTheMacMiniFolderAndCalendar() throws {
        let parsed = try ProbeArguments.parse(["--from", "1,2", "--to", "3,4"]).get()
        XCTAssertNil(parsed.centre)
        XCTAssertEqual(parsed.folder.path, "/Users/Shared/pr1092-frames/drag-probe-mac-mini")
        XCTAssertEqual(parsed.appName, "Calendar")
    }

    func testBadArgumentsAreRefusedWithAReason() {
        XCTAssertEqual(ProbeArguments.parse(["--to", "3,4"]), .failure(.missing("--from")))
        XCTAssertEqual(ProbeArguments.parse(["--from", "1,2"]), .failure(.missing("--to")))
        XCTAssertEqual(ProbeArguments.parse(["--from", "1;2", "--to", "3,4"]), .failure(.notAPoint("--from", "1;2")))
        XCTAssertEqual(ProbeArguments.parse(["--from", "1,2", "--to", "nan,4"]), .failure(.notAPoint("--to", "nan,4")))
        XCTAssertEqual(ProbeArguments.parse(["--from", "1,2", "--to", "3,4", "--out", "relative"]), .failure(.notAbsolute("relative")))
        XCTAssertEqual(ProbeArguments.parse(["--from", "1,2", "--to", "3,4", "--wat", "x"]), .failure(.unknown("--wat")))
        XCTAssertEqual(ProbeArguments.parse(["--from"]), .failure(.missing("--from")))
    }

    func testWithNoPermissionNothingMayRunAndEachMissingOneIsNamed() {
        XCTAssertEqual(DragProbeApp.missingPermissions(trusted: false, postEvents: false, screen: false),
                       ["Accessibility", "Post events (Input Monitoring)", "Screen Recording"])
        XCTAssertEqual(DragProbeApp.missingPermissions(trusted: true, postEvents: true, screen: false), ["Screen Recording"])
        XCTAssertEqual(DragProbeApp.missingPermissions(trusted: true, postEvents: true, screen: true), [])
    }

    func testTheSummaryNamesTheVariantThatMoved() throws {
        let arguments = try ProbeArguments.parse(["--from", "1,2", "--to", "3,4"]).get()
        let moved = DesktopDragVariantResult(number: 4, name: "non-coalesced flag bit", outcome: .moved)
        let none = DesktopDragVariantResult(number: 1, name: "default timing", outcome: .noEffect)
        XCTAssertTrue(DragProbeApp.summary([none, moved], arguments: arguments).contains("Variant 4 moved the event."))
        XCTAssertTrue(DragProbeApp.summary([none], arguments: arguments).contains("No variant moved the event."))
        XCTAssertTrue(DragProbeApp.summary([none], arguments: arguments).contains("Drag variant 1 (default timing): no effect"))
    }

    func testTheBundleIsAnAgentAppWithItsOwnIdentity() {
        let plist = DragProbeApp.infoPlist()
        XCTAssertEqual(plist["CFBundleIdentifier"] as? String, "dev.ironpet.dragprobe")
        XCTAssertEqual(plist["CFBundleExecutable"] as? String, "DragProbe")
        XCTAssertEqual(plist["LSUIElement"] as? Bool, true)
    }

    /// The pixels of an image come out as RGBA with row 0 at the top, so two crops of one box compare pixel for pixel.
    func testACropKeepsRowsAndChannels() throws {
        var bytes = [UInt8](repeating: 0, count: 2 * 2 * 4)
        bytes.replaceSubrange(0..<4, with: [10, 20, 30, 255])      // top left
        bytes.replaceSubrange(12..<16, with: [200, 100, 50, 255])  // bottom right
        let image = try XCTUnwrap(bytes.withUnsafeMutableBytes { buffer -> CGImage? in
            CGContext(data: buffer.baseAddress, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8, space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        })
        let crop = try XCTUnwrap(ProbeScreen.crop(from: image, rect: DesktopRect(x: 0, y: 0, width: 2, height: 2), at: Date()))
        XCTAssertEqual(Array(crop.pixels[0..<3]), [10, 20, 30])
        XCTAssertEqual(Array(crop.pixels[12..<15]), [200, 100, 50])
        XCTAssertTrue(crop.isValid)
    }

    func testTheProbeEventsCarryTheVariantsFlagsAndClickState() throws {
        let variant = DesktopDragVariant.experiments[3]
        let plan = variant.plan(from: DesktopPoint(x: 10, y: 10), to: DesktopPoint(x: 200, y: 10))
        let events = try plan.steps.map { try XCTUnwrap(ProbePointer.cgEvent(for: $0.event, source: nil)) }
        XCTAssertTrue(events.allSatisfy { $0.flags.rawValue & 0x100 != 0 })
        XCTAssertEqual(events.filter { $0.type == .leftMouseDown }.count, 1)
    }
}
