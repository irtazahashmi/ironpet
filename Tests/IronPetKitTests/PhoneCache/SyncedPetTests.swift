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
        let database = PhoneCacheDatabase(directory: directory)
        XCTAssertNil(database.pet)
        database.setPet(SyncedPet(id: "mochi", name: "Moo"))
        XCTAssertEqual(PhoneCacheDatabase(directory: directory).pet, SyncedPet(id: "mochi", name: "Moo"))
    }
}
