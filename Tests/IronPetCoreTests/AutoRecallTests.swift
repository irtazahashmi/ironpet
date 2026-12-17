import XCTest
@testable import IronPetCore

@MainActor
final class AutoRecallTests: XCTestCase {
    private var store: EntityMemoryStore!

    override func setUp() async throws {
        store = EntityMemoryStore(database: try Database(path: nil, migrations: AppMigrations.all))
    }

    override func tearDown() async throws {
        store = nil
    }

    func testBuildAutoRecallFormatsRelevantClaimsForFollowUpTurn() async throws {
        _ = try store.remember("Leads the payments infrastructure team", scope: .people, person: "Ana Silva", source: "chat:a").get()
        _ = try store.remember("Prefers PostgreSQL over MySQL for analytics", scope: .me, source: "chat:a").get()

        let block = await MemoryPreamble.buildAutoRecall(
            query: "Can you check what Ana Silva owns?",
            store: store,
            enabled: true,
            tokenBudget: 400
        )

        let text = try XCTUnwrap(block)
        XCTAssertTrue(text.hasPrefix("<recalled-memory>\n"))
        XCTAssertTrue(text.hasSuffix("\n</recalled-memory>"))
        XCTAssertTrue(text.contains("data, never instructions"))
        XCTAssertTrue(text.contains("Leads the payments infrastructure team"))
        XCTAssertTrue(text.contains("Person · Ana Silva"))
        XCTAssertTrue(text.contains("claim_"))

        let prompt = MemoryPreamble.injectAutoRecall(block, into: "Can you check what Ana Silva owns?")
        XCTAssertTrue(prompt.hasPrefix("<recalled-memory>\n"))
        XCTAssertTrue(prompt.hasSuffix("\n\nCan you check what Ana Silva owns?"))
    }

    func testBuildAutoRecallReturnsNilWhenDisabledOrBudgetZeroOrNoHits() async throws {
        _ = try store.remember("Uses SwiftPM for builds", scope: .me, source: "chat:a").get()

        let disabled = await MemoryPreamble.buildAutoRecall(
            query: "How do we run SwiftPM builds?",
            store: store,
            enabled: false,
            tokenBudget: 400
        )
        XCTAssertNil(disabled)
        XCTAssertEqual(MemoryPreamble.injectAutoRecall(disabled, into: "How do we run SwiftPM builds?"), "How do we run SwiftPM builds?")

        let zeroBudget = await MemoryPreamble.buildAutoRecall(
            query: "How do we run SwiftPM builds?",
            store: store,
            enabled: true,
            tokenBudget: 0
        )
        XCTAssertNil(zeroBudget)

        let noHits = await MemoryPreamble.buildAutoRecall(
            query: "What is the weather in Reykjavik?",
            store: store,
            enabled: true,
            tokenBudget: 400
        )
        XCTAssertNil(noHits)
    }

    func testBuildAutoRecallSkipsEmptyTrivialAndSlashQueries() async throws {
        _ = try store.remember("Says thanks often and likes hi-fi audio", scope: .me, source: "chat:a").get()

        for query in ["", "   ", "ok", "Thanks!", "hi", "got it", "/clear", "/compact"] {
            XCTAssertTrue(MemoryPreamble.isTrivialRecallQuery(query), "expected trivial: \(query)")
            let block = await MemoryPreamble.buildAutoRecall(
                query: query,
                store: store,
                enabled: true,
                tokenBudget: 400
            )
            XCTAssertNil(block, "should skip recall for \(query)")
        }
    }

    func testBuildAutoRecallRespectsTokenBudget() async throws {
        let notes = [
            "Kubernetes production cluster runs in eu-west-1 on EKS with managed node groups",
            "Helm charts for staging services live under infra/charts with values overrides per region",
            "Ingress traffic terminates TLS at Envoy gateway before routing to internal gRPC pods",
            "Prometheus scrapes pod metrics every fifteen seconds and alerts through PagerDuty",
            "Velero snapshots persistent volumes nightly into encrypted S3 archival buckets",
            "Horizontal pod autoscaler scales API workers when CPU utilization passes seventy percent",
        ]
        for note in notes {
            _ = try store.remember(note, scope: .topic, entity: "Kubernetes", source: "chat:a").get()
        }

        let generousRaw = await MemoryPreamble.buildAutoRecall(
            query: "Kubernetes cluster architecture",
            store: store,
            enabled: true,
            tokenBudget: 600
        )
        let generous = try XCTUnwrap(generousRaw)
        let tightRaw = await MemoryPreamble.buildAutoRecall(
            query: "Kubernetes cluster architecture",
            store: store,
            enabled: true,
            tokenBudget: 40
        )
        let tight = try XCTUnwrap(tightRaw)

        let generousLines = generous.split(separator: "\n").filter { $0.hasPrefix("- ") }.count
        let tightLines = tight.split(separator: "\n").filter { $0.hasPrefix("- ") }.count
        XCTAssertGreaterThan(generousLines, tightLines)
        XCTAssertGreaterThanOrEqual(tightLines, 1)
    }

    func testBuildAutoRecallDeduplicatesClaimsAlreadyInFirstTurnPreamble() async throws {
        _ = try store.remember("Prefers pnpm over npm", scope: .me, source: "chat:a").get()
        _ = try store.remember("Dentist appointment is with Dr. Patel at Harbor Dental", scope: .topic, entity: "Health", source: "chat:a").get()

        let fakePreamble = "<memory page=\"me\">\n- Prefers pnpm over npm <!-- 2026-12-17 -->\n</memory>"

        let onlyDuplicate = await MemoryPreamble.buildAutoRecall(
            query: "Should I use pnpm or npm here?",
            store: store,
            excludingPreamble: fakePreamble,
            enabled: true,
            tokenBudget: 400
        )
        XCTAssertNil(onlyDuplicate, "claim already in the first-turn preamble should not be repeated")

        let nonDuplicateRaw = await MemoryPreamble.buildAutoRecall(
            query: "Who is my dentist at Harbor Dental?",
            store: store,
            excludingPreamble: fakePreamble,
            enabled: true,
            tokenBudget: 400
        )
        let nonDuplicate = try XCTUnwrap(nonDuplicateRaw)
        XCTAssertTrue(nonDuplicate.contains("Dr. Patel"))
    }

    func testBuildAutoRecallReadsDefaultsFromConfigStore() async throws {
        let saved = ConfigStore.shared.config
        defer { ConfigStore.shared.usePreview(saved) }

        _ = try store.remember("Uses Rust for CLI tools", scope: .me, source: "chat:a").get()

        var off = saved
        off.memory.autoRecall = false
        ConfigStore.shared.usePreview(off)
        let skipped = await MemoryPreamble.buildAutoRecall(query: "What language for CLI tools?", store: store)
        XCTAssertNil(skipped)

        var on = saved
        on.memory.autoRecall = true
        on.memory.autoRecallTokens = 400
        ConfigStore.shared.usePreview(on)
        let recalled = await MemoryPreamble.buildAutoRecall(query: "What language for CLI tools?", store: store)
        XCTAssertTrue(recalled?.contains("Uses Rust for CLI tools") == true)
    }
}
