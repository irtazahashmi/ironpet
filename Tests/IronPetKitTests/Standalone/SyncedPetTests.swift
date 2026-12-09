import XCTest
@testable import IronPetKit

/// The phone's side of the shared pet (#793): the record in the log, the sprite and id conversion, and the merge of a pet picked
/// before the pet was shared.
final class SyncedPetTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("synced-pet-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    func testSpritesAndIDsConvert() {
        XCTAssertEqual(SyncedPet.id(forSprite: nil), "ghost")
        XCTAssertEqual(SyncedPet.id(forSprite: "/Applications/IronPet.app/Contents/Resources/pets/Bunny.png"), "bunny")
        XCTAssertEqual(SyncedPet.id(forSprite: "~/.ironpet/pets/red-fox.png"), "ghost", "a sheet the phone lacks shows as Ghost")
        XCTAssertNil(SyncedPet.sprite(forID: "ghost"))
        XCTAssertEqual(SyncedPet.sprite(forID: "cat"), "~/.ironpet/pets/cat.png")
    }

    func testAPickedPetIsTheSharedPetAfterARestart() {
        let database = StandaloneDatabase(directory: directory)
        XCTAssertNil(database.pet)
        database.setPet(SyncedPet(id: "mochi", name: "Moo"))
        XCTAssertEqual(StandaloneDatabase(directory: directory).pet, SyncedPet(id: "mochi", name: "Moo"))
    }

    /// S2: a pet in the log wins over the one stored before, and merging again changes nothing.
    func testAPetInTheLogWinsOverTheStoredOne() {
        let database = StandaloneDatabase(directory: directory)
        database.setPet(SyncedPet(id: "bunny", name: "Bunny"))
        XCTAssertTrue(database.mergeLegacyPet(SyncedPet(id: "ghost", name: "Ghost"), computerSynced: false))
        XCTAssertTrue(database.mergeLegacyPet(SyncedPet(id: "ghost", name: "Ghost"), computerSynced: true))
        XCTAssertEqual(database.pet, SyncedPet(id: "bunny", name: "Bunny"))
    }

    func testTheStoredPetWaitsForAComputerThenBecomesTheSharedOne() {
        let database = StandaloneDatabase(directory: directory)
        let legacy = SyncedPet(id: "hamster", name: "Hammy")
        XCTAssertFalse(database.mergeLegacyPet(legacy, computerSynced: false))
        XCTAssertNil(database.pet)
        XCTAssertTrue(database.mergeLegacyPet(legacy, computerSynced: true))
        XCTAssertEqual(database.pet, legacy)
    }
}
