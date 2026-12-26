import IronPetKit
import XCTest
@testable import IronPetRemote

/// #1238: the phone's texts use the pet's own name. The resolver picks it, and the standalone model reports the synced record's name.
@MainActor
final class PetDisplayNameTests: XCTestCase {
    private var directory: URL!
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("petname-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suite = "petname-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    func testTheMacsPetWinsOverTheRecordAndTheLastKnownName() {
        XCTAssertEqual(PetDisplayName.resolve(mac: "Mochi", synced: "Pip", lastKnown: "Old", paired: true), "Mochi")
    }

    func testTheRecordComesBeforeTheLastKnownName() {
        XCTAssertEqual(PetDisplayName.resolve(mac: nil, synced: "Pip", lastKnown: "Old", paired: true), "Pip")
    }

    func testTheLastKnownNameShowsBeforeAnyRecord() {
        XCTAssertEqual(PetDisplayName.resolve(mac: nil, synced: nil, lastKnown: "Old", paired: true), "Old")
    }

    func testEmptyNamesAreSkipped() {
        XCTAssertEqual(PetDisplayName.resolve(mac: "", synced: "  ", lastKnown: "Old", paired: true), "Old")
    }

    func testAPairedPhoneWithNoNameSaysYourPetAndAnUnpairedOneSaysGhost() {
        XCTAssertEqual(PetDisplayName.resolve(mac: nil, synced: nil, lastKnown: nil, paired: true), "your pet")
        XCTAssertEqual(PetDisplayName.resolve(mac: nil, synced: nil, lastKnown: nil, paired: false), "Ghost")
    }

    func testAHeaderOrSentenceStartCapitalisesTheFallbackOnly() {
        XCTAssertEqual(PetDisplayName.capitalized("your pet"), "Your pet")
        XCTAssertEqual(PetDisplayName.capitalized("mochi"), "mochi")
    }

    func testTheModelsSayYourPetUntilTheOwnerSetsTheName() {
        XCTAssertEqual(PetDisplayName.sentNotice(PetDisplayName.unnamed), "Sent to your pet. The answer is in the chat on your Mac.")
    }

    /// S4: a rename reaches the screens through `recordedPetName`, which the tabs read when they draw.
    func testTheRecordedNameFollowsARenameOnThePhone() {
        let agent = StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: defaults), directory: directory)
        XCTAssertNil(agent.recordedPetName, "no device logged a pet yet")
        agent.choosePet(id: "mochi", name: "Mochi")
        XCTAssertEqual(agent.recordedPetName, "Mochi")
        agent.choosePet(id: "mochi", name: "Pip")
        XCTAssertEqual(agent.recordedPetName, "Pip")
    }

    /// S4: a rename that a sync brought from the Mac replaces the name after the merge.
    func testTheRecordedNameFollowsARenameFromTheMac() {
        let agent = StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: defaults), directory: directory)
        agent.database.setPet(SyncedPet(id: "mochi", name: "Mochi"))
        agent.mergeLegacyPet()
        XCTAssertEqual(agent.recordedPetName, "Mochi")
        agent.database.setPet(SyncedPet(id: "mochi", name: "Pip"))
        agent.mergeLegacyPet()
        XCTAssertEqual(agent.recordedPetName, "Pip")
    }
}
