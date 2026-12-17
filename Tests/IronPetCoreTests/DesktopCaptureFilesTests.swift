import XCTest
@testable import IronPetCore

final class DesktopCaptureFilesTests: XCTestCase {
    private var folder: URL!
    private var files: DesktopCaptureFiles!

    override func setUp() {
        super.setUp()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-capture-files-\(UUID().uuidString)", isDirectory: true)
        files = DesktopCaptureFiles(directory: folder)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private let moment = Date(timeIntervalSince1970: 1_800_000_000)

    func testAFileIsNamedByTimeAndLabel() throws {
        let url = try files.write(Data([1]), label: "Revenue Chart!", at: moment)
        XCTAssertTrue(url.lastPathComponent.hasPrefix("capture-"))
        XCTAssertTrue(url.lastPathComponent.hasSuffix("-revenue-chart.png"), url.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: url), Data([1]))
        XCTAssertEqual(url.deletingLastPathComponent().standardizedFileURL, folder.standardizedFileURL)
    }

    func testTheLabelKeepsOnlyLettersDigitsAndHyphensAndAtMost30Characters() {
        XCTAssertEqual(DesktopCaptureFiles.sanitized("  Q3 / Sales (EU)  "), "q3-sales-eu")
        XCTAssertEqual(DesktopCaptureFiles.sanitized("../../etc/passwd"), "etc-passwd")
        XCTAssertEqual(DesktopCaptureFiles.sanitized(""), "capture")
        XCTAssertEqual(DesktopCaptureFiles.sanitized("!!!"), "capture")
        let long = DesktopCaptureFiles.sanitized(String(repeating: "abcdefghij ", count: 10))
        XCTAssertLessThanOrEqual(long.count, 30)
        XCTAssertFalse(long.hasSuffix("-"))
    }

    func testTwoFilesInOneSecondDoNotOverwrite() throws {
        let first = try files.write(Data([1]), label: "chart", at: moment)
        let second = try files.write(Data([2]), label: "chart", at: moment)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(files.list().count, 2)
        XCTAssertEqual(try Data(contentsOf: first), Data([1]))
    }

    func testAFileOutlivesTheRequestAndDeleteAllRemovesIt() throws {
        let url = try files.write(Data([1]), label: "chart", at: moment)
        // Nothing happens at the end of a request: only the conversation clearing deletes.
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        files.deleteAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(files.list().isEmpty)
    }

    func testAVideoFileIsKeptAndSweptLikeAPicture() throws {
        let url = try files.reserve(label: "chart", extension: "mp4", at: moment)
        XCTAssertTrue(url.lastPathComponent.hasSuffix("-chart.mp4"), url.lastPathComponent)
        try Data([1]).write(to: url)
        XCTAssertEqual(files.list(), [url])
        let second = try files.reserve(label: "chart", extension: "mp4", at: moment)
        XCTAssertNotEqual(url, second, "a second recording in the same second gets a number")
        DesktopCaptureFiles(directory: folder).sweepLeftovers()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testLeftoversAreSweptAtLaunchAndOtherFilesAreKept() throws {
        let old = try files.write(Data([1]), label: "old", at: moment)
        let other = folder.appendingPathComponent("notes.txt")
        try Data([9]).write(to: other)
        DesktopCaptureFiles(directory: folder).sweepLeftovers()
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }

    func testDeletingWithNoFolderIsHarmless() {
        files.deleteAll()
        files.sweepLeftovers()
        XCTAssertTrue(files.list().isEmpty)
    }
}

final class DesktopCaptureGeometryTests: XCTestCase {
    private let window = DesktopRect(x: 100, y: 50, width: 800, height: 600)

    func testAnElementIsCutToTheWindow() {
        let cut = DesktopCaptureGeometry.crop(element: DesktopRect(x: 700, y: 500, width: 400, height: 300), in: window)
        XCTAssertEqual(cut, DesktopRect(x: 700, y: 500, width: 200, height: 150))
    }

    func testAnEmptyTinyOrOutsideElementHasNoCrop() {
        XCTAssertNil(DesktopCaptureGeometry.crop(element: DesktopRect(x: 200, y: 100, width: 0, height: 50), in: window))
        XCTAssertNil(DesktopCaptureGeometry.crop(element: DesktopRect(x: 200, y: 100, width: 3, height: 50), in: window))
        XCTAssertNil(DesktopCaptureGeometry.crop(element: DesktopRect(x: 2000, y: 100, width: 50, height: 50), in: window))
        XCTAssertNil(DesktopCaptureGeometry.crop(element: DesktopRect(x: 98, y: 100, width: 5, height: 50), in: window), "2 points inside is under the minimum")
    }

    func testPixelsOfAScreenshotBecomePointsOnTheScreen() throws {
        let map = try XCTUnwrap(DesktopShotMap(pixelWidth: 400, pixelHeight: 300, window: window))
        XCTAssertEqual(DesktopCaptureGeometry.crop(pixels: DesktopRect(x: 40, y: 30, width: 100, height: 60), map: map),
                       DesktopRect(x: 180, y: 110, width: 200, height: 120))
        XCTAssertNil(DesktopCaptureGeometry.crop(pixels: DesktopRect(x: 0, y: 0, width: 3, height: 60), map: map))
        XCTAssertNil(DesktopCaptureGeometry.crop(pixels: DesktopRect(x: 500, y: 0, width: 60, height: 60), map: map))
        let partly = DesktopCaptureGeometry.crop(pixels: DesktopRect(x: 350, y: 250, width: 100, height: 100), map: map)
        XCTAssertEqual(partly, DesktopRect(x: 800, y: 550, width: 100, height: 100))
    }

    func testPasswordFieldsInsideTheCropAreTheBlanking() {
        let crop = DesktopRect(x: 0, y: 0, width: 100, height: 100)
        let blanking = DesktopCaptureGeometry.blanking(secure: [DesktopRect(x: 80, y: 80, width: 50, height: 50), DesktopRect(x: 200, y: 200, width: 10, height: 10)], in: crop)
        XCTAssertEqual(blanking, [DesktopRect(x: 80, y: 80, width: 20, height: 20)])
    }

    func testPointsBecomeWholePixelsRoundedOutward() throws {
        let frame = DesktopRect(x: 10, y: 20, width: 100, height: 50)
        let box = try XCTUnwrap(DesktopCaptureGeometry.pixels(of: DesktopRect(x: 20.2, y: 30.2, width: 10, height: 10), in: frame, imageWidth: 200, imageHeight: 100))
        XCTAssertEqual(box.x, 20); XCTAssertEqual(box.y, 20); XCTAssertEqual(box.width, 21); XCTAssertEqual(box.height, 21)
        XCTAssertNil(DesktopCaptureGeometry.pixels(of: DesktopRect(x: 500, y: 500, width: 10, height: 10), in: frame, imageWidth: 200, imageHeight: 100))
    }

    func testALongPictureIsFittedToTheLongEdge() {
        XCTAssertEqual(DesktopCaptureGeometry.fitted(width: 8000, height: 2000, longEdge: 4096).width, 4096)
        XCTAssertEqual(DesktopCaptureGeometry.fitted(width: 8000, height: 2000, longEdge: 4096).height, 1024)
        XCTAssertEqual(DesktopCaptureGeometry.fitted(width: 300, height: 200, longEdge: 800).width, 300)
    }
}
