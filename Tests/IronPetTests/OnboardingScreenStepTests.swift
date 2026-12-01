import XCTest
@testable import IronPet
@testable import IronPetCore

@MainActor
final class OnboardingScreenStepTests: XCTestCase {
    private var config = Config.ScreenCapture()
    private var granted: Set<ScreenPermission> = []
    private var requests: [ScreenPermission] = []
    private var opened: [String] = []
    private var summaries: [String] = []

    override func setUp() {
        super.setUp()
        config = Config.ScreenCapture()
        granted = []
        requests = []
        opened = []
        summaries = []
    }

    private func makeModel() -> ScreenStepModel {
        var deps = ScreenStepModel.Dependencies()
        deps.read = { [unowned self] in config }
        deps.write = { [unowned self] change in change(&config) }
        deps.isGranted = { [unowned self] in granted.contains($0) }
        deps.request = { [unowned self] in requests.append($0) }
        deps.open = { [unowned self] in opened.append($0.absoluteString) }
        let model = ScreenStepModel(dependencies: deps)
        model.onDone = { [unowned self] in summaries.append($0) }
        return model
    }

    // S1
    func testTurningOnOpensAccessibilityAndWaits() {
        let model = makeModel()
        model.choices.remember = true
        model.confirm()
        XCTAssertEqual(opened, [ScreenPermission.accessibility.settingsURL])
        XCTAssertEqual(model.walk?.current, .accessibility)
        XCTAssertFalse(config.enabled, "capture stays off until the permission is granted")
        XCTAssertTrue(summaries.isEmpty)
        model.cancel()
    }

    // S2
    func testGrantingAccessibilityCompletesOrMovesOnToScreenRecording() {
        let plain = makeModel()
        plain.choices.remember = true
        plain.confirm()
        granted = [.accessibility]
        plain.poll()
        XCTAssertTrue(plain.isComplete)
        XCTAssertTrue(config.enabled)
        XCTAssertFalse(config.ocr)
        XCTAssertEqual(summaries, ["On · kept 30 days"])

        config = Config.ScreenCapture()
        granted = []
        opened = []
        summaries = []
        let images = makeModel()
        images.choices.remember = true
        images.choices.readImages = true
        images.confirm()
        granted = [.accessibility]
        images.poll()
        XCTAssertEqual(opened, [ScreenPermission.accessibility.settingsURL, ScreenPermission.screenRecording.settingsURL])
        XCTAssertEqual(images.walk?.current, .screenRecording)
        XCTAssertFalse(config.enabled)
        granted = [.accessibility, .screenRecording]
        images.poll()
        XCTAssertTrue(config.enabled)
        XCTAssertTrue(config.ocr)
        XCTAssertEqual(summaries, ["On · kept 30 days · reads images"])
    }

    // S3
    func testSkippingMakesNoRequestAndLeavesCaptureOff() {
        let model = makeModel()
        model.choices.remember = true
        model.cancel()                   // what Skip does
        XCTAssertTrue(requests.isEmpty)
        XCTAssertTrue(opened.isEmpty)
        XCTAssertFalse(config.enabled)
    }

    func testContinuingWithTheSwitchOffRequestsNothing() {
        let model = makeModel()
        model.confirm()
        XCTAssertTrue(requests.isEmpty)
        XCTAssertEqual(summaries, ["Off"])
        XCTAssertFalse(config.enabled)
    }

    // S4
    func testRetentionAndExcludedAppsAreWrittenToTheConfigSettingsReads() throws {
        let model = makeModel()
        model.setRetention(90)
        model.exclude("com.apple.Notes")
        XCTAssertEqual(config.retentionDays, 90)
        XCTAssertEqual(config.excludedApps, ["com.apple.Notes"])
        let reopened = makeModel()
        XCTAssertEqual(reopened.choices.retentionDays, 90)
        XCTAssertEqual(reopened.choices.excludedApps, ["com.apple.Notes"])
        model.removeExcluded("com.apple.Notes")
        XCTAssertEqual(config.excludedApps, [])
    }
}
