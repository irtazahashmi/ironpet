import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import IronPetKit
@testable import IronPetCore

final class StorageMigrationTests: XCTestCase {
    private var dir: URL!
    private var root: URL!
    private var appSupport: URL!
    private var database: Database!
    private var chatState: ChatStateStore!
    private var writingStyle: WritingStyleStore!
    private var defaults: UserDefaults!
    private let fm = FileManager.default
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        dir = fm.temporaryDirectory.appendingPathComponent("ironpet-storage-migration-\(UUID().uuidString)")
        root = dir.appendingPathComponent("ironpet", isDirectory: true)
        appSupport = dir.appendingPathComponent("AppSupport/IronPet", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.createDirectory(at: appSupport, withIntermediateDirectories: true)
        database = try Database(path: root.appendingPathComponent("ironpet.db"), migrations: AppMigrations.all)
        chatState = ChatStateStore(database: database)
        writingStyle = WritingStyleStore(database: database)
        defaults = makeTestDefaults("storage-migration").defaults
    }

    override func tearDownWithError() throws {
        writingStyle = nil
        chatState = nil
        database = nil
        try? fm.removeItem(at: dir)
    }

    func testExistingInstallMigratesEverythingVerifiesBacksUpAndDeletesSources() throws {
        // desktop-settings.json
        let desktopSettings = appSupport.appendingPathComponent("desktop-settings.json")
        try #"{"sidebar_collapsed":true,"onboarding_done":true,"theme":"dark"}"#.data(using: .utf8)!.write(to: desktopSettings)

        // UserDefaults keys
        defaults.set("{120.5, 340}", forKey: "petOrigin")
        defaults.set("{50, 60}", forKey: "petOrigin.agent-2")
        defaults.set("unsent question", forKey: "chatDraft")
        defaults.set(["/tmp/a.png"], forKey: "chatAttachments")
        defaults.set([["sonnet", "Sonnet"], ["opus", "Opus"]], forKey: "cachedModels.claude")

        // writing-style.json
        let writingStyleJSON = root.appendingPathComponent("writing-style.json")
        try """
        {
          "version": 1,
          "rules": [
            {
              "id": "wr_1",
              "text": "No greeting",
              "scope": "app:com.tinyspeck.slackmacgap",
              "scopeName": "Slack",
              "source": "user",
              "enabled": true,
              "edited": false,
              "created": "2026-12-01T10:00:00Z",
              "updated": "2026-12-01T10:00:00Z"
            }
          ],
          "deleted": [
            {
              "id": "wr_deleted",
              "scope": "all",
              "text": "always say hi",
              "deleted": "2026-12-02T10:00:00Z"
            }
          ],
          "lastLearned": "2026-12-10T10:00:00Z",
          "learnedSent": { "all": "2026-12-10T10:00:00Z" },
          "learnedEdits": { "app:com.tinyspeck.slackmacgap": "2026-12-10T10:00:00Z" }
        }
        """.data(using: .utf8)!.write(to: writingStyleJSON)

        // reply-voice.json (edited profile)
        let replyVoiceJSON = root.appendingPathComponent("reply-voice.json")
        try """
        {
          "profiles": [
            { "language": "en", "kind": "chat", "text": "Keep replies under two lines", "edited": true, "updated": "2026-11-01T10:00:00Z" },
            { "language": "de", "kind": "email", "text": "Ignored unedited", "edited": false, "updated": "2026-11-01T10:00:00Z" }
          ]
        }
        """.data(using: .utf8)!.write(to: replyVoiceJSON)

        // Leftovers + scratch (scratch must stay)
        try "[]".data(using: .utf8)!.write(to: root.appendingPathComponent("word-list.json.imported"))
        try "# Heartbeat".data(using: .utf8)!.write(to: root.appendingPathComponent("HEARTBEAT.md"))
        try "old".data(using: .utf8)!.write(to: root.appendingPathComponent("backup-before-screen-capture-2026"))
        let backupsDir = root.appendingPathComponent("backups", isDirectory: true)
        try fm.createDirectory(at: backupsDir, withIntermediateDirectories: true)
        try "b".data(using: .utf8)!.write(to: backupsDir.appendingPathComponent("old.txt"))
        let scratchDir = root.appendingPathComponent("scratch", isDirectory: true)
        try fm.createDirectory(at: scratchDir, withIntermediateDirectories: true)
        try "keep".data(using: .utf8)!.write(to: scratchDir.appendingPathComponent("keep.txt"))

        let report = StorageMigration.run(
            root: root,
            appSupport: appSupport,
            defaults: defaults,
            database: database,
            chatState: chatState,
            writingStyle: writingStyle,
            now: t0
        )

        XCTAssertEqual(report.errors, [])
        XCTAssertTrue(report.migratedDesktopSettings)
        XCTAssertEqual(report.migratedPetOrigins, 2)
        XCTAssertTrue(report.migratedChatDraft)
        XCTAssertEqual(report.migratedCachedModels, 1)
        XCTAssertTrue(report.migratedWritingStyle)
        XCTAssertTrue(report.migratedReplyVoice)
        XCTAssertEqual(Set(report.deletedLeftovers), [
            "word-list.json.imported", "HEARTBEAT.md", "backups", "backup-before-screen-capture-2026"
        ])

        // Config verified
        let (config, configError) = Config.load(from: root.appendingPathComponent("config.json"))
        XCTAssertNil(configError)
        XCTAssertTrue(config.window.sidebarCollapsed)
        XCTAssertTrue(config.onboardingDone)
        XCTAssertEqual(config.pet.origin, Config.Point(x: 120.5, y: 340))
        XCTAssertEqual(config.pet.agentOrigins, ["agent-2": Config.Point(x: 50, y: 60)])

        // Database verified
        XCTAssertEqual(chatState.draft(), ChatStateStore.Draft(text: "unsent question", attachments: ["/tmp/a.png"]))
        XCTAssertEqual(chatState.cachedModels(for: "claude"), [ChatModel(id: "sonnet", name: "Sonnet"), ChatModel(id: "opus", name: "Opus")])
        XCTAssertEqual(writingStyle.rules().map(\.text), ["No greeting", "Keep replies under two lines"])
        XCTAssertTrue(writingStyle.isDeleted("always say hi", scope: .all))
        XCTAssertNotNil(writingStyle.lastLearningRun())
        XCTAssertEqual(writingStyle.sentCursors().count, 1)
        XCTAssertEqual(writingStyle.editCursors().count, 1)

        // Old sources deleted
        XCTAssertFalse(fm.fileExists(atPath: desktopSettings.path))
        XCTAssertFalse(fm.fileExists(atPath: writingStyleJSON.path))
        XCTAssertFalse(fm.fileExists(atPath: replyVoiceJSON.path))
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("word-list.json.imported").path))
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("HEARTBEAT.md").path))
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("backup-before-screen-capture-2026").path))
        XCTAssertFalse(fm.fileExists(atPath: backupsDir.path))
        XCTAssertNil(defaults.object(forKey: "petOrigin"))
        XCTAssertNil(defaults.object(forKey: "petOrigin.agent-2"))
        XCTAssertNil(defaults.object(forKey: "chatDraft"))
        XCTAssertNil(defaults.object(forKey: "chatAttachments"))
        XCTAssertNil(defaults.object(forKey: "cachedModels.claude"))

        // Scratch preserved & backup written
        XCTAssertTrue(fm.fileExists(atPath: scratchDir.appendingPathComponent("keep.txt").path))
        let backup = try XCTUnwrap(report.backupFolder)
        XCTAssertTrue(fm.fileExists(atPath: backup.appendingPathComponent("desktop-settings.json").path))
        XCTAssertTrue(fm.fileExists(atPath: backup.appendingPathComponent("userdefaults.json").path))
        XCTAssertTrue(fm.fileExists(atPath: backup.appendingPathComponent("writing-style.json").path))
        XCTAssertTrue(fm.fileExists(atPath: backup.appendingPathComponent("HEARTBEAT.md").path))

        // Second launch is a no-op
        let second = StorageMigration.run(
            root: root,
            appSupport: appSupport,
            defaults: defaults,
            database: database,
            chatState: chatState,
            writingStyle: writingStyle,
            now: t0.addingTimeInterval(60)
        )
        XCTAssertNil(second.backupFolder)
        XCTAssertEqual(second.errors, [])
    }

    func testPartialFailurePreservesSourceAndRetriesCleanlyOnNextLaunch() throws {
        struct SimulatedFailure: Error {}
        defaults.set("important draft", forKey: "chatDraft")
        let writingStyleJSON = root.appendingPathComponent("writing-style.json")
        try #"{"version":1,"rules":[{"id":"wr_retry","text":"Be concise","scope":"all","source":"user","enabled":true,"edited":false,"created":"2026-12-01T10:00:00Z","updated":"2026-12-01T10:00:00Z"}],"deleted":[]}"#
            .data(using: .utf8)!.write(to: writingStyleJSON)

        let failed = StorageMigration.run(
            root: root,
            appSupport: appSupport,
            defaults: defaults,
            database: database,
            chatState: chatState,
            writingStyle: writingStyle,
            now: t0,
            afterCopyHook: { item in
                if item == "chatDraft" || item == "writing-style.json" { throw SimulatedFailure() }
            }
        )
        XCTAssertEqual(failed.errors.count, 2)
        // Sources are still intact because verification/hook failed before deletion.
        XCTAssertEqual(defaults.string(forKey: "chatDraft"), "important draft")
        XCTAssertTrue(fm.fileExists(atPath: writingStyleJSON.path))

        // Next launch succeeds without duplicating rules or losing data.
        let retried = StorageMigration.run(
            root: root,
            appSupport: appSupport,
            defaults: defaults,
            database: database,
            chatState: chatState,
            writingStyle: writingStyle,
            now: t0.addingTimeInterval(10)
        )
        XCTAssertEqual(retried.errors, [])
        XCTAssertTrue(retried.migratedChatDraft)
        XCTAssertTrue(retried.migratedWritingStyle)
        XCTAssertNil(defaults.object(forKey: "chatDraft"))
        XCTAssertFalse(fm.fileExists(atPath: writingStyleJSON.path))
        XCTAssertEqual(chatState.draft().text, "important draft")
        XCTAssertEqual(writingStyle.rules().map(\.text), ["Be concise"])
    }

    func testFreshInstallWritesNothing() {
        let report = StorageMigration.run(
            root: root,
            appSupport: appSupport,
            defaults: defaults,
            database: database,
            chatState: chatState,
            writingStyle: writingStyle,
            now: t0
        )
        XCTAssertNil(report.backupFolder)
        XCTAssertEqual(report.errors, [])
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("config.json").path))
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent(".migration-backup").path))
    }

    func testParsePointHandlesValidAndInvalidStrings() {
        XCTAssertEqual(StorageMigration.parsePoint("{120.5, -34.25}"), Config.Point(x: 120.5, y: -34.25))
        XCTAssertNil(StorageMigration.parsePoint("120, 34"))
        XCTAssertNil(StorageMigration.parsePoint("{nan, 10}"))
        XCTAssertNil(StorageMigration.parsePoint("{}"))
    }

    func testPR2MigratesVoicesPairingModelsAndPrices() throws {
        // 1. voices.enc -> known_voices (AES-GCM encrypted centroid)
        let key = SymmetricKey(size: .bits256)
        let legacyVoicesURL = appSupport.appendingPathComponent("voices.enc")
        let legacyStore = VoiceStore(url: legacyVoicesURL, key: { key })
        let enrolled = try XCTUnwrap(legacyStore.enroll(name: "Maya", embedding: [0.6, 0.8], seconds: 45, now: t0))
        XCTAssertTrue(fm.fileExists(atPath: legacyVoicesURL.path))
        let dbVoiceStore = VoiceStore(database: database, key: { key })

        // 2. desktop-pairing.json -> sync_peers
        let pairingURL = appSupport.appendingPathComponent("desktop-pairing.json")
        try #"{"base_url":"http://127.0.0.1:4242","token":"secret","device_id":"dev-win-1"}"#
            .data(using: .utf8)!.write(to: pairingURL)

        // 3. WhisperKit model folder -> ~/.ironpet/models/WhisperKit
        let whisperSrc = appSupport.appendingPathComponent("WhisperKit/models", isDirectory: true)
        try fm.createDirectory(at: whisperSrc, withIntermediateDirectories: true)
        try "weights-data".data(using: .utf8)!.write(to: whisperSrc.appendingPathComponent("model.bin"))

        // 4. desktop-prices.json -> desktop_price_cache
        let pricesURL = root.appendingPathComponent("desktop-prices.json")
        let expectedTable = DesktopPriceTable(
            etag: "\"v1\"",
            checkedAt: t0,
            date: "2026-12-22",
            prices: ["anthropic/claude-sonnet-4": DesktopPrice(base: .init(input: 3.0, output: 15.0, cacheRead: 0.3, cacheWrite: 3.75))]
        )
        try JSONEncoder().encode(expectedTable).write(to: pricesURL)

        let report = StorageMigration.run(
            root: root,
            appSupport: appSupport,
            defaults: defaults,
            database: database,
            chatState: chatState,
            writingStyle: writingStyle,
            voiceStore: dbVoiceStore,
            legacyVoicesFile: legacyVoicesURL,
            now: t0
        )

        XCTAssertEqual(report.errors, [])
        XCTAssertTrue(report.migratedVoices)
        XCTAssertTrue(report.migratedDesktopPairing)
        XCTAssertEqual(report.migratedWhisperModels, ["WhisperKit"])
        XCTAssertTrue(report.migratedDesktopPrices)

        // Verify voices moved, encrypted at rest, and legacy file deleted
        XCTAssertFalse(fm.fileExists(atPath: legacyVoicesURL.path))
        XCTAssertEqual(dbVoiceStore.voices().map(\.id), [enrolled.id])
        XCTAssertEqual(dbVoiceStore.voices().first?.name, "Maya")
        let rawSealed = try database.read { db -> String? in
            try db.rows("SELECT centroid_sealed FROM known_voices WHERE id = ?", [enrolled.id]).first?.first as? String
        }
        XCTAssertNotNil(rawSealed)
        XCTAssertFalse(rawSealed?.contains("0.6") ?? true, "centroid must be AES-GCM encrypted, not plain JSON")

        // Verify pairing moved and legacy file deleted
        XCTAssertFalse(fm.fileExists(atPath: pairingURL.path))
        let peerCount = try database.read { db -> Int in
            try db.rows("SELECT device_id, endpoint FROM sync_peers WHERE device_id = ?", ["dev-win-1"]).count
        }
        XCTAssertEqual(peerCount, 1)

        // Verify WhisperKit model moved and old folder deleted
        XCTAssertFalse(fm.fileExists(atPath: appSupport.appendingPathComponent("WhisperKit").path))
        let movedModel = root.appendingPathComponent("models/WhisperKit/models/model.bin")
        XCTAssertEqual(try String(contentsOf: movedModel, encoding: .utf8), "weights-data")

        // Verify prices moved and legacy file deleted
        XCTAssertFalse(fm.fileExists(atPath: pricesURL.path))
        XCTAssertEqual(DesktopPriceList.loadTable(from: database), expectedTable)
    }

    func testPR3MigratesFormat1AndFormat2Threads() throws {
        let fm = FileManager.default
        let threadsDir = root.appendingPathComponent("threads", isDirectory: true)
        let previousDir = ThreadStore.directory
        let previousDB = ThreadStore.database
        defer {
            ThreadStore.directory = previousDir
            ThreadStore.database = previousDB
        }

        // Write a format 1 single-file thread and a format 2 chunked thread using file mode.
        ThreadStore.database = nil
        ThreadStore.directory = threadsDir
        try fm.createDirectory(at: threadsDir, withIntermediateDirectories: true)

        let items1 = [ChatSession.Item(kind: .user("hello legacy")), ChatSession.Item(kind: .assistant("hi legacy"))]
        let t1 = ChatThread(id: "legacy-1", title: "Legacy", workspace: root.path, updatedAt: Date(timeIntervalSince1970: 1_700_000_000), items: items1, agent: "claude")
        try ThreadStore.encoder.encode(t1).write(to: ThreadStore.legacyFile("legacy-1"))

        let items2 = (0..<65).map { ChatSession.Item(kind: $0 % 2 == 0 ? .user("u\($0)") : .assistant("a\($0)")) }
        let t2 = ChatThread(id: "chunked-2", title: "Chunked", workspace: root.path, updatedAt: Date(timeIntervalSince1970: 1_700_000_100), items: items2, agent: "codex")
        ThreadStore.save(t2)

        XCTAssertTrue(fm.fileExists(atPath: threadsDir.path))

        let report = StorageMigration.run(
            root: root,
            appSupport: nil,
            defaults: defaults,
            database: database,
            chatState: chatState,
            writingStyle: writingStyle
        )

        XCTAssertEqual(report.errors, [])
        XCTAssertEqual(report.migratedThreads, 2)
        XCTAssertFalse(fm.fileExists(atPath: threadsDir.path))
        XCTAssertNotNil(report.backupFolder)
        if let backup = report.backupFolder {
            XCTAssertTrue(fm.fileExists(atPath: backup.appendingPathComponent("threads").path))
        }

        ThreadStore.database = database
        let loaded1 = try XCTUnwrap(ThreadStore.load("legacy-1"))
        XCTAssertEqual(loaded1.title, "Legacy")
        XCTAssertEqual(loaded1.items.map(\.id), items1.map(\.id))

        let loaded2 = try XCTUnwrap(ThreadStore.load("chunked-2"))
        XCTAssertEqual(loaded2.title, "Chunked")
        XCTAssertEqual(loaded2.items.map(\.id), items2.map(\.id))
    }

    func testPR4MigratesMeetingTextAndSpeakersWhileKeepingAudio() throws {
        let fm = FileManager.default
        let meetingID = "2026-12-22-1130"
        let meetingFolder = root.appendingPathComponent("meetings/\(meetingID)", isDirectory: true)
        try fm.createDirectory(at: meetingFolder, withIntermediateDirectories: true)

        let transcript = "# Meeting 2026-12-22 11:30 (Room)\n\n[11:30:05] Speaker 1: Ship it.\n"
        let summary = "## Summary\nSpeaker 1 said ship it.\n"
        let notes = "[11:31:00] Check release notes\n"
        let suggestionsJSON = #"{"speakers":{"Speaker 1":"Maya"},"title":"Ship Review"}"#
        let audioURL = meetingFolder.appendingPathComponent("audio.m4a")

        try transcript.write(to: meetingFolder.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
        try summary.write(to: meetingFolder.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
        try "Launch Sync\n".write(to: meetingFolder.appendingPathComponent("title.txt"), atomically: true, encoding: .utf8)
        try notes.write(to: meetingFolder.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
        try suggestionsJSON.write(to: meetingFolder.appendingPathComponent("suggestions.json"), atomically: true, encoding: .utf8)
        try "meeting_abcdef123456\n".write(to: meetingFolder.appendingPathComponent("meeting.id"), atomically: true, encoding: .utf8)
        try Data("fake-m4a-bytes".utf8).write(to: audioURL)

        let report = StorageMigration.run(
            root: root,
            appSupport: nil,
            defaults: defaults,
            database: database,
            chatState: chatState,
            writingStyle: writingStyle
        )

        XCTAssertEqual(report.errors, [])
        XCTAssertEqual(report.migratedMeetings, 1)

        // Text & metadata files deleted from meeting folder, audio.m4a stays untouched!
        for fileName in ["transcript.md", "summary.md", "title.txt", "notes.md", "suggestions.json", "meeting.id"] {
            XCTAssertFalse(fm.fileExists(atPath: meetingFolder.appendingPathComponent(fileName).path), "\(fileName) should be removed after migration")
        }
        XCTAssertTrue(fm.fileExists(atPath: audioURL.path), "audio.m4a must remain in meetings/<id>/")
        XCTAssertEqual(try Data(contentsOf: audioURL), Data("fake-m4a-bytes".utf8))

        // Backup preserved
        let backup = try XCTUnwrap(report.backupFolder)
        XCTAssertTrue(fm.fileExists(atPath: backup.appendingPathComponent("meetings/\(meetingID)/transcript.md").path))

        // Database holds every migrated field
        let row = try XCTUnwrap(MeetingStore.row(id: meetingID, in: database))
        XCTAssertEqual(row.transcript, transcript)
        XCTAssertEqual(row.summary, summary)
        XCTAssertEqual(row.title, "Launch Sync")
        XCTAssertEqual(row.notes, notes)
        XCTAssertEqual(row.suggestionsJSON, suggestionsJSON)
        XCTAssertEqual(row.meetingRef, "meeting_abcdef123456")
        XCTAssertTrue(row.isRoom)
    }
}
