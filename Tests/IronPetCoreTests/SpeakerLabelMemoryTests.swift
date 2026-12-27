import XCTest
@testable import IronPetCore
import IronPetKit

/// Labeling or renaming a speaker in a meeting ensures their `person` page in Memory and re-queues `summary.md`
/// for reflection when `memory.learnFromMeetings` is on.
@MainActor
final class SpeakerLabelMemoryTests: XCTestCase {
    private var dir: URL!
    private var meetingsRoot: URL!
    private var library: MeetingLibrary!
    private var index: MemoryIndex!
    private var store: EntityMemoryStore!
    private var reflector: MemoryReflector!
    private var config = Config.Memory()
    private var prompts: [String] = []
    private var answers: [Result<String, MemoryReflector.RunError>] = []
    private var clock = Date(timeIntervalSince1970: 1_795_000_000)

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-speaker-mem-\(UUID().uuidString)")
        meetingsRoot = dir.appendingPathComponent("meetings")
        try FileManager.default.createDirectory(at: meetingsRoot, withIntermediateDirectories: true)
        library = MeetingLibrary(root: meetingsRoot)
        index = MemoryIndex(database: try Database(path: nil, migrations: AppMigrations.all))
        store = EntityMemoryStore(database: index.database, index: index)
        store.now = { [unowned self] in clock }
        config = Config.Memory()
        prompts = []
        answers = []
        reflector = MemoryReflector(store: store, index: index) { [unowned self] prompt, _ in
            prompts.append(prompt)
            return answers.isEmpty ? .success(#"{"notes":[],"links":[]}"#) : answers.removeFirst()
        }
        reflector.config = { [unowned self] in config }
        reflector.now = { [unowned self] in clock }
        reflector.recentThreads = { [] }
        reflector.digestAgent = { "claude" }
        reflector.petName = { "Ghost" }
        library.onSpeakerNamed = { [unowned self] name, folder in
            reflector.speakerNamed(name, in: folder, agent: "claude")
        }
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeMeeting(id: String = "2026-12-01-1000", transcript: String, summary: String? = nil) async throws -> URL {
        let folder = meetingsRoot.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try transcript.write(to: folder.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
        if let summary {
            try summary.write(to: folder.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
        }
        await library.reloaded()
        return folder
    }

    private func runDigest() async {
        reflector.digest()
        for _ in 0..<200 where reflector.running != nil || !reflector.queue.isEmpty {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func testAcceptSpeakerCreatesPersonPageWithMeetingSourceAndQueuesReflection() async throws {
        let folder = try await makeMeeting(
            id: "2026-12-01-1000",
            transcript: "# Meeting\n[10:00:00] Speaker 1: I am leading the Q4 payments migration.\n",
            summary: "## Summary\nSpeaker 1 is leading the Q4 payments migration.\n"
        )

        var named: [(String, URL)] = []
        library.onSpeakerNamed = { [unowned self] name, url in
            named.append((name, url))
            reflector.speakerNamed(name, in: url, agent: "claude")
        }

        try await library.acceptSpeaker("2026-12-01-1000", label: "Speaker 1", name: "Elena Vance")

        XCTAssertEqual(named.count, 1)
        XCTAssertEqual(named[0].0, "Elena Vance")
        XCTAssertEqual(named[0].1.standardizedFileURL.path, folder.standardizedFileURL.path)

        let elenaID = EntityMatcher.personID("Elena Vance")
        let page = try XCTUnwrap(store.entities().first { $0.id == elenaID })
        XCTAssertEqual(page.type, .person)
        XCTAssertEqual(page.name, "Elena Vance")
        XCTAssertEqual(page.sources, ["meeting:2026-12-01-1000"])
        XCTAssertEqual(page.mentions, 1)

        answers = [.success(#"{"notes":[{"scope":"people","person":"Elena Vance","text":"Leads the Q4 payments migration.","replaces":[]}],"links":[]}"#)]
        await runDigest()

        XCTAssertEqual(prompts.count, 1)
        XCTAssertTrue(prompts[0].contains("Elena Vance is leading the Q4 payments migration."))
        XCTAssertEqual(store.claims(of: elenaID).map(\.text), ["Leads the Q4 payments migration."])
    }

    func testAcceptSpeakerMatchesExistingPersonOrAliasWithoutDuplicating() async throws {
        // Seed an existing person page with an alias.
        _ = store.noteMention(EntityMemoryStore.SeenEntity(name: "Jonas Ruskanen", type: .person, aliases: ["Jonas"]),
                              source: "chat:initial")
        let existingID = EntityMatcher.personID("Jonas Ruskanen")
        XCTAssertEqual(store.entities().filter { $0.type == .person }.count, 1)

        _ = try await makeMeeting(
            id: "2026-12-02-1100",
            transcript: "# Meeting\n[11:00:00] Speaker 1: Let's ship the SDK.\n",
            summary: "## Summary\nSpeaker 1 wants to ship the SDK.\n"
        )

        // Naming with the alias reuses the existing page rather than creating a second person page.
        try await library.acceptSpeaker("2026-12-02-1100", label: "Speaker 1", name: "Jonas")

        let people = store.entities().filter { $0.type == .person }
        XCTAssertEqual(people.count, 1)
        XCTAssertEqual(people[0].id, existingID)
        XCTAssertEqual(people[0].name, "Jonas Ruskanen")
        XCTAssertTrue(people[0].sources.contains("meeting:2026-12-02-1100"))
        XCTAssertEqual(people[0].mentions, 2)
    }

    func testAcceptSpeakerMatchingUserDoesNotCreateDuplicatePersonPage() async throws {
        _ = store.recordUser(UserIdentity(name: "Irtaza Hashmi", aliases: ["Taz"]), source: "chat:setup")

        _ = try await makeMeeting(
            id: "2026-12-03-0900",
            transcript: "# Meeting\n[09:00:00] Speaker 1: Hello everyone.\n[09:00:05] Speaker 2: Welcome!\n",
            summary: "## Summary\nSpeaker 1 and Speaker 2 opened the call.\n"
        )

        try await library.acceptSpeaker("2026-12-03-0900", label: "Speaker 1", name: "Irtaza Hashmi")
        try await library.acceptSpeaker("2026-12-03-0900", label: "Speaker 2", name: "Taz")

        let people = store.entities().filter { $0.type == .person }
        XCTAssertTrue(people.isEmpty, "user name and alias must resolve to me, never create a duplicate person page")
    }

    func testReReflectsPreviouslyReflectedMeetingAfterSpeakerLabelChangesSummaryDigest() async throws {
        let folder = try await makeMeeting(
            id: "2026-12-04-1400",
            transcript: "# Meeting\n[14:00:00] Speaker 1: I own the billing service.\n",
            summary: "## Summary\nSpeaker 1 owns the billing service.\n"
        )

        // First reflection pass runs on the unlabeled summary and advances the content-digest cursor.
        reflector.meetingSummaryWritten(folder, agent: "claude")
        answers = [.success(#"{"notes":[],"links":[]}"#)]
        await runDigest()
        XCTAssertEqual(prompts.count, 1)
        XCTAssertTrue(prompts[0].contains("Speaker 1 owns the billing service."))

        // Labeling the speaker rewrites summary.md, changing its digest and re-queueing reflection.
        try await library.acceptSpeaker("2026-12-04-1400", label: "Speaker 1", name: "Maya Patel")

        answers = [.success(#"{"notes":[{"scope":"people","person":"Maya Patel","text":"Owns the billing service.","replaces":[]}],"links":[]}"#)]
        await runDigest()

        XCTAssertEqual(prompts.count, 2, "the renamed summary has a new digest and must be reflected again")
        XCTAssertTrue(prompts[1].contains("Maya Patel owns the billing service."))
        XCTAssertEqual(store.claims(of: EntityMatcher.personID("Maya Patel")).map(\.text), ["Owns the billing service."])
    }

    func testLearnFromMeetingsOffDoesNotQueueReflection() async throws {
        config.learnFromMeetings = false
        _ = try await makeMeeting(
            id: "2026-12-05-1500",
            transcript: "# Meeting\n[15:00:00] Speaker 1: Working on search.\n",
            summary: "## Summary\nSpeaker 1 is working on search.\n"
        )

        try await library.acceptSpeaker("2026-12-05-1500", label: "Speaker 1", name: "Samir")
        await runDigest()

        XCTAssertTrue(prompts.isEmpty, "reflection must not run when learnFromMeetings is off")
        // Explicitly naming a speaker still ensures their person page in Memory.
        let samir = try XCTUnwrap(store.entities().first { $0.id == EntityMatcher.personID("Samir") })
        XCTAssertEqual(samir.sources, ["meeting:2026-12-05-1500"])
    }

    func testRenameSpeakerNotifiesEachUpdatedMeeting() async throws {
        let m1 = try await makeMeeting(
            id: "2026-12-06-1000",
            transcript: "# Meeting\n[10:00:00] Alex: Shipping v2.\n",
            summary: "## Summary\nAlex is shipping v2.\n"
        )
        let m2 = try await makeMeeting(
            id: "2026-12-06-1100",
            transcript: "# Meeting\n[11:00:00] Other: Unrelated.\n",
            summary: "## Summary\nOther talked.\n"
        )

        let outcome = await library.renameSpeaker(from: "Alex", to: "Alex Rivera")
        XCTAssertEqual(outcome.meetings, 1)
        XCTAssertEqual(outcome.failed, 0)

        let page = try XCTUnwrap(store.entities().first { $0.id == EntityMatcher.personID("Alex Rivera") })
        XCTAssertEqual(page.sources, ["meeting:\(m1.lastPathComponent)"])
        XCTAssertFalse(page.sources.contains("meeting:\(m2.lastPathComponent)"))

        await runDigest()
        XCTAssertEqual(prompts.count, 1)
        XCTAssertTrue(prompts[0].contains("Alex Rivera is shipping v2."))
    }
}
