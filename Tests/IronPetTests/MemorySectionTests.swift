import XCTest
@testable import IronPet
@testable import IronPetCore

/// The Memory section's state: the chip toggle, search, the page stack, Esc, and that pin and forget reach the store and the view.
@MainActor
final class MemorySectionTests: XCTestCase {
    private var store: EntityMemoryStore!
    private var model: MemorySectionModel!

    private var project: ProjectKey {
        ProjectKey(key: "git.example.test/lighthouse", name: "Lighthouse", isRepo: true, workspace: URL(fileURLWithPath: "/tmp/lighthouse"))
    }

    override func setUp() async throws {
        TestMemory.isolate()
        store = EntityMemoryStore(database: APITestSupport.memoryDatabase())
        _ = store.remember("Database migrations are one-way.", scope: .project, project: project, source: "chat:a")
        _ = store.remember("CI size limit is 64 MB.", scope: .project, project: project, source: "screen")
        _ = store.remember("Owns the Lighthouse repository.", scope: .people, person: "Maya Chen", source: "tasks")
        _ = store.remember("Said the booking intent rose.", scope: .people, person: "Maya Cheng", source: "chat:b")
        let lighthouse = try XCTUnwrap(store.entities().first { $0.name == "Lighthouse" })
        let maya = try XCTUnwrap(store.entities().first { $0.name == "Maya Chen" })
        store.link(from: maya.id, to: lighthouse.id, type: "works_on", source: "chat:a")
        let api = MemoryAPI(services: { nil }, pages: { [store] in store! })
        model = MemorySectionModel(api: { api })
        model.reload()
    }

    private func id(_ name: String) throws -> String { try XCTUnwrap(store.entities().first { $0.name == name }).id }

    func testChipAndSearchGiveTheCountAndClickingTheChipAgainReturnsToAll() {
        model.select(.people)
        model.query = "maya"
        model.applyQuery()
        XCTAssertEqual(Set(model.list.rows.map(\.name)), ["Maya Chen", "Maya Cheng"])
        XCTAssertEqual(model.list.countLabel, "2 of 2 people")
        model.select(.people)
        XCTAssertEqual(model.filter, .all)
    }

    func testOpeningALinkGrowsTheTrailAndTheListKeepsItsFilterAndSearch() throws {
        model.select(.projects)
        model.query = "lighthouse"
        model.applyQuery()
        model.open(try id("Lighthouse"))
        model.open(try id("Maya Chen"))
        XCTAssertEqual(model.trail.map(\.title), ["Lighthouse", "Maya Chen"])
        XCTAssertEqual(model.detail?.title, "Maya Chen")
        model.pop(to: 0)
        XCTAssertEqual(model.detail?.title, "Lighthouse")
        model.open(try id("Maya Chen"))
        model.back()
        XCTAssertEqual(model.detail?.title, "Lighthouse")
        model.back()
        XCTAssertFalse(model.nav.isOpen)
        XCTAssertEqual(model.filter, .projects)
        XCTAssertEqual(model.applied, "lighthouse")
    }

    func testEscapeGoesBackThenClearsTheSearchThenDoesNothing() throws {
        model.query = "maya"
        model.applyQuery()
        model.open(try id("Maya Chen"))
        model.escape()
        XCTAssertFalse(model.nav.isOpen)
        XCTAssertEqual(model.applied, "maya", "Esc on a page goes back and keeps the search")
        model.escape()
        XCTAssertEqual(model.query, "")
        XCTAssertEqual(model.applied, "")
        model.escape()
        XCTAssertFalse(model.nav.isOpen)
    }

    func testUpAndDownMoveTheFocusRingAndStopAtTheEnds() {
        let ids = model.list.rows.map(\.id)
        model.moveFocus(1)
        XCTAssertEqual(model.focused, ids.first)
        model.moveFocus(1); model.moveFocus(1); model.moveFocus(1); model.moveFocus(1); model.moveFocus(1)
        XCTAssertEqual(model.focused, ids.last)
        model.moveFocus(-1)
        XCTAssertEqual(model.focused, ids[ids.count - 2])
    }

    func testPinAndForgetUpdateTheStoreAndTheView() throws {
        let lighthouse = try id("Lighthouse")
        model.open(lighthouse)
        let fact = try XCTUnwrap(model.detail?.facts.last)
        model.pin(fact)
        XCTAssertEqual(model.detail?.facts.first?.id, fact.id)
        XCTAssertTrue(model.detail?.facts.first?.pinned ?? false)
        XCTAssertEqual(model.rows.first { $0.id == lighthouse }?.summary, fact.text)
        model.forget(try XCTUnwrap(model.detail?.facts.first))
        XCTAssertEqual(model.detail?.facts.count, 1)
        model.forgetPage(lighthouse)
        XCTAssertNil(model.rows.first { $0.id == lighthouse })
        XCTAssertFalse(model.nav.isOpen, "the forgotten page leaves the trail")
    }

    func testWithNoMemoryTheSectionIsEmptyNotBroken() {
        let none = MemorySectionModel(api: { nil })
        none.reload()
        XCTAssertFalse(none.available)
        XCTAssertTrue(none.rows.isEmpty)
    }

