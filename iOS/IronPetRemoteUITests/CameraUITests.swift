import XCTest

/// The attach menu's Take Photo row. A simulator has no camera, so the launch argument `--fake-camera` stands in for one.
final class CameraUITests: XCTestCase {
    var server: MockIronPetServer!
    var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        server = MockIronPetServer()
        try server.start()
        app = XCUIApplication()
    }

    override func tearDown() { server.stop() }

    private func openMenu(_ extra: [String]) {
        app.launchArguments = ["--reset-credentials"] + extra
        app.launch()
        app.enterPairingLink(server.pairingLink)
        app.buttons["pair-button"].tap()
        let tab = app.tabBars.buttons["Chat"]
        XCTAssertTrue(tab.appears(timeout: 20))
        tab.tap()
        let attach = app.buttons["attach-button"]
        XCTAssertTrue(attach.appears(timeout: 20))
        // A tap at the button's centre. A plain `tap()` scrolls to the element first, which fails on some simulators (as on CI).
        attach.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testMenuListsTakePhotoWhenACameraExists() {
        openMenu(["--fake-camera", "available"])
        XCTAssertTrue(app.buttons["attach-photo"].appears(timeout: 10))
        XCTAssertTrue(app.buttons["attach-take-photo"].exists)
        XCTAssertTrue(app.buttons["File"].exists)
        shot("attach-menu-with-take-photo")
    }

    func testDeniedAccessExplainsSettings() {
        openMenu(["--fake-camera", "denied"])
        app.buttons["attach-take-photo"].tap()
        XCTAssertTrue(app.alerts["Camera access is off"].appears(timeout: 10))
        XCTAssertTrue(app.alerts.buttons["Open Settings"].exists)
        shot("camera-denied")
    }

    func testSimulatorWithoutCameraHidesTakePhoto() {
        openMenu([])
        XCTAssertTrue(app.buttons["attach-photo"].appears(timeout: 10))
        XCTAssertTrue(app.buttons["File"].exists)
        XCTAssertFalse(app.buttons["attach-take-photo"].exists)
    }
}
