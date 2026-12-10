import XCTest

/// The attach menu's Take Photo row when camera access is denied. A simulator has no camera, so the launch argument `--fake-camera` stands in for
/// one. Which rows the menu lists for each camera state is a unit test (`CameraTests`).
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

    func testDeniedAccessExplainsSettings() {
        openMenu(["--fake-camera", "denied"])
        let takePhoto = app.buttons["attach-take-photo"]
        XCTAssertTrue(takePhoto.becomesHittable(timeout: 10), "the menu lists Take Photo, which the camera's state answers")
        takePhoto.tap()
        XCTAssertTrue(app.alerts["Camera access is off"].appears(timeout: 10))
        XCTAssertTrue(app.alerts.buttons["Open Settings"].exists)
        shot("camera-denied")
    }
}
