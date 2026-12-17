import XCTest
@testable import IronPetKit

final class SpeakerFrameTests: XCTestCase {
    private struct Permission: ScreenRecordingPermission { var isGranted: Bool }

    /// A grey window with tiles at known rectangles. Synthetic: no faces and no names from a real call.
    private func picture(scale: Int, windowWidth: Int = 600, windowHeight: Int = 300, framed: [CallFrame], thickness: Int = 3,
                         windowOrigin: (Double, Double) = (0, 0), fill: (r: UInt8, g: UInt8, b: UInt8) = (60, 60, 70)) -> RGBAPixels {
        let w = windowWidth * scale, h = windowHeight * scale
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        for i in 0..<(w * h) { bytes[i * 4] = fill.r; bytes[i * 4 + 1] = fill.g; bytes[i * 4 + 2] = fill.b }
        for f in framed {
            let x0 = Int((f.x - windowOrigin.0) * Double(scale)), y0 = Int((f.y - windowOrigin.1) * Double(scale))
            let x1 = x0 + Int(f.width) * scale, y1 = y0 + Int(f.height) * scale
            let t = thickness * scale
            for y in y0..<y1 { for x in x0..<x1 where x < x0 + t || x >= x1 - t || y < y0 + t || y >= y1 - t {
                let i = (y * w + x) * 4
                bytes[i] = 20; bytes[i + 1] = 220; bytes[i + 2] = 40
            } }
        }
        return RGBAPixels(width: w, height: h, bytes: bytes)
    }

    private let left = CallFrame(x: 10, y: 10, width: 280, height: 280)
    private let right = CallFrame(x: 310, y: 10, width: 280, height: 280)
    private var tiles: [CallTile] {
        [CallTile(name: "Ada", micOn: true, frame: left), CallTile(name: "Bo", micOn: true, frame: right)]
    }
    private let window = CallFrame(x: 0, y: 0, width: 600, height: 300)

    // S1
    func testNamesTheTileWithTheGreenFrame() {
        XCTAssertEqual(SpeakerFrameDetector.framedTile(in: picture(scale: 1, framed: [right]), window: window, tiles: tiles), "Bo")
        XCTAssertEqual(SpeakerFrameDetector.framedTile(in: picture(scale: 1, framed: [left], thickness: 2), window: window, tiles: tiles), "Ada")
    }

    func testRetinaPicturesAndWindowOffsetsMapToTheSameTiles() {
        XCTAssertEqual(SpeakerFrameDetector.framedTile(in: picture(scale: 2, framed: [right]), window: window, tiles: tiles), "Bo")
        let offset = CallFrame(x: 1000, y: 200, width: 600, height: 300)
        let moved = tiles.map { CallTile(name: $0.name, micOn: $0.micOn, frame: CallFrame(x: $0.frame.x + 1000, y: $0.frame.y + 200, width: $0.frame.width, height: $0.frame.height)) }
        let framed = CallFrame(x: 1310, y: 210, width: 280, height: 280)
        XCTAssertEqual(SpeakerFrameDetector.framedTile(in: picture(scale: 2, framed: [framed], windowOrigin: (1000, 200)), window: offset, tiles: moved), "Bo")
    }

    // S2
    func testNoFrameOrTwoFramesNameNobody() {
        XCTAssertNil(SpeakerFrameDetector.framedTile(in: picture(scale: 1, framed: []), window: window, tiles: tiles))
        XCTAssertNil(SpeakerFrameDetector.framedTile(in: picture(scale: 1, framed: [left, right]), window: window, tiles: tiles))
    }

    func testAGreenPictureFillingTheTileIsNotAFrame() {
        let green = picture(scale: 1, framed: [], fill: (20, 220, 40))
        XCTAssertNil(SpeakerFrameDetector.framedTile(in: green, window: window, tiles: tiles))
    }

    func testAPictureWithTheWrongShapeIsRefused() {
        XCTAssertNil(SpeakerFrameDetector.framedTile(in: picture(scale: 1, windowHeight: 200, framed: []), window: window, tiles: tiles))
    }

    func testAFramedTileBeatsTheSingleUnmutedRuleAndOtherwiseItApplies() {
        let third = CallFrame(x: 0, y: 0, width: 280, height: 280)
        let roster = CallRoster(tiles: [CallTile(name: "Me", micOn: true, frame: left), CallTile(name: "Ada", micOn: true, frame: right),
                                        CallTile(name: "Bo", micOn: false, frame: third)], localName: "Me")
        XCTAssertEqual(roster.activeSpeaker(framed: nil), "Ada")
        XCTAssertEqual(roster.activeSpeaker(framed: "Bo"), "Bo")
        XCTAssertEqual(roster.activeSpeaker(framed: "Me"), "Ada")
        XCTAssertEqual(roster.activeSpeaker(framed: "Stranger"), "Ada")
    }

    // S3, S4
    func testTheGateCapturesOnlyWhileRecordingWithPermissionInGalleryView() {
        let gallery = CallRoster(tiles: tiles, localName: "Ada", windowFrame: window)
        XCTAssertTrue(SpeakerFrameGate(permission: Permission(isGranted: true)).shouldCapture(recording: true, roster: gallery))
        XCTAssertFalse(SpeakerFrameGate(permission: Permission(isGranted: false)).shouldCapture(recording: true, roster: gallery))
        XCTAssertFalse(SpeakerFrameGate(permission: Permission(isGranted: true)).shouldCapture(recording: false, roster: gallery))
        XCTAssertFalse(SpeakerFrameGate(permission: Permission(isGranted: true)).shouldCapture(recording: true, roster: CallRoster(tiles: tiles, localName: "Ada")))
        let big = CallTile(name: "Bo", micOn: true, frame: CallFrame(x: 0, y: 0, width: 600, height: 300))
        let small = [CallTile(name: "Ada", micOn: true, frame: CallFrame(x: 0, y: 0, width: 100, height: 60)),
                     CallTile(name: "Bo", micOn: true, frame: CallFrame(x: 110, y: 0, width: 100, height: 60))]
        let speakerView = CallRoster(tiles: [big] + small, localName: "Ada", windowFrame: window)
        XCTAssertFalse(SpeakerFrameGate(permission: Permission(isGranted: true)).shouldCapture(recording: true, roster: speakerView))
    }
}