    func testMergingTheBannerPagesMovesTheirFactsAndDropsThemFromTheTrail() throws {
        _ = store.remember("Lives in Berlin", scope: .people, person: "Maya Chen", source: "chat:a")
        let keep = try id("Maya Chen"), other = try id("Maya Cheng")
        model.open(keep)
        let detail = try XCTUnwrap(model.detail)
        XCTAssertEqual(detail.possibleDuplicates.map(\.name), ["Maya Cheng"])
        let message = MemoryDetailMergeMessage.text(into: detail)
        XCTAssertTrue(message.contains("Maya Cheng (1 fact)"), message)
        XCTAssertTrue(message.contains("Maya Chen will have 3 facts"), message)
        XCTAssertTrue(message.contains("cannot be undone"), message)

        XCTAssertNil(model.merge([other], into: keep))

        XCTAssertEqual(model.detail?.facts.count, 3)
        XCTAssertEqual(model.detail?.entity.aliases, ["Maya Cheng"])
        XCTAssertTrue(model.detail?.possibleDuplicates.isEmpty ?? false, "the banner goes")
        XCTAssertNil(model.rows.first { $0.name == "Maya Cheng" }, "the page leaves the browser")
        XCTAssertEqual(model.trail.map(\.title), ["Maya Chen"])
    }

    func testAFailedMergeSaysWhyAndChangesNothing() throws {
        let keep = try id("Maya Chen")
        let reason = model.merge([try id("Lighthouse")], into: keep)
        XCTAssertNotNil(reason)
        XCTAssertEqual(store.entities().count, 4)
    }

    func testEditingAFactReplacesItKeepsEarlierAndRejectsInvalidInput() throws {
        let lighthouse = try id("Lighthouse")
        model.open(lighthouse)
        let original = try XCTUnwrap(model.detail?.facts.first)

        XCTAssertNotNil(model.edit(original, to: "   "))
        XCTAssertNil(model.edit(original, to: "CI size limit is 128 MB."))
        XCTAssertTrue(model.detail?.facts.contains(where: { $0.text == "CI size limit is 128 MB." }) ?? false)
        XCTAssertEqual(model.detail?.earlier.map(\.text), [original.text])
    }

    func testAddingAFactUpdatesDetailAndRejectsDuplicates() throws {
        let lighthouse = try id("Lighthouse")
        model.open(lighthouse)
        let before = model.detail?.facts.count ?? 0

        XCTAssertNil(model.addFact("Uses SQLite with FTS5.", to: lighthouse))
        XCTAssertEqual(model.detail?.facts.count, before + 1)
        XCTAssertTrue(model.detail?.facts.contains(where: { $0.text == "Uses SQLite with FTS5." }) ?? false)
        XCTAssertNotNil(model.addFact("uses sqlite with fts5", to: lighthouse))
        XCTAssertEqual(model.detail?.facts.count, before + 1)
    }

    func testEscapeDoesNotNavigateBackWhileEditing() throws {
        model.open(try id("Lighthouse"))
        model.isEditing = true
        model.escape()
        XCTAssertTrue(model.nav.isOpen, "Esc cancels inline editing instead of leaving the page")
        model.isEditing = false
        model.escape()
        XCTAssertFalse(model.nav.isOpen)
    }

    func testRenamingAPageUpdatesTrailListLinksAndFacts() throws {
        let maya = try id("Maya Chen")
        let lighthouse = try id("Lighthouse")
        _ = store.remember("Maya Chen reviews PRs.", scope: .people, person: "Maya Chen", source: "chat:a")
        model.open(lighthouse)
        model.open(maya)

        XCTAssertNil(model.renamePage(maya, to: "Maya C. Chen"))
        XCTAssertEqual(model.trail.map(\.title), ["Lighthouse", "Maya C. Chen"])
        XCTAssertEqual(model.detail?.title, "Maya C. Chen")
        XCTAssertEqual(model.detail?.entity.aliases, ["Maya Chen"])
        XCTAssertTrue(model.detail?.facts.contains(where: { $0.text == "Maya C. Chen reviews PRs." }) ?? false)
        // Going back to Lighthouse shows the updated name in its Links section.
        model.back()
        let linkedNames = model.detail?.linkGroups.flatMap(\.items).map(\.name) ?? []
        XCTAssertTrue(linkedNames.contains("Maya C. Chen"))
    }

    func testMergeCandidatesListsSameTypePagesIncludingZeroFactMentionsAndExcludesMe() throws {
        _ = store.remember("Playing GTA 6.", scope: .topic, entity: "GTA 6", source: "chat:a")
        _ = store.noteMention(EntityMemoryStore.SeenEntity(name: "Grand Theft Auto VI", type: .topic, aliases: [], identifiers: []), source: "chat:b")
        model.reload()

        let gta = try XCTUnwrap(store.entities().first { $0.name == "GTA 6" })
        let gtaVI = try XCTUnwrap(store.entities().first { $0.name == "Grand Theft Auto VI" })
        let candidates = model.mergeCandidates(for: gta)
        XCTAssertEqual(candidates.map(\.id), [gtaVI.id])

        let me = try XCTUnwrap(store.entities().first { $0.type == .me })
        XCTAssertTrue(model.mergeCandidates(for: me).isEmpty)

        model.open(gta.id)
        XCTAssertNil(model.merge([gtaVI.id], into: gta.id))
        XCTAssertEqual(model.detail?.entity.aliases, ["Grand Theft Auto VI"])
        XCTAssertNil(model.rows.first { $0.id == gtaVI.id })
    }
}
