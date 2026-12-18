import XCTest
@testable import IronPet
@testable import IronPetCore

/// S403: the app switches frame saving on only in a dev build. S399: the diagnostic against a real Calendar window.
@MainActor
final class DesktopFrameSaverAppTests: XCTestCase {
    private func folder() throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("saver-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url.appendingPathComponent("frames").path
    }

    func testAReleaseBuildIgnoresTheVariable() throws {
        let path = try folder()
        XCTAssertNil(DesktopAgentController.frameSaver(environment: [DesktopFrameSaver.variable: path], info: ["CFBundleShortVersionString": "1.0"]))
        XCTAssertNil(DesktopAgentController.frameSaver(environment: [DesktopFrameSaver.variable: path], info: ["IronPetDevBuild": false]))
    }

    func testADevBuildSavesTheJPEGItSentAsAPNG() throws {
        let path = try folder()
        let saver = try XCTUnwrap(DesktopAgentController.frameSaver(environment: [DesktopFrameSaver.variable: path], info: ["IronPetDevBuild": true]))
        let size = 8
        guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue), let image = context.makeImage(),
              let jpeg = LiveScreenFeed.encode(image) else { return XCTFail("could not make a test picture") }
        let name = saver.save(picture: DesktopPicture(data: jpeg, mediaType: "image/jpeg", width: size, height: size), facts: nil, screenBlock: "t", task: "task", step: 1)
        let data = try Data(contentsOf: URL(fileURLWithPath: path).appendingPathComponent("\(try XCTUnwrap(name)).png"))
        XCTAssertEqual(Array(data.prefix(4)), [0x89, 0x50, 0x4E, 0x47], "a PNG")
    }

    /// S399: opens Calendar in week view, takes the helper's picture through the live adapters and checks the Calendar region. It needs
    /// Screen Recording and Accessibility, which the test runner does not have, so it runs only where `IRONPET_LIVE_FRAME_TEST=1` is set
    /// (inside a dev build's own test mode on a Mac with those grants) and never on CI.
    func testTheLiveCalendarFrameHasContent() async throws {
        try CISkip.unlessLocal()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["IRONPET_LIVE_FRAME_TEST"] == "1", "needs a Mac with Screen Recording and Accessibility granted: set IRONPET_LIVE_FRAME_TEST=1")
        let ax = LiveDesktopAX()
        try XCTSkipUnless(ax.isTrusted && ax.screenRecordingGranted, "Accessibility and Screen Recording are not granted to this process")
        let feed = LiveScreenFeed()
        var deps = DesktopService.Dependencies(privacy: CapturePrivacy())
        deps.ax = ax
        deps.enabled = { true }
        deps.screenFeed = feed
        let service = DesktopService(deps)
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Calendar.app"))
        try await Task.sleep(nanoseconds: 3_000_000_000)
        let shot = try await service.screenPicture().get()
        print("LIVE FRAME \(shot.log.last ?? "no frame line")")
        let facts = try XCTUnwrap(shot.frame)
        XCTAssertGreaterThan(facts.windowMean ?? 1, DesktopFrameBrightness.blackMean, shot.log.joined(separator: "\n"))
    }
}
