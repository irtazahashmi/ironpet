import XCTest
@testable import IronPetKit

final class UsageModeTests: XCTestCase {
    private func store() -> UsageModeStore {
        let name = "usage-mode-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return UsageModeStore(defaults: defaults)
    }

    func testAFreshInstallHasNoModeYet() {
        XCTAssertNil(store().startingMode(hasPairedDevice: false))
    }

    func testAPhonePairedBeforeTheChoiceExistedStartsAsARemote() {
        XCTAssertEqual(store().startingMode(hasPairedDevice: true), .remote)
    }

    func testTheSavedChoiceWinsOverAPairedDevice() {
        let store = store()
        store.mode = .standalone
        XCTAssertEqual(store.startingMode(hasPairedDevice: true), .standalone)
    }

    func testTheChoiceSurvivesANewStoreOnTheSameDefaults() {
        let name = "usage-mode-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        UsageModeStore(defaults: defaults).mode = .standalone
        XCTAssertEqual(UsageModeStore(defaults: defaults).mode, .standalone)
    }
}

final class PhoneOnboardingStepsTests: XCTestCase {
    func testThePhoneRunsTheDesktopStepsInOrderWithoutTheScreenStep() {
        XCTAssertEqual(OnboardingStep.phone, [.welcome, .agent, .apps, .voice, .aboutYou, .pet, .ready])
    }

    func testAFlowOverThePhoneStepsWalksThemAndEndsOnReady() {
        var flow = OnboardingFlow(steps: OnboardingStep.phone)
        var seen = [flow.current]
        while !flow.isLast { flow.next(); seen.append(flow.current) }
        XCTAssertEqual(seen, OnboardingStep.phone)
        XCTAssertEqual(flow.summary.map(\.step), [.agent, .apps, .voice, .aboutYou, .pet])
    }
}
