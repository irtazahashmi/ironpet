import XCTest
@testable import IronPetCore

@MainActor
final class MemoryRecallTests: XCTestCase {
    private var database: Database!
    private var store: EntityMemoryStore!
    private var index: MemoryIndex!

    override func setUp() async throws {
        try await super.setUp()
        database = try Database(path: nil, migrations: AppMigrations.all)
        store = EntityMemoryStore(database: database)
        index = store.index
    }

    private func makeCandidate(
        id: String,
        kind: MemoryRecall.ItemKind = .note,
        title: String = "Page",
        text: String = "Some fact",
        at: Date = Date(timeIntervalSince1970: 1_795_000_000),
        entityID: String? = nil,
        claimRef: String? = nil
    ) -> MemoryRecall.Candidate {
        MemoryRecall.Candidate(id: id, kind: kind, title: title, text: text, at: at, entityID: entityID, claimRef: claimRef)
    }

    // MARK: RRF ranking math

    func testRRFMergeUsesK60AndRanksOverlapAboveSingleListItems() {
        let shared = makeCandidate(id: "note:claim:2", text: "Shared fact")
        let ftsOnlyTop = makeCandidate(id: "note:claim:1", text: "FTS top only")
        let entityOnlyTop = makeCandidate(id: "note:claim:3", text: "Entity top only")

        // `shared` is rank 2 in both lists: score = 1/62 + 1/62 = 2/62 (~0.032258)
        // `ftsOnlyTop` is rank 1 in FTS only: score = 1/61 (~0.016393)
        // `entityOnlyTop` is rank 1 in Entity only: score = 1/61 (~0.016393)
        let merged = MemoryRecall.rrfMerge(lists: [
            (.fts, [ftsOnlyTop, shared]),
            (.entity, [entityOnlyTop, shared]),
        ])

        XCTAssertEqual(merged.map(\.candidate.id), ["note:claim:2", "note:claim:1", "note:claim:3"])
        XCTAssertEqual(merged[0].score, 1.0 / 62.0 + 1.0 / 62.0, accuracy: 1e-9)
        XCTAssertEqual(merged[0].channels, [.fts, .entity])
        XCTAssertEqual(merged[1].score, 1.0 / 61.0, accuracy: 1e-9)
        XCTAssertEqual(merged[1].channels, [.fts])
        XCTAssertEqual(merged[2].score, 1.0 / 61.0, accuracy: 1e-9)
        XCTAssertEqual(merged[2].channels, [.entity])
    }

    func testRRFMergeDeterministicTieBreakingAndWithinListDedup() {
        let older = Date(timeIntervalSince1970: 1_700_000_000)
        let newer = Date(timeIntervalSince1970: 1_795_000_000)
        let a = makeCandidate(id: "note:claim:a", text: "Fact A", at: older)
        let b = makeCandidate(id: "note:claim:b", text: "Fact B", at: newer)

        // Same rank (1) in different lists -> equal RRF score -> newer date wins.
        let byDate = MemoryRecall.rrfMerge(lists: [
            (.fts, [a, a]), // duplicate in one list must not double-count
            (.entity, [b]),
        ])
        XCTAssertEqual(byDate.map(\.candidate.id), ["note:claim:b", "note:claim:a"])
        XCTAssertEqual(byDate[1].score, 1.0 / 61.0, accuracy: 1e-9, "duplicate within one list counts only once")

        // Equal score and equal date -> lexical id order breaks ties deterministically.
        let x = makeCandidate(id: "note:claim:10", at: newer)
        let y = makeCandidate(id: "note:claim:20", at: newer)
        let byID = MemoryRecall.rrfMerge(lists: [
            (.entity, [y]),
            (.fts, [x]),
        ])
        XCTAssertEqual(byID.map(\.candidate.id), ["note:claim:10", "note:claim:20"])
    }

