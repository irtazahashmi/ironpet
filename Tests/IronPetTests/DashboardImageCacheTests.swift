import AppKit
import XCTest
@testable import IronPet

final class DashboardImageCacheTests: XCTestCase {
    private func writePNG(_ url: URL, size: Int) throws {
        let image = NSImage(size: NSSize(width: size, height: size))
        image.lockFocus(); NSColor.red.setFill(); NSRect(x: 0, y: 0, width: size, height: size).fill(); image.unlockFocus()
        let rep = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
    }

    func testAHitDoesNotReadAgainAndAChangedFileLoadsAgain() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.png")
        try writePNG(file, size: 4)
        let past = Date(timeIntervalSinceNow: -100)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: file.path)

        let cache = DashboardImageCache()
        XCTAssertNotNil(cache.image(at: file))
        XCTAssertNotNil(cache.image(at: file))
        XCTAssertEqual(cache.loads, 1)

        try writePNG(file, size: 8)
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        XCTAssertNotNil(cache.image(at: file))
        XCTAssertEqual(cache.loads, 2)
    }

    func testAMissingFileGivesNil() {
        XCTAssertNil(DashboardImageCache().image(at: URL(fileURLWithPath: "/nonexistent/x.png")))
    }
}
