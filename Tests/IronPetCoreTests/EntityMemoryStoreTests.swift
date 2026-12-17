import XCTest
@testable import IronPetCore

/// The entity store: claims are dated and replaceable, forget and undo keep history, and the prompt and the Markdown export read the
/// same valid claims.
@MainActor
final class EntityMemoryStoreTests: XCTestCase {
    private var dir: URL!
    private var store: EntityMemoryStore!
    private var clock = Date(timeIntervalSince1970: 1_795_000_000)
    private var savedExport: URL!
    private var savedLegacy: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-entity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        savedExport = EntityMemoryStore.exportDirectory
        savedLegacy = LegacyMemoryFiles.directory
        EntityMemoryStore.exportDirectory = dir.appendingPathComponent("memory-export")
        LegacyMemoryFiles.directory = dir.appendingPathComponent("memory")
        store = EntityMemoryStore(database: try Database(path: nil, migrations: AppMigrations.all))
        store.now = { [unowned self] in clock }
    }

    override func tearDown() async throws {
        EntityMemoryStore.exportDirectory = savedExport
        LegacyMemoryFiles.directory = savedLegacy
        try? FileManager.default.removeItem(at: dir)
    }

    private var workspace: ProjectKey {
        ProjectKey(key: "github.com/you/demo", name: "demo", isRepo: true, workspace: URL(fileURLWithPath: "/Users/you/code/demo"))
    }

    private func me(_ text: String, source: String = "chat:a") throws -> MemoryNote {
        try store.remember(text, scope: .me, source: source).get()
    }

    func testPagesAndClaimsHaveUniquePrefixedRefs() async throws {
        _ = try me("Leads payments", source: "chat:a")
        _ = try me("Owns auth", source: "chat:a")
        let entities = store.entities()
        let claims = entities.flatMap { store.claims(of: $0.id) }
        XCTAssertFalse(claims.isEmpty)
        XCTAssertTrue(entities.allSatisfy { $0.ref.hasPrefix("page_") && $0.ref.count >= 11 })
        XCTAssertTrue(claims.allSatisfy { $0.ref.hasPrefix("claim_") && $0.ref.count >= 12 })
        XCTAssertEqual(Set(entities.map(\.ref) + claims.map(\.ref)).count, entities.count + claims.count)
    }

    func testTheUsersPageExistsFromTheStart() async {
        XCTAssertEqual(store.entities().first?.id, "me")
        XCTAssertEqual(store.entities().count, 1)
        XCTAssertTrue(store.claims(of: "me").isEmpty)
    }

    func testRememberSavesADatedClaimWithItsSource() async throws {
        _ = try me("Prefers pnpm over npm.")
        let claim = try XCTUnwrap(store.claims(of: "me").first)
        XCTAssertEqual(claim.text, "Prefers pnpm over npm.")
        XCTAssertEqual(claim.date, MemoryNote.day(clock, calendar: .current))
        XCTAssertEqual(claim.sources, ["chat:a"])
        XCTAssertFalse(claim.pinned)
        XCTAssertEqual(store.recentChanges().first?.action, .added)
    }

    func testTheSameFactTwiceIsOneClaimThatMovesToTodayAndGainsASource() async throws {
        _ = try me("Prefers pnpm over npm.", source: "chat:a")
        clock = clock.addingTimeInterval(86_400)
        _ = try me("Prefers pnpm over npm.", source: "chat:b")
        let claims = store.claims(of: "me")
        XCTAssertEqual(claims.count, 1)
        XCTAssertEqual(claims.first?.date, MemoryNote.day(clock, calendar: .current))
        XCTAssertEqual(claims.first?.sources, ["chat:a", "chat:b"])
        XCTAssertEqual(store.recentChanges().count, 1, "the second save is not a change")
    }

    func testSecretsAreRefusedAndNothingIsSaved() async {
        let result = store.remember("AWS key AKIAIOSFODNN7EXAMPLE", scope: .me, source: "chat:a")
        guard case .failure(let failure) = result else { return XCTFail("a key is refused") }
        XCTAssertTrue(failure.message.contains("not saved"))
        XCTAssertTrue(store.claims(of: "me").isEmpty)
    }

    func testAPersonNeedsANameAndAProjectNeedsAFolder() async {
        XCTAssertFalse(store.remember("Likes tea", scope: .people, source: "chat:a").isSuccess)
        XCTAssertFalse(store.remember("Uses Make", scope: .project, source: "chat:a").isSuccess)
    }

    func testPersonIsAStubUntilTheyHaveComeUpTwice() async throws {
        _ = try store.remember("Leads payments", scope: .people, person: "Ana", source: "chat:a").get()
        XCTAssertTrue(try XCTUnwrap(store.page("Ana").successValue).entity.isStub)
        _ = try store.remember("Owns auth", scope: .people, person: "ana", source: "chat:b").get()
        let page = try XCTUnwrap(store.page("Ana").successValue)
        XCTAssertFalse(page.entity.isStub)
        XCTAssertEqual(page.claims.map(\.text), ["Owns auth", "Leads payments"])
    }

    func testProjectNotesStayOnTheProjectPage() async throws {
        _ = try store.remember("Tests run with swift test", scope: .project, project: workspace, source: "chat:a").get()
        XCTAssertEqual(store.claims(of: "project:github.com/you/demo").map(\.text), ["Tests run with swift test"])
        XCTAssertTrue(store.claims(of: "me").isEmpty)
    }

    func testANewerClaimReplacesTheOneItMakesWrongAndKeepsItInHistory() async throws {
        _ = try me("Uses npm")
        _ = try store.replace(["Uses npm"], with: "Uses pnpm", scope: .me, source: "chat:b").get()
        XCTAssertEqual(store.claims(of: "me").map(\.text), ["Uses pnpm"])
        XCTAssertEqual(store.history(of: "me").map(\.text), ["Uses npm"])
        XCTAssertEqual(store.recentChanges().first?.action, .replaced)
    }

    func testReplacingWithAFactAlreadyOnThePageStillRetiresTheOldOne() async throws {
        _ = try me("Uses npm")
        _ = try me("Uses pnpm")
        _ = try store.replace(["Uses npm"], with: "Uses pnpm", scope: .me, source: "chat:b").get()
        XCTAssertEqual(store.claims(of: "me").map(\.text), ["Uses pnpm"], "the contradicted fact must not stay valid")
        XCTAssertEqual(store.history(of: "me").map(\.text), ["Uses npm"])
        let forgot = try XCTUnwrap(store.recentChanges().first)
        XCTAssertEqual(forgot.action, .forgot)
        try store.undo(forgot).get()
        XCTAssertEqual(Set(store.claims(of: "me").map(\.text)), ["Uses npm", "Uses pnpm"])
    }

    func testARefusedReplaceLeavesNoMentionOrClaimBehind() async throws {
        let old = (0..<6).map { "Old fact \($0)" }
        for text in old { _ = try store.remember(text, scope: .people, person: "Ana", source: "chat:a").get() }
        let mentions = store.entities().first { $0.id == "person:ana" }?.mentions
        XCTAssertFalse(store.replace(old, with: "New", scope: .people, person: "Ana", source: "chat:c").isSuccess)
        XCTAssertEqual(store.entities().first { $0.id == "person:ana" }?.mentions, mentions, "a refused write does not count as a mention")
        XCTAssertEqual(store.claims(of: "person:ana").count, 6)
    }

    func testUndoOfAReplaceBringsTheOldClaimBack() async throws {
        _ = try me("Uses npm")
        _ = try store.replace(["Uses npm"], with: "Uses pnpm", scope: .me, source: "chat:b").get()
        let change = try XCTUnwrap(store.recentChanges().first)
        try store.undo(change).get()
        XCTAssertEqual(store.claims(of: "me").map(\.text), ["Uses npm"])
        XCTAssertEqual(store.history(of: "me").map(\.text), ["Uses pnpm"], "the undone claim stays in history, as an undone add does")
        XCTAssertTrue(store.recentChanges().first?.undone == true)
    }

    func testUndoOfAnAddRemovesTheClaim() async throws {
        _ = try me("Works in Helsinki")
        try store.undo(try XCTUnwrap(store.recentChanges().first)).get()
        XCTAssertTrue(store.claims(of: "me").isEmpty)
        XCTAssertEqual(store.history(of: "me").map(\.text), ["Works in Helsinki"])
    }

    func testForgetMovesTheMatchesToHistoryAndUndoBringsThemBack() async throws {
        _ = try me("Prefers pnpm over npm")
        _ = try me("Works in Helsinki")
        let removed = try store.forget("pnpm", scope: nil, person: nil, project: nil, source: "chat:c").get()
        XCTAssertEqual(removed.map(\.note.text), ["Prefers pnpm over npm"])
        XCTAssertEqual(store.claims(of: "me").map(\.text), ["Works in Helsinki"])
        try store.undo(try XCTUnwrap(store.recentChanges().first)).get()
        XCTAssertEqual(store.claims(of: "me").count, 2)
    }

    func testForgetRefusesWhenNothingMatches() async throws {
        _ = try me("Works in Helsinki")
        XCTAssertFalse(store.forget("pnpm", scope: nil, person: nil, project: nil, source: "chat:c").isSuccess)
        XCTAssertEqual(store.claims(of: "me").count, 1)
    }

    func testForgetRefusesMoreThanFiveAndRemovesNothing() async throws {
        for n in 0..<6 { _ = try me("Fact \(n) about the same thing") }
        XCTAssertFalse(store.forget("fact", scope: nil, person: nil, project: nil, source: "chat:c").isSuccess)
        XCTAssertEqual(store.claims(of: "me").count, 6)
    }

    func testReplaceRefusesMoreThanFiveAndSavesNothing() async throws {
        let old = (0..<6).map { "Old fact \($0)" }
        for text in old { _ = try me(text) }
        XCTAssertFalse(store.replace(old, with: "New", scope: .me, source: "chat:c").isSuccess)
        XCTAssertEqual(store.claims(of: "me").count, 6)
    }

    func testAPinnedClaimIsNotReplacedAndTheNewOneSitsBesideIt() async throws {
        _ = try me("Uses npm")
        let claim = try XCTUnwrap(store.claims(of: "me").first)
        XCTAssertTrue(store.setPinned(claim.id, true))
        _ = try store.replace(["Uses npm"], with: "Uses pnpm", scope: .me, source: "chat:b").get()
        XCTAssertEqual(Set(store.claims(of: "me").map(\.text)), ["Uses npm", "Uses pnpm"])
        XCTAssertTrue(store.claims(of: "me").first { $0.text == "Uses npm" }?.pinned == true)
    }

    func testRecallIsNewestFirstAndSaysWhatWasLeftOut() async throws {
        _ = try me("First fact")
        clock = clock.addingTimeInterval(3_600)
        _ = try me("Second fact")
        let all = store.recall(.me, project: nil, bytes: 10_000, naming: "")
        XCTAssertEqual(all.components(separatedBy: "\n").first.map { $0.contains("Second fact") }, true)
        let none = store.recall(.me, project: nil, bytes: 1, naming: "")
        XCTAssertEqual(none, "(2 older notes not shown; use memory_search to find them.)")
    }

    func testPeopleNamedInTheMessageComeFirst() async throws {
        _ = try store.remember("Leads payments", scope: .people, person: "Ana", source: "chat:a").get()
        _ = try store.remember("Reviews PRs", scope: .people, person: "Bo", source: "chat:a").get()
        _ = try store.remember("Reviews PRs", scope: .people, person: "Bo", source: "chat:a").get()
        let text = store.recall(.people, project: nil, bytes: 10_000, naming: "Draft a note to Ana")
        XCTAssertTrue(text.contains("## Ana\n- Leads payments"))
    }

    func testForgetEverythingKeepsTheUsersPageAndEmptiesTheRest() async throws {
        _ = try me("Uses zsh")
        _ = try store.remember("Leads payments", scope: .people, person: "Ana", source: "chat:a").get()
        store.forgetEverything()
        XCTAssertTrue(store.claims(of: "me").isEmpty)
        XCTAssertEqual(store.entities().map(\.id), ["me"])
        XCTAssertTrue(store.recentChanges().isEmpty)
    }

    func testForgetEverythingDeletesTheOldNotesAndTheMarkdownCopies() async throws {
        let legacy = LegacyMemoryFiles.directory
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try "- Leads payments".write(to: legacy.appendingPathComponent("people.md"), atomically: true, encoding: .utf8)
        _ = try me("Uses zsh")
        let folder = try store.exportMarkdown().get()
        store.forgetEverything()
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testReindexRebuildsTheSearchDocumentsFromTheClaims() async throws {
        _ = try me("Prefers pnpm over npm")
        XCTAssertEqual(store.index.search("pnpm", kinds: [.note]).count, 1)
        store.index.clearClaims()
        XCTAssertTrue(store.index.search("pnpm", kinds: [.note]).isEmpty)
        store.reindex()
        XCTAssertEqual(store.index.search("pnpm", kinds: [.note]).count, 1)
    }

    func testLinksAreRefusedForAnUnknownName() async {
        XCTAssertFalse(store.links("Nobody", type: nil).isSuccess)
    }

    func testExportWritesEachPageAsMarkdown() async throws {
        _ = try me("Prefers pnpm over npm")
        _ = try store.remember("Leads payments", scope: .people, person: "Ana", source: "chat:a").get()
        _ = try store.remember("Tests run with swift test", scope: .project, project: workspace, source: "chat:a").get()
        let folder = try store.exportMarkdown().get()
        XCTAssertEqual(folder, EntityMemoryStore.exportDirectory)
        let me = try String(contentsOf: folder.appendingPathComponent("me.md"), encoding: .utf8)
        XCTAssertTrue(me.hasPrefix("# About me\n\n- Prefers pnpm over npm <!--"))
        let people = try String(contentsOf: folder.appendingPathComponent("people.md"), encoding: .utf8)
        XCTAssertTrue(people.contains("## Ana\n\n- Leads payments"))
        let projects = try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("projects").path)
        XCTAssertEqual(projects.count, 1)
        XCTAssertTrue(projects.first?.hasPrefix("demo-") == true)
    }

    func testExportNoLongerHoldsANoteThatWasForgotten() async throws {
        _ = try store.remember("Leads payments", scope: .people, person: "Ana", source: "chat:a").get()
        _ = try store.remember("Tests run with swift test", scope: .project, project: workspace, source: "chat:a").get()
        _ = try store.exportMarkdown().get()
        _ = try store.forget("payments", scope: .people, person: nil, project: nil, source: "chat:c").get()
        _ = try store.forget("swift test", scope: .project, person: nil, project: workspace, source: "chat:c").get()
        let folder = try store.exportMarkdown().get()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("people.md").path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("projects").path), [])
    }

    // MARK: Near-duplicate notes

    private func orca(_ text: String, source: String) -> Result<MemoryNote, MemoryError> {
        store.remember(text, scope: .tool, entity: "Orca", source: source)
    }

    func testRestatedNotesRefreshTheOneOnThePage() async throws {
        _ = try orca(NearDuplicateTests.bloated, source: "chat:one").get()
        clock = clock.addingTimeInterval(86_400 * 3)
        for (index, text) in NearDuplicateTests.restatements.enumerated() {
            clock = clock.addingTimeInterval(60)
            _ = try orca(text, source: "chat:r\(index)").get()
        }
        let claims = store.claims(of: "tool:orca")
        XCTAssertEqual(claims.count, 1)
        XCTAssertEqual(claims.first?.text, NearDuplicateTests.bloated, "the earlier wording stays")
        XCTAssertEqual(claims.first?.date, MemoryNote.day(clock, calendar: .current))
        XCTAssertEqual(Set(claims.first?.sources ?? []), ["chat:one", "chat:r0", "chat:r1", "chat:r2"])
        XCTAssertTrue(store.history(of: "tool:orca").isEmpty)
    }

    func testADifferentFactAboutTheSameSubjectIsAdded() async throws {
        _ = try orca(NearDuplicateTests.bloated, source: "chat:one").get()
        _ = try orca(NearDuplicateTests.branches, source: "chat:two").get()
        XCTAssertEqual(Set(store.claims(of: "tool:orca").map(\.text)), [NearDuplicateTests.bloated, NearDuplicateTests.branches])
        _ = try store.remember(NearDuplicateTests.jiraA, scope: .tool, entity: "Jira", source: "chat:a").get()
        _ = try store.remember("Keeps Jira estimates in story points and sets them before a ticket moves to In Progress.", scope: .tool, entity: "Jira", source: "chat:b").get()
        XCTAssertEqual(store.claims(of: "tool:jira").count, 2)
    }

    func testAnExactRepeatStillRefreshesTheNote() async throws {
        _ = try orca(NearDuplicateTests.bloated, source: "chat:one").get()
        clock = clock.addingTimeInterval(86_400 * 2)
        _ = try orca(NearDuplicateTests.bloated, source: "chat:two").get()
        let claims = store.claims(of: "tool:orca")
        XCTAssertEqual(claims.count, 1)
        XCTAssertEqual(claims.first?.date, MemoryNote.day(clock, calendar: .current))
        XCTAssertEqual(claims.first?.sources, ["chat:one", "chat:two"])
    }

    func testAPinnedNoteIsNeverRefreshedByARestatement() async throws {
        _ = try orca(NearDuplicateTests.bloated, source: "chat:one").get()
        let pinned = try XCTUnwrap(store.claims(of: "tool:orca").first)
        _ = store.setPinned(pinned.id, true)
        _ = try orca(NearDuplicateTests.restatements[0], source: "chat:two").get()
        let claims = store.claims(of: "tool:orca")
        XCTAssertEqual(claims.count, 2)
        XCTAssertEqual(claims.first { $0.id == pinned.id }?.sources, ["chat:one"])
    }

    func testARestatementThatReplacesANoteStillReplacesIt() async throws {
        _ = try orca(NearDuplicateTests.bloated, source: "chat:one").get()
        _ = try store.replace([NearDuplicateTests.bloated], with: NearDuplicateTests.restatements[0], scope: .tool, entity: "Orca", source: "chat:two").get()
        XCTAssertEqual(store.claims(of: "tool:orca").map(\.text), [NearDuplicateTests.restatements[0]])
    }

    // MARK: Editing and adding facts

    func testEditClaimReplacesTextKeepsHistoryPreservesPinAndUpdatesIndex() async throws {
        _ = try store.remember("Preprocessing moves from 5.4 nano to 5.6 Luna.", scope: .project, project: workspace, source: "meeting:m1").get()
        let entityID = "project:github.com/you/demo"
        let original = try XCTUnwrap(store.claims(of: entityID).first)
        _ = store.setPinned(original.id, true)
        clock = clock.addingTimeInterval(86_400)

        let edited = try store.editClaim(original.id, to: "Preprocessing moves from 5.4 nano to 5.6 Luna as a drop-in.").get()

        XCTAssertNotEqual(edited.id, original.id)
        XCTAssertNotEqual(edited.ref, original.ref)
        XCTAssertEqual(edited.text, "Preprocessing moves from 5.4 nano to 5.6 Luna as a drop-in.")
        XCTAssertTrue(edited.pinned, "editing a pinned fact keeps it pinned")
        XCTAssertEqual(edited.sources, ["meeting:m1", MemoryNote.userSource])
        XCTAssertEqual(store.claims(of: entityID).map(\.text), [edited.text])
        XCTAssertEqual(store.history(of: entityID).map(\.text), [original.text])
        let change = try XCTUnwrap(store.recentChanges().first)
        XCTAssertEqual(change.action, .replaced)
        XCTAssertEqual(change.source, MemoryNote.userSource)
        XCTAssertEqual(change.previous, String(original.id))
        XCTAssertFalse(store.index.search("drop-in").isEmpty)
    }

    func testEditClaimAllowsTypoFixesWithoutNearDuplicateSuppression() async throws {
        _ = try me("Prefers pnpm over npm for all projects.")
        let original = try XCTUnwrap(store.claims(of: "me").first)
        let edited = try store.editClaim(original.id, to: "Prefers pnpm over npm for every project.").get()
        XCTAssertEqual(edited.text, "Prefers pnpm over npm for every project.")
        XCTAssertEqual(store.claims(of: "me").map(\.text), [edited.text])
        XCTAssertEqual(store.history(of: "me").map(\.text), [original.text])
    }

    func testEditClaimNoOpWhenUnchanged() async throws {
        _ = try me("Uses Swift.")
        let original = try XCTUnwrap(store.claims(of: "me").first)
        let same = try store.editClaim(original.id, to: "  Uses Swift.  ").get()
        XCTAssertEqual(same.id, original.id)
        XCTAssertTrue(store.history(of: "me").isEmpty)
        XCTAssertEqual(store.recentChanges().count, 1)
    }

    func testEditClaimRejectsInvalidInputDuplicatesAndMissingClaim() async throws {
        _ = try me("Uses Swift.")
        _ = try me("Uses macOS.")
        let first = try XCTUnwrap(store.claims(of: "me").first { $0.text == "Uses Swift." })

        XCTAssertFalse(store.editClaim(first.id, to: "   ").isSuccess)
        XCTAssertFalse(store.editClaim(first.id, to: "AWS key AKIAIOSFODNN7EXAMPLE").isSuccess)
        XCTAssertFalse(store.editClaim(first.id, to: "uses macos").isSuccess)
        XCTAssertFalse(store.editClaim(999_999, to: "Valid text").isSuccess)
        XCTAssertEqual(store.claims(of: "me").count, 2)
    }

    func testAddClaimAddsFactLogsChangeIndexesAndRejectsInvalidOrDuplicate() async throws {
        _ = try store.remember("Tests run with swift test.", scope: .project, project: workspace, source: "chat:a").get()
        let entityID = "project:github.com/you/demo"

        let added = try store.addClaim("Uses Swift 5 language mode.", to: entityID).get()
        XCTAssertEqual(added.text, "Uses Swift 5 language mode.")
        XCTAssertEqual(added.sources, [MemoryNote.userSource])
        XCTAssertFalse(added.pinned)
        XCTAssertEqual(store.claims(of: entityID).count, 2)
        XCTAssertEqual(store.recentChanges().first?.action, .added)
        XCTAssertFalse(store.index.search("language mode").isEmpty)

        XCTAssertFalse(store.addClaim("uses swift 5 language mode", to: entityID).isSuccess)
        XCTAssertFalse(store.addClaim("   ", to: entityID).isSuccess)
        XCTAssertFalse(store.addClaim("AWS key AKIAIOSFODNN7EXAMPLE", to: entityID).isSuccess)
        XCTAssertFalse(store.addClaim("Valid fact", to: "nonexistent-page").isSuccess)
    }

    func testRenamePageKeepsOldNameAsAliasRewritesWholeWordMentionsAndRetitlesIndex() async throws {
        _ = try store.remember("amirilovic regularly opens PRs on ironpet.", scope: .people, person: "amirilovic", source: "chat:a").get()
        _ = try store.remember("Works on macOS packaging (not amirilovic2).", scope: .people, person: "amirilovic", source: "chat:b").get()
        let person = try XCTUnwrap(store.entities().first { $0.name == "amirilovic" })
        let first = try XCTUnwrap(store.claims(of: person.id).first { $0.text.contains("regularly") })
        _ = store.setPinned(first.id, true)
        clock = clock.addingTimeInterval(86_400)

        let renamed = try store.renamePage(person.id, to: "Amir Ilovic").get()

        XCTAssertEqual(renamed.name, "Amir Ilovic")
        XCTAssertEqual(renamed.aliases, ["amirilovic"])
        let facts = store.claims(of: person.id)
        XCTAssertEqual(facts.count, 2)
        let rewritten = try XCTUnwrap(facts.first { $0.text.contains("regularly") })
        XCTAssertEqual(rewritten.text, "Amir Ilovic regularly opens PRs on ironpet.")
        XCTAssertTrue(rewritten.pinned, "rewritten pinned fact stays pinned")
        XCTAssertEqual(rewritten.sources, ["chat:a", MemoryNote.userSource])
        XCTAssertTrue(facts.contains(where: { $0.text == "Works on macOS packaging (not amirilovic2)." }), "partial word is untouched")
        XCTAssertEqual(store.history(of: person.id).map(\.text), ["amirilovic regularly opens PRs on ironpet."])
        // Future mentions of the old name resolve to the renamed page via its alias.
        let resolved = try store.page("amirilovic").get()
        XCTAssertEqual(resolved.entity.id, person.id)
        XCTAssertEqual(resolved.entity.name, "Amir Ilovic")
        XCTAssertFalse(store.index.search("Amir Ilovic").isEmpty)
    }

    func testRenamePageRejectsCollisionsAndInvalidNames() async throws {
        _ = try store.remember("Owns auth.", scope: .people, person: "Ana", source: "chat:a").get()
        _ = try store.remember("Owns billing.", scope: .people, person: "Ben", source: "chat:a").get()
        let ana = try XCTUnwrap(store.entities().first { $0.name == "Ana" })

        XCTAssertEqual(try store.renamePage("me", to: "Someone").get().name, "Someone", "renaming me sets the user's name")
        XCTAssertFalse(store.renamePage(ana.id, to: "Ben").isSuccess)
        XCTAssertFalse(store.renamePage(ana.id, to: "   ").isSuccess)
        XCTAssertFalse(store.renamePage(ana.id, to: "AWS key AKIAIOSFODNN7EXAMPLE").isSuccess)
        XCTAssertFalse(store.renamePage("missing", to: "New Name").isSuccess)
    }

    // MARK: Occurred dates and late-arrival guard

    func testOccurredDatesAreStoredRetrievedAndPreservedAcrossEditAndRename() async throws {
        _ = try store.replace([], with: "Ana visited Lisbon for the offsite.", scope: .people, person: "Ana", source: "chat:a",
                              occurredStart: "2026-10-01", occurredEnd: "2026-10-05").get()
        let claim = try XCTUnwrap(store.claims(of: EntityMatcher.personID("Ana")).first)
        XCTAssertEqual(claim.occurredStart, "2026-10-01")
        XCTAssertEqual(claim.occurredEnd, "2026-10-05")
        XCTAssertEqual(claim.date, MemoryNote.day(clock, calendar: .current))

        let edited = try store.editClaim(claim.id, to: "Ana visited Lisbon for the engineering offsite.").get()
        XCTAssertEqual(edited.occurredStart, "2026-10-01")
        XCTAssertEqual(edited.occurredEnd, "2026-10-05")

        _ = try store.renamePage(EntityMatcher.personID("Ana"), to: "Ana Silva").get()
        let renamed = try XCTUnwrap(store.claims(of: EntityMatcher.personID("Ana")).first)
        XCTAssertEqual(renamed.occurredStart, "2026-10-01")
        XCTAssertEqual(renamed.occurredEnd, "2026-10-05")
    }

    func testOccurredDatesDefaultToNilAndDropMalformedOrReversedEnd() async throws {
        _ = try me("Prefers dark mode.")
        let plain = try XCTUnwrap(store.claims(of: "me").first)
        XCTAssertNil(plain.occurredStart)
        XCTAssertNil(plain.occurredEnd)

        // Backwards compatibility: JSON encoded before occurredStart/occurredEnd existed still decodes.
        let legacyJSON = #"{"id":1,"ref":"claim_aaaaaa","entity":"me","text":"Old","date":"2026-11-01","sources":["chat:a"],"pinned":false,"work":false}"#
        let decoded = try JSONDecoder().decode(MemoryClaim.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decoded.occurredStart)
        XCTAssertNil(decoded.occurredEnd)

        _ = try store.replace([], with: "Attended conference.", scope: .me, source: "chat:b",
                              occurredStart: "2026-10-10", occurredEnd: "2026-10-05").get()
        let reversed = try XCTUnwrap(store.claims(of: "me").first { $0.text == "Attended conference." })
        XCTAssertEqual(reversed.occurredStart, "2026-10-10")
        XCTAssertNil(reversed.occurredEnd, "an occurred_end before occurred_start is dropped")
    }

    func testLateArrivalGuardKeepsNewerClaimActiveAndRecordsOlderFactInHistory() async throws {
        let day10 = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 10, hour: 12)))
        let day15 = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 15, hour: 12)))
        let day18 = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 18, hour: 12)))

        clock = day15
        _ = try store.replace([], with: "Ana leads billing.", scope: .people, person: "Ana", source: "chat:new", statedAt: day15).get()
        let newer = try XCTUnwrap(store.claims(of: EntityMatcher.personID("Ana")).first)
        XCTAssertEqual(newer.date, "2026-11-15")

        // On day 18, a late-processed meeting from day 10 tries to replace the day-15 claim.
        clock = day18
        _ = try store.replace([newer.ref], with: "Ana leads payments.", scope: .people, person: "Ana", source: "meeting:2026-11-10-1000",
                              reason: "Meeting says payments", occurredStart: "2026-11-10", statedAt: day10).get()

        let active = store.claims(of: EntityMatcher.personID("Ana"))
        XCTAssertEqual(active.map(\.text), ["Ana leads billing."], "the newer claim must remain active")
        XCTAssertEqual(active.first?.date, "2026-11-15")

        let history = store.history(of: EntityMatcher.personID("Ana"))
        XCTAssertEqual(history.map(\.text), ["Ana leads payments."], "the older fact is kept as historical state")
        XCTAssertEqual(history.first?.date, "2026-11-10")
        XCTAssertEqual(history.first?.occurredStart, "2026-11-10")
        XCTAssertNotNil(history.first?.invalidAt)
    }

    func testSameDayReplaceStillReplacesAndOlderDuplicateDoesNotMoveDateBackwards() async throws {
        let day10 = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 10, hour: 12)))
        let day15 = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 15, hour: 12)))

        clock = day15
        _ = try store.replace([], with: "Uses npm.", scope: .me, source: "chat:a", statedAt: day15).get()
        let first = try XCTUnwrap(store.claims(of: "me").first)

        // Same-day correction replaces normally.
        _ = try store.replace([first.ref], with: "Uses pnpm.", scope: .me, source: "chat:b", statedAt: day15).get()
        XCTAssertEqual(store.claims(of: "me").map(\.text), ["Uses pnpm."])

        // Re-seeing the same fact from an older text keeps the newer stated date.
        _ = try store.replace([], with: "Uses pnpm.", scope: .me, source: "chat:old", statedAt: day10).get()
        let kept = try XCTUnwrap(store.claims(of: "me").first)
        XCTAssertEqual(kept.date, "2026-11-15", "stated date must not move backwards")
        XCTAssertEqual(kept.sources, ["chat:b", "chat:old"])
    }
}

private extension Result {
    var isSuccess: Bool { if case .success = self { return true } else { return false } }
    var successValue: Success? { if case .success(let value) = self { return value } else { return nil } }
}
