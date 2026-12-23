import Foundation
import IronPetKit

/// One-time launch migration for storage cleanup (#1148 PR 1: settings and leftovers).
///
/// Every item follows: back up first → copy → verify → delete source.
/// If any step fails before verification succeeds, its source is left untouched so the next launch retries without data loss.
/// On a fresh install with nothing to migrate, nothing is written and no backup folder is created.
package enum StorageMigration {
    package struct Report: Equatable, Sendable {
        package var backupFolder: URL?
        package var migratedDesktopSettings = false
        package var migratedPetOrigins = 0
        package var migratedChatDraft = false
        package var migratedCachedModels = 0
        package var migratedWritingStyle = false
        package var migratedReplyVoice = false
        package var migratedVoices = false
        package var migratedDesktopPairing = false
        package var migratedWhisperModels: [String] = []
        package var migratedDesktopPrices = false
        package var migratedThreads = 0
        package var migratedMeetings = 0
        package var deletedLeftovers: [String] = []
        package var errors: [String] = []
    }

    package static func defaultAppSupport() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("IronPet", isDirectory: true)
    }

    /// Runs PR 1 migration. Safe to call on every launch: once sources are removed, subsequent runs are a fast no-op.
    @discardableResult
    package static func run(
        root: URL = Paths.root,
        appSupport: URL? = defaultAppSupport(),
        defaults: UserDefaults? = .standard,
        configFile: URL? = nil,
        database: Database,
        chatState: ChatStateStore,
        writingStyle: WritingStyleStore,
        voiceStore: VoiceStore? = nil,
        legacyVoicesFile: URL? = nil,
        now: Date = Date(),
        afterCopyHook: ((String) throws -> Void)? = nil
    ) -> Report {
        var report = Report()
        let fm = FileManager.default
        let configURL = configFile ?? root.appendingPathComponent("config.json")
        let backupRoot = root.appendingPathComponent(".migration-backup", isDirectory: true)
            .appendingPathComponent("pr1-\(timestamp(now))", isDirectory: true)
        var backupCreated = false

        func ensureBackupFolder() throws -> URL {
            if !backupCreated {
                try fm.createDirectory(at: backupRoot, withIntermediateDirectories: true)
                try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: backupRoot.path)
                backupCreated = true
                report.backupFolder = backupRoot
            }
            return backupRoot
        }

        func backUpItem(at source: URL, named name: String? = nil) throws -> URL {
            let folder = try ensureBackupFolder()
            let dest = folder.appendingPathComponent(name ?? source.lastPathComponent)
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            try fm.copyItem(at: source, to: dest)
            return dest
        }

        var defaultsSnapshot: [String: Any] = [:]
        func saveDefaultsSnapshot() throws {
            guard !defaultsSnapshot.isEmpty else { return }
            let folder = try ensureBackupFolder()
            let dest = folder.appendingPathComponent("userdefaults.json")
            let data = try JSONSerialization.data(withJSONObject: defaultsSnapshot, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: dest, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dest.path)
        }

        // 1. desktop-settings.json (sidebar_collapsed, onboarding_done) -> config.json
        if let appSupport {
            let desktopSettings = appSupport.appendingPathComponent("desktop-settings.json")
            if fm.fileExists(atPath: desktopSettings.path) {
                do {
                    _ = try backUpItem(at: desktopSettings)
                    let data = try Data(contentsOf: desktopSettings)
                    struct DesktopSettingsPayload: Decodable {
                        var sidebar_collapsed: Bool?
                        var onboarding_done: Bool?
                    }
                    let decoded = try JSONDecoder().decode(DesktopSettingsPayload.self, from: data)
                    var (config, loadError) = Config.load(from: configURL)
                    if let loadError { throw MigrationError.invalidConfig(loadError) }
                    if let collapsed = decoded.sidebar_collapsed { config.window.sidebarCollapsed = collapsed }
                    if let done = decoded.onboarding_done { config.onboardingDone = done }
                    try config.save(to: configURL)
                    try afterCopyHook?("desktop-settings")
                    let (verified, verifyError) = Config.load(from: configURL)
                    guard verifyError == nil,
                          decoded.sidebar_collapsed == nil || verified.window.sidebarCollapsed == decoded.sidebar_collapsed,
                          decoded.onboarding_done == nil || verified.onboardingDone == decoded.onboarding_done else {
                        throw MigrationError.verificationFailed("desktop-settings.json")
                    }
                    try fm.removeItem(at: desktopSettings)
                    report.migratedDesktopSettings = true
                } catch {
                    report.errors.append("desktop-settings.json: \(error.localizedDescription)")
                }
            }
        }

        // 2. UserDefaults petOrigin / petOrigin.<agentID> -> config.json
        if let defaults {
            let all = defaults.dictionaryRepresentation()
            let originKeys = all.keys.filter { $0 == "petOrigin" || $0.hasPrefix("petOrigin.") }.sorted()
            if !originKeys.isEmpty {
                do {
                    var parsedDefault: Config.Point?
                    var parsedAgents: [String: Config.Point] = [:]
                    for key in originKeys {
                        guard let raw = defaults.string(forKey: key) else { continue }
                        defaultsSnapshot[key] = raw
                        guard let point = parsePoint(raw), point.isFinite else { continue }
                        if key == "petOrigin" {
                            parsedDefault = point
                        } else {
                            let agentID = String(key.dropFirst("petOrigin.".count))
                            if !agentID.isEmpty { parsedAgents[agentID] = point }
                        }
                    }
                    try saveDefaultsSnapshot()
                    if parsedDefault != nil || !parsedAgents.isEmpty {
                        var (config, loadError) = Config.load(from: configURL)
                        if let loadError { throw MigrationError.invalidConfig(loadError) }
                        if let parsedDefault, config.pet.origin == nil { config.pet.origin = parsedDefault }
                        for (id, point) in parsedAgents where config.pet.agentOrigins[id] == nil {
                            config.pet.agentOrigins[id] = point
                        }
                        try config.save(to: configURL)
                        try afterCopyHook?("petOrigin")
                        let (verified, verifyError) = Config.load(from: configURL)
                        guard verifyError == nil else { throw MigrationError.verificationFailed("petOrigin") }
                        if let parsedDefault, verified.pet.origin == nil { throw MigrationError.verificationFailed("petOrigin") }
                        for id in parsedAgents.keys where verified.pet.agentOrigins[id] == nil {
                            throw MigrationError.verificationFailed("petOrigin.\(id)")
                        }
                    }
                    for key in originKeys { defaults.removeObject(forKey: key) }
                    report.migratedPetOrigins = originKeys.count
                } catch {
                    report.errors.append("petOrigin: \(error.localizedDescription)")
                }
            }

            // 3a. UserDefaults chatDraft & chatAttachments -> ironpet.db
            let hasDraft = defaults.object(forKey: "chatDraft") != nil
            let hasAttachments = defaults.object(forKey: "chatAttachments") != nil
            if hasDraft || hasAttachments {
                do {
                    let text = defaults.string(forKey: "chatDraft") ?? ""
                    let attachments = defaults.stringArray(forKey: "chatAttachments") ?? []
                    if hasDraft { defaultsSnapshot["chatDraft"] = text }
                    if hasAttachments { defaultsSnapshot["chatAttachments"] = attachments }
                    try saveDefaultsSnapshot()
                    try chatState.saveDraft(text: text, attachments: attachments, now: now)
                    try afterCopyHook?("chatDraft")
                    let verified = chatState.draft()
                    guard verified.text == text, verified.attachments == attachments else {
                        throw MigrationError.verificationFailed("chatDraft")
                    }
                    defaults.removeObject(forKey: "chatDraft")
                    defaults.removeObject(forKey: "chatAttachments")
                    report.migratedChatDraft = true
                } catch {
                    report.errors.append("chatDraft: \(error.localizedDescription)")
                }
            }

            // 3b. UserDefaults cachedModels.<agentID> -> ironpet.db
            let modelKeys = all.keys.filter { $0.hasPrefix("cachedModels.") }.sorted()
            for key in modelKeys {
                let agentID = String(key.dropFirst("cachedModels.".count))
                guard !agentID.isEmpty else { continue }
                do {
                    let raw = defaults.array(forKey: key) as? [[String]] ?? []
                    defaultsSnapshot[key] = raw
                    try saveDefaultsSnapshot()
                    let models = raw.compactMap { $0.count == 2 ? ChatModel(id: $0[0], name: $0[1]) : nil }
                    try chatState.saveCachedModels(models, for: agentID, now: now)
                    try afterCopyHook?(key)
                    guard chatState.cachedModels(for: agentID) == models else {
                        throw MigrationError.verificationFailed(key)
                    }
                    defaults.removeObject(forKey: key)
                    report.migratedCachedModels += 1
                } catch {
                    report.errors.append("\(key): \(error.localizedDescription)")
                }
            }
        }

        // 4a. writing-style.json -> ironpet.db
        let writingStyleFile = root.appendingPathComponent("writing-style.json")
        if fm.fileExists(atPath: writingStyleFile.path) {
            do {
                _ = try backUpItem(at: writingStyleFile)
                let expected = try decodeWritingStyleSummary(at: writingStyleFile)
                try writingStyle.importLegacyJSON(from: writingStyleFile)
                try afterCopyHook?("writing-style.json")
                let storedRules = writingStyle.rules()
                for expectedRule in expected.rules {
                    let key = WritingStyle.normalised(expectedRule.text)
                    guard storedRules.contains(where: { $0.id == expectedRule.id || ($0.scope == expectedRule.scope && WritingStyle.normalised($0.text) == key) }) else {
                        throw MigrationError.verificationFailed("writing-style.json rule \(expectedRule.id)")
                    }
                }
                let storedTombstones = writingStyle.tombstones()
                for expectedTombstone in expected.deleted {
                    guard storedTombstones.contains(where: { $0.scope == expectedTombstone.scope && $0.text == expectedTombstone.text }) else {
                        throw MigrationError.verificationFailed("writing-style.json tombstone \(expectedTombstone.text)")
                    }
                }
                try fm.removeItem(at: writingStyleFile)
                report.migratedWritingStyle = true
            } catch {
                report.errors.append("writing-style.json: \(error.localizedDescription)")
            }
        }

        // 4b. reply-voice.json -> ironpet.db (if not already migrated), then delete
        let replyVoiceFile = root.appendingPathComponent("reply-voice.json")
        if fm.fileExists(atPath: replyVoiceFile.path) {
            do {
                _ = try backUpItem(at: replyVoiceFile)
                writingStyle.migrateVoiceProfiles(from: replyVoiceFile, now: now)
                try afterCopyHook?("reply-voice.json")
                let migrated: Bool = (try? database.read { db in
                    let rows = try db.rows("SELECT value FROM writing_style_state WHERE key = 'migrated_profiles'")
                    return (rows.first?.first as? String) == "1"
                }) ?? false
                guard migrated else { throw MigrationError.verificationFailed("reply-voice.json") }
                try fm.removeItem(at: replyVoiceFile)
                report.migratedReplyVoice = true
            } catch {
                report.errors.append("reply-voice.json: \(error.localizedDescription)")
            }
        }

        // 5. Leftovers: word-list.json.imported, HEARTBEAT.md, backup-before-screen-capture-*, backups/
        // Keeps `scratch/` (actively used by ChatSession.scratchWorkspace and ReflectionAgent) and `.migration-backup/`.
        let wordListImported = root.appendingPathComponent("word-list.json.imported")
        if fm.fileExists(atPath: wordListImported.path) {
            do {
                let backup = try backUpItem(at: wordListImported)
                let hasTable: Bool = (try? database.read { db in
                    let rows = try db.rows("SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'word_terms'")
                    return !rows.isEmpty
                }) ?? false
                guard hasTable, fm.fileExists(atPath: backup.path) else {
                    throw MigrationError.verificationFailed("word-list.json.imported")
                }
                try afterCopyHook?("word-list.json.imported")
                try fm.removeItem(at: wordListImported)
                report.deletedLeftovers.append("word-list.json.imported")
            } catch {
                report.errors.append("word-list.json.imported: \(error.localizedDescription)")
            }
        }

        let staticLeftovers = ["HEARTBEAT.md", "backups"]
        let dynamicLeftovers = ((try? fm.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { $0.hasPrefix("backup-before-screen-capture-") }
            .sorted()
        for name in staticLeftovers + dynamicLeftovers {
            let item = root.appendingPathComponent(name)
            guard fm.fileExists(atPath: item.path) else { continue }
            do {
                let backup = try backUpItem(at: item)
                guard fm.fileExists(atPath: backup.path) else { throw MigrationError.verificationFailed(name) }
                try afterCopyHook?(name)
                try fm.removeItem(at: item)
                report.deletedLeftovers.append(name)
            } catch {
                report.errors.append("\(name): \(error.localizedDescription)")
            }
        }

        // 6. PR 2: voices.enc -> known_voices (when Keychain key is already loaded)
        if let voiceStore {
            let voicesURL = legacyVoicesFile ?? appSupport?.appendingPathComponent("voices.enc") ?? VoiceStore.defaultURL
            if fm.fileExists(atPath: voicesURL.path), voiceStore.keyReady() {
                if migrateVoices(root: root, legacyFile: voicesURL, voiceStore: voiceStore, now: now, afterCopyHook: afterCopyHook) {
                    report.migratedVoices = true
                } else {
                    report.errors.append("voices.enc: migration failed or key unavailable")
                }
            }
        }

        // 7. PR 2: desktop-pairing.json -> sync_peers
        if let appSupport {
            let pairingFile = appSupport.appendingPathComponent("desktop-pairing.json")
            if fm.fileExists(atPath: pairingFile.path) {
                do {
                    _ = try backUpItem(at: pairingFile)
                    struct LegacyPairing: Decodable {
                        var base_url: String?
                        var device_id: String?
                    }
                    let decoded = try JSONDecoder().decode(LegacyPairing.self, from: Data(contentsOf: pairingFile))
                    if let deviceID = decoded.device_id, !deviceID.isEmpty {
                        let existing: Bool = (try? database.read { db in
                            !(try db.rows("SELECT 1 FROM sync_peers WHERE device_id = ? LIMIT 1", [deviceID])).isEmpty
                        }) ?? false
                        if !existing {
                            let nodeID = "desktop_\(deviceID)"
                            try database.write { db in
                                try db.execute(
                                    "INSERT OR IGNORE INTO sync_peers (node_id, name, kind, direction, device_id, endpoint, pin, created) " +
                                    "VALUES (?, ?, ?, ?, ?, ?, NULL, ?)",
                                    [nodeID, "Desktop", "windows", "outbound", deviceID, decoded.base_url, now.timeIntervalSince1970]
                                )
                            }
                        }
                        try afterCopyHook?("desktop-pairing.json")
                        let verified: Bool = (try? database.read { db in
                            !(try db.rows("SELECT 1 FROM sync_peers WHERE device_id = ? LIMIT 1", [deviceID])).isEmpty
                        }) ?? false
                        guard verified else { throw MigrationError.verificationFailed("desktop-pairing.json") }
                    }
                    try fm.removeItem(at: pairingFile)
                    report.migratedDesktopPairing = true
                } catch {
                    report.errors.append("desktop-pairing.json: \(error.localizedDescription)")
                }
            }

            // 8. PR 2: WhisperKit models from Application Support/IronPet -> ~/.ironpet/models/
            let modelsDir = root.appendingPathComponent("models", isDirectory: true)
            for folderName in ["WhisperKit", "WhisperKit-large-v3"] {
                let source = appSupport.appendingPathComponent(folderName, isDirectory: true)
                guard fm.fileExists(atPath: source.path) else { continue }
                let dest = modelsDir.appendingPathComponent(folderName, isDirectory: true)
                do {
                    try fm.createDirectory(at: modelsDir, withIntermediateDirectories: true)
                    if !fm.fileExists(atPath: dest.path) {
                        try fm.copyItem(at: source, to: dest)
                    }
                    try afterCopyHook?(folderName)
                    guard Self.directoriesMatch(source: source, destination: dest) else {
                        throw MigrationError.verificationFailed(folderName)
                    }
                    try fm.removeItem(at: source)
                    report.migratedWhisperModels.append(folderName)
                } catch {
                    report.errors.append("\(folderName): \(error.localizedDescription)")
                }
            }
        }

        // 9. PR 2: desktop-prices.json -> desktop_price_cache
        let pricesFile = root.appendingPathComponent("desktop-prices.json")
        if fm.fileExists(atPath: pricesFile.path) {
            do {
                _ = try backUpItem(at: pricesFile)
                let table = try JSONDecoder().decode(DesktopPriceTable.self, from: Data(contentsOf: pricesFile))
                try DesktopPriceList.saveTable(table, to: database, now: now)
                try afterCopyHook?("desktop-prices.json")
                guard DesktopPriceList.loadTable(from: database) == table else {
                    throw MigrationError.verificationFailed("desktop-prices.json")
                }
                try fm.removeItem(at: pricesFile)
                report.migratedDesktopPrices = true
            } catch {
                report.errors.append("desktop-prices.json: \(error.localizedDescription)")
            }
        }

        // 10. PR 3: threads/ -> chat_threads + chat_thread_items
        let threadsDir = root.appendingPathComponent("threads", isDirectory: true)
        if fm.fileExists(atPath: threadsDir.path) {
            do {
                _ = try backUpItem(at: threadsDir)
                let threads = ThreadStore.readAllFromFiles(in: threadsDir)
                try ThreadStore.importThreads(threads, into: database)
                try afterCopyHook?("threads")
                for thread in threads {
                    guard let stored = ThreadStore.dbHeader(thread.id, in: database),
                          stored.storedCount == thread.items.count else {
                        throw MigrationError.verificationFailed("threads/\(thread.id)")
                    }
                    let rowCount: Int = (try? database.read { db in
                        let rows = try db.rows("SELECT COUNT(*) FROM chat_thread_items WHERE thread_id = ?", [thread.id])
                        return (rows.first?.first as? Int64).map(Int.init) ?? -1
                    }) ?? -1
                    guard rowCount == thread.items.count else {
                        throw MigrationError.verificationFailed("threads/\(thread.id)/items")
                    }
                }
                try fm.removeItem(at: threadsDir)
                report.migratedThreads = threads.count
            } catch {
                report.errors.append("threads: \(error.localizedDescription)")
            }
        }

        // 11. PR 4: meetings/<id>/ text & speaker metadata -> meetings table (audio stays as files)
        let meetingsDir = root.appendingPathComponent("meetings", isDirectory: true)
        if let folders = try? fm.contentsOfDirectory(at: meetingsDir, includingPropertiesForKeys: [.isDirectoryKey]) {
            for folder in folders.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
                let existingFiles = MeetingStore.migratedFileNames
                    .map { folder.appendingPathComponent($0) }
                    .filter { fm.fileExists(atPath: $0.path) }
                guard !existingFiles.isEmpty else { continue }
                let id = folder.lastPathComponent
                do {
                    let backupFolder = try ensureBackupFolder()
                    let meetingBackup = backupFolder.appendingPathComponent("meetings", isDirectory: true)
                        .appendingPathComponent(id, isDirectory: true)
                    try fm.createDirectory(at: meetingBackup, withIntermediateDirectories: true)
                    for file in existingFiles {
                        let dest = meetingBackup.appendingPathComponent(file.lastPathComponent)
                        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                        try fm.copyItem(at: file, to: dest)
                    }
                    guard let imported = try MeetingStore.importFolder(folder, into: database, now: now) else { continue }
                    try afterCopyHook?("meetings/\(id)")
                    guard let verified = MeetingStore.row(id: id, in: database),
                          verified.transcript == imported.transcript,
                          verified.summary == imported.summary,
                          verified.title == imported.title,
                          verified.notes == imported.notes,
                          verified.suggestionsJSON == imported.suggestionsJSON,
                          verified.meetingRef == imported.meetingRef else {
                        throw MigrationError.verificationFailed("meetings/\(id)")
                    }
                    for file in existingFiles {
                        try fm.removeItem(at: file)
                    }
                    // If no audio or other files remain in the folder, remove the empty folder.
                    let remaining = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
                    if remaining.isEmpty { try? fm.removeItem(at: folder) }
                    report.migratedMeetings += 1
                } catch {
                    report.errors.append("meetings/\(id): \(error.localizedDescription)")
                }
            }
        }

        return report
    }

    /// One-time migration of legacy `voices.enc` into `known_voices`. Safe to call from `VoiceKeyProvider.didLoad` once the Keychain
    /// key becomes available. Backs up `voices.enc`, decrypts and writes into `voiceStore`, verifies every voice id, and deletes the file.
    @discardableResult
    package static func migrateVoices(
        root: URL = Paths.root,
        legacyFile: URL = VoiceStore.defaultURL,
        voiceStore: VoiceStore,
        now: Date = Date(),
        afterCopyHook: ((String) throws -> Void)? = nil
    ) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: legacyFile.path) else { return true }
        guard let key = voiceStore.sealingKey(),
              let legacyVoices = VoiceStore.readLegacyFile(at: legacyFile, key: key) else { return false }
        let backupRoot = root.appendingPathComponent(".migration-backup", isDirectory: true)
            .appendingPathComponent("voices-\(timestamp(now))", isDirectory: true)
        do {
            try fm.createDirectory(at: backupRoot, withIntermediateDirectories: true)
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: backupRoot.path)
            let backupFile = backupRoot.appendingPathComponent(legacyFile.lastPathComponent)
            if fm.fileExists(atPath: backupFile.path) { try fm.removeItem(at: backupFile) }
            try fm.copyItem(at: legacyFile, to: backupFile)
            guard voiceStore.importVoices(legacyVoices) else { return false }
            try afterCopyHook?("voices.enc")
            let stored = voiceStore.voices()
            let expected = legacyVoices.filter { $0.modelId == voiceStore.modelId }
            for voice in expected {
                guard stored.contains(where: { $0.id == voice.id && $0.name == voice.name && $0.centroid == voice.centroid }) else {
                    return false
                }
            }
            try fm.removeItem(at: legacyFile)
            return true
        } catch {
            return false
        }
    }

    /// Verifies that every regular file in `source` exists at the same relative path in `destination` with the same byte size.
    private static func directoriesMatch(source: URL, destination: URL) -> Bool {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: source, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else { return false }
        let base = source.standardizedFileURL.path
        for case let file as URL in enumerator {
            guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true else { continue }
            let relative = String(file.standardizedFileURL.path.dropFirst(base.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let target = destination.appendingPathComponent(relative)
            guard let destValues = try? target.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  destValues.isRegularFile == true, destValues.fileSize == values.fileSize else { return false }
        }
        return true
    }

    /// Parses `NSStringFromPoint` format `"{123.5, 456}"` without AppKit/Foundation geometry dependencies.
    package static func parsePoint(_ raw: String) -> Config.Point? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}") else { return nil }
        let inner = trimmed.dropFirst().dropLast()
        let parts = inner.split(separator: ",", maxSplits: 2).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard parts.count == 2, let x = Double(parts[0]), let y = Double(parts[1]) else { return nil }
        let point = Config.Point(x: x, y: y)
        return point.isFinite ? point : nil
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

    private struct WritingStyleSummary: Decodable {
        var rules: [WritingRule] = []
        var deleted: [WritingRuleTombstone] = []
    }

    private static func decodeWritingStyleSummary(at url: URL) throws -> WritingStyleSummary {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let exact = try? decoder.decode(WritingStyleSummary.self, from: data) { return exact }
        struct Loose: Decodable {
            var rules: [LossyRule]?
            var deleted: [LossyTombstone]?
        }
        struct LossyRule: Decodable {
            var value: WritingRule?
            init(from decoder: Decoder) throws { value = try? WritingRule(from: decoder) }
        }
        struct LossyTombstone: Decodable {
            var value: WritingRuleTombstone?
            init(from decoder: Decoder) throws { value = try? WritingRuleTombstone(from: decoder) }
        }
        let loose = try decoder.decode(Loose.self, from: data)
        return WritingStyleSummary(
            rules: (loose.rules ?? []).compactMap(\.value),
            deleted: (loose.deleted ?? []).compactMap(\.value)
        )
    }

    private enum MigrationError: Error, LocalizedError {
        case invalidConfig(String)
        case verificationFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidConfig(let reason): return "config.json is invalid: \(reason)"
            case .verificationFailed(let item): return "verification failed for \(item)"
            }
        }
    }
}
