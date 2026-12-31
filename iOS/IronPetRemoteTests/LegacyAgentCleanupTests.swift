import IronPetKit
import XCTest
@testable import IronPetRemote

/// S5c and S5d of #1392: the phone offers the server two tools, and the first launch after the update removes what the old agent stored.
@MainActor
final class LegacyAgentCleanupTests: XCTestCase {
    private struct NoCalendar: DeviceCalendarHost {
        func events(from start: Date, to end: Date) async throws -> [CalendarEntry] { [] }
        func addReminder(title: String, due: Date?) async throws {}
    }

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        suiteName = "legacy-agent-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() { defaults.removePersistentDomain(forName: suiteName) }

    func testThePhoneOffersTheCalendarAndRemindersAndNothingElse() async {
        let listing = await PhoneCore.toolHost(calendar: NoCalendar()).listing()
        XCTAssertEqual(listing.compactMap { $0["name"] as? String }, ["calendar_events", "reminder_add"])
    }

    func testTheCleanupRemovesTheAgentKeysOnceAndLeavesThePairing() {
        let device = PairedDevice(endpoint: ServerEndpoint(baseURL: URL(string: "https://mac.local:47380")!), token: "ipt_x", deviceID: "d")
        let store = MemoryCredentialStore(device)
        for key in ["phoneAgent.enabled", "phoneAgent.provider", "standalone.routing", "standalone.onboarding", "standalone.aboutYou"] {
            defaults.set("old", forKey: key)
        }
        defaults.set("ghost", forKey: StandaloneSettings.petKey)
        var removed: [String] = []

        LegacyAgentCleanup.run(defaults: defaults) { removed.append($0) }
        XCTAssertEqual(removed, ["dev.ironpet.remote.agent", "dev.ironpet.remote.composio"])
        for key in ["phoneAgent.enabled", "phoneAgent.provider", "standalone.routing", "standalone.onboarding", "standalone.aboutYou"] {
            XCTAssertNil(defaults.object(forKey: key), key)
        }
        XCTAssertEqual(defaults.string(forKey: StandaloneSettings.petKey), "ghost", "a key the agent did not own stays")
        XCTAssertEqual(AppModel(store: store, resumeDefaults: defaults).phase, .paired(device), "the pairing is untouched")

        defaults.set("again", forKey: "phoneAgent.enabled")
        LegacyAgentCleanup.run(defaults: defaults) { removed.append($0) }
        XCTAssertEqual(removed.count, 2, "the second launch removes nothing")
        XCTAssertEqual(defaults.string(forKey: "phoneAgent.enabled"), "again")
    }
}