    func testRRFMergeKeepsRicherCandidateMetadataAndSupportsUntaggedLists() {
        let ftsHit = makeCandidate(id: "note:claim:7", text: "…[Postgres]…")
        let entityHit = makeCandidate(id: "note:claim:7", text: "Uses Postgres for analytics", entityID: "project:acme", claimRef: "claim_abc123")

        let merged = MemoryRecall.rrfMerge(lists: [[ftsHit], [entityHit]], k: 60)
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].candidate.text, "Uses Postgres for analytics")
        XCTAssertEqual(merged[0].candidate.claimRef, "claim_abc123")
        XCTAssertEqual(merged[0].candidate.entityID, "project:acme")
        XCTAssertEqual(merged[0].score, 2.0 / 61.0, accuracy: 1e-9)
    }

    // MARK: Token estimation & budget packing

    func testEstimateTokensIsDeterministic() {
        XCTAssertEqual(MemoryRecall.estimateTokens(""), 0)
        XCTAssertEqual(MemoryRecall.estimateTokens("   \n\t "), 0)
        XCTAssertEqual(MemoryRecall.estimateTokens("a"), 1)
        XCTAssertEqual(MemoryRecall.estimateTokens("abcd"), 1)
        XCTAssertEqual(MemoryRecall.estimateTokens("abcde"), 2)
        XCTAssertEqual(MemoryRecall.estimateTokens(String(repeating: "x", count: 40)), 10)
    }

    func testPackWithinBudgetStopsBeforeExceedingAndHandlesEdgeCases() {
        let c1 = makeCandidate(id: "1", title: "", text: String(repeating: "a", count: 20)) // 5 tokens
        let c2 = makeCandidate(id: "2", title: "", text: String(repeating: "b", count: 20)) // 5 tokens
        let c3 = makeCandidate(id: "3", title: "", text: String(repeating: "c", count: 20)) // 5 tokens
        let ranked = [
            MemoryRecall.ScoredCandidate(candidate: c1, score: 0.03, channels: [.fts], estimatedTokens: 5),
            MemoryRecall.ScoredCandidate(candidate: c2, score: 0.02, channels: [.fts], estimatedTokens: 5),
            MemoryRecall.ScoredCandidate(candidate: c3, score: 0.01, channels: [.fts], estimatedTokens: 5),
        ]

        let packed = MemoryRecall.packWithinBudget(ranked, tokenBudget: 12)
        XCTAssertEqual(packed.items.map(\.candidate.id), ["1", "2"])
        XCTAssertEqual(packed.usedTokens, 10)
        XCTAssertEqual(packed.tokenBudget, 12)
        XCTAssertEqual(packed.totalCandidates, 3)

        // Zero and negative budgets return empty without crashing.
        let zero = MemoryRecall.packWithinBudget(ranked, tokenBudget: 0)
        XCTAssertTrue(zero.items.isEmpty)
        XCTAssertEqual(zero.usedTokens, 0)
        XCTAssertEqual(zero.tokenBudget, 0)

        let negative = MemoryRecall.packWithinBudget(ranked, tokenBudget: -50)
        XCTAssertTrue(negative.items.isEmpty)
        XCTAssertEqual(negative.usedTokens, 0)
        XCTAssertEqual(negative.tokenBudget, 0)

        // Single oversized item returns empty rather than exceeding budget.
        let oversized = MemoryRecall.packWithinBudget([ranked[0]], tokenBudget: 3)
        XCTAssertTrue(oversized.items.isEmpty)
        XCTAssertEqual(oversized.usedTokens, 0)
        XCTAssertEqual(oversized.totalCandidates, 1)
    }

    // MARK: Entity-overlap recall

    func testEntityOverlapRecallMatchesNameAliasIdentifierAndReturnsClaimsAndLinks() {
        _ = store.noteMention(
            EntityMemoryStore.SeenEntity(
                name: "Ana Silva",
                type: .person,
                aliases: ["Ani"],
                identifiers: ["ana@acme.com"]
            ),
            source: "chat:1"
        )
        _ = store.remember("Leads the billing migration", scope: .people, person: "Ana Silva", source: "chat:1")
        _ = store.remember("Prefers async design reviews", scope: .people, person: "Ana Silva", source: "chat:1")
        _ = store.remember("Deploys every Thursday", scope: .project, entity: "Lighthouse", source: "chat:1")
        _ = store.link(from: EntityMatcher.personID("Ana Silva"), to: "project:lighthouse", type: "works_on", source: "chat:1")

        // Identifier match — query shares no words with the claim texts.
        let byEmail = MemoryRecall.entityOverlapSearch("Check with ana@acme.com", database: database)
        XCTAssertTrue(byEmail.contains { $0.text == "Leads the billing migration" && $0.kind == .note })
        XCTAssertTrue(byEmail.contains { $0.text == "Prefers async design reviews" && $0.kind == .note })
        XCTAssertTrue(byEmail.contains { $0.kind == .link && $0.text.contains("works_on") && $0.text.contains("Lighthouse") })

        // Alias match.
        let byAlias = MemoryRecall.entityOverlapSearch("What is Ani up to?", database: database)
        XCTAssertTrue(byAlias.contains { $0.text == "Leads the billing migration" })

        // First-name match.
        let byFirstName = MemoryRecall.entityOverlapSearch("Ask Ana tomorrow", database: database)
        XCTAssertTrue(byFirstName.contains { $0.text == "Leads the billing migration" })

        // Generic "me" in a question must not spuriously pull the `me` page.
        _ = store.remember("Allergic to peanuts", scope: .me, source: "chat:1")
        let genericQuestion = MemoryRecall.entityOverlapSearch("Tell me about Lighthouse", database: database)
        XCTAssertTrue(genericQuestion.contains { $0.text == "Deploys every Thursday" })
        XCTAssertFalse(genericQuestion.contains { $0.text == "Allergic to peanuts" })
    }

    func testEntityOverlapExcludesForgottenClaims() {
        _ = store.remember("Uses Vim keybindings", scope: .people, person: "Marcus", source: "chat:1")
        _ = store.remember("Lives in Zurich", scope: .people, person: "Marcus", source: "chat:1")
        _ = store.forget("Vim", scope: .people, person: "Marcus", source: "chat:2")

        let hits = MemoryRecall.entityOverlapSearch("Marcus", database: database)
        XCTAssertEqual(hits.filter { $0.kind == .note }.map(\.text), ["Lives in Zurich"])
    }

    // MARK: End-to-end parallel fusion

    func testParallelFTSAndEntityFusionRanksDualChannelClaimHighest() async {
        _ = store.noteMention(
            EntityMemoryStore.SeenEntity(name: "Ana Silva", type: .person, aliases: ["Ani"], identifiers: ["ana@acme.com"]),
            source: "chat:1"
        )
        // Claim 1: on Ana's page AND contains "Postgres" -> matches BOTH FTS and entity-overlap.
        _ = store.remember("Ana recommends Postgres for billing", scope: .people, person: "Ana Silva", source: "chat:1")
        // Claim 2: on Ana's page, does NOT mention "Postgres" -> matches entity-overlap only.
        _ = store.remember("Prefers morning standups", scope: .people, person: "Ana Silva", source: "chat:1")
        // Chat message: mentions "Postgres", not Ana -> matches FTS only.
        let thread = ChatThread(
            id: "t1",
            title: "Database notes",
            workspace: "/w",
            updatedAt: Date(),
            items: [.init(kind: .user("We evaluated Postgres for analytics"), date: Date())],
            agent: "claude"
        )
        index.indexThread(thread)
        index.flush()

        let result = await MemoryRecall.recall(
            query: "Ana Postgres",
            tokenBudget: 500,
            store: store,
            index: index
        )

        XCTAssertFalse(result.items.isEmpty)
        XCTAssertLessThanOrEqual(result.usedTokens, 500)
        // The dual-channel claim should rank first with both `.fts` and `.entity`.
        let top = try! XCTUnwrap(result.items.first)
        XCTAssertEqual(top.candidate.text, "Ana recommends Postgres for billing")
        XCTAssertEqual(top.channels, [.fts, .entity])
        // Entity-only claim (no "Postgres" word) should also be recalled.
        XCTAssertTrue(result.items.contains { $0.candidate.text == "Prefers morning standups" && $0.channels == [.entity] })
    }

    func testRecallSupportsFutureEmbeddingChannelHookAndEmptyQuery() async {
        _ = store.remember("Ships on Fridays", scope: .project, entity: "Lighthouse", source: "chat:1")

        let empty = await MemoryRecall.recall(query: "   ", tokenBudget: 200, store: store, index: index)
        XCTAssertTrue(empty.items.isEmpty)
        XCTAssertEqual(empty.usedTokens, 0)

        let embeddingCandidate = makeCandidate(
            id: "note:semantic:1",
            kind: .note,
            title: "Semantic",
            text: "Release cadence is weekly",
            at: Date()
        )
        let embeddingChannel = MemoryRecall.SearchChannel(channel: .embedding) { _, _ in
            [embeddingCandidate]
        }

        let fused = await MemoryRecall.recall(
            query: "Lighthouse release",
            tokenBudget: 400,
            store: store,
            index: index,
            extraChannels: [embeddingChannel]
        )

        XCTAssertTrue(fused.items.contains { $0.candidate.id == "note:semantic:1" && $0.channels == [.embedding] })
        XCTAssertTrue(fused.items.contains { $0.candidate.text == "Ships on Fridays" })
    }

    func testMemorySearchWithTokenBudgetUsesFusedRecall() {
        _ = store.noteMention(
            EntityMemoryStore.SeenEntity(name: "Ana Silva", type: .person, aliases: ["Ani"], identifiers: ["ana@acme.com"]),
            source: "chat:1"
        )
        _ = store.remember("Leads the billing migration", scope: .people, person: "Ana Silva", source: "chat:1")

        let services = MemoryMCP.Services(store: store, index: index)

        // With tokenBudget: finds Ana's claim via identifier overlap even though the claim lacks "ana@acme.com".
        let fused = MemoryMCP.call("memory_search", ["query": "ana@acme.com", "tokenBudget": 200], services: services)
        switch fused {
        case .failure(let error):
            XCTFail("expected fused search to succeed, got: \(error.message)")
        case .success(let raw):
            let dict = raw as? [String: Any]
            XCTAssertEqual(dict?["tokenBudget"] as? Int, 200)
            let hits = dict?["hits"] as? [[String: Any]] ?? []
            XCTAssertTrue(hits.contains { ($0["snippet"] as? String) == "Leads the billing migration" })
            XCTAssertLessThanOrEqual(dict?["usedTokens"] as? Int ?? 0, 200)
        }

        // Non-positive tokenBudget is rejected cleanly.
        let invalid = MemoryMCP.call("memory_search", ["query": "ana", "tokenBudget": 0], services: services)
        if case .success = invalid {
            XCTFail("expected tokenBudget: 0 to fail")
        }
    }
}
