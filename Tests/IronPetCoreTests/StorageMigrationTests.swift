import XCTest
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
}
