import Foundation

/// One page of the standalone phone's memory as the phone kept it before migration 616: a title and free text. Only the import of
/// `standalone-memory.json` still reads it.
public struct LocalMemoryPage: Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var body: String

    public init(id: String, title: String, body: String) { self.id = id; self.title = title; self.body = body }
}

/// The memory of a standalone phone, in the Mac's model: pages (`memory_entity`) that hold short facts (`memory_claim`), in
/// `StandaloneDatabase`. The phone and the Mac log the same records, so sync merges them field by field.
///
/// The agent still writes a page as a title and a text. Each non-empty line of the text is one fact of the page, and a page is found
/// again by its title, the way the Mac files a topic: its id is `topic:` and the normalized title. Rewriting a page keeps the facts
/// whose line is still there, forgets the ones that are gone and adds the new ones.
///
/// A page made before migration 616 keeps its old `page-…` id as a second name in `standalone_memory_ids`, so a chat that named it
/// still reads it.
// @unchecked Sendable: the only state is the `Database`, which runs every write on its own serial queue.
public final class LocalMemory: PhoneMemoryHost, @unchecked Sendable {
    private let database: Database
    private let now: @Sendable () -> Date

    public convenience init(database: StandaloneDatabase) { self.init(database: database, now: { Date() }) }

    package init(database: StandaloneDatabase, now: @escaping @Sendable () -> Date) {
        self.database = database.database
        self.now = now
    }

    /// A page with its valid facts, in the order they were added.
    public struct Page: Equatable, Sendable {
        public var id: String
        public var name: String
        public var facts: [String]
    }

    public func pages() throws -> [Page] {
        try database.read { db in
            var facts: [String: [String]] = [:]
            for row in try db.rows("SELECT entity, text FROM standalone_memory_claims WHERE invalid_at IS NULL ORDER BY rowid") {
                guard let entity = row[0] as? String, let text = row[1] as? String else { continue }
                facts[entity, default: []].append(text)
            }
            return try db.rows("SELECT id, name FROM standalone_memory_entities ORDER BY rowid").compactMap { row in
                guard let id = row[0] as? String, let name = row[1] as? String else { return nil }
                return Page(id: id, name: name, facts: facts[id] ?? [])
            }
        }
    }

    public func search(_ query: String) async throws -> String {
        let words = query.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        let scored = try pages().compactMap { page -> (Page, Int)? in
            let text = ([page.name] + page.facts).joined(separator: " ").lowercased()
            let hits = words.filter { text.contains($0) }.count
            return hits == 0 ? nil : (page, hits)
        }.sorted { $0.1 > $1.1 }.prefix(8)
        guard !scored.isEmpty else { return "Nothing in memory matches." }
        return scored.map { "\($0.0.id): \($0.0.name)" }.joined(separator: "\n")
    }

    /// The page with this id, its `page_` ref, or the id it had before migration 616.
    public func page(_ id: String) async throws -> String {
        let entity = try database.read { try Self.resolve(id, $0) }
        guard let entity, let page = try pages().first(where: { $0.id == entity }) else { throw AgentError("There is no memory page with that id.") }
        return "# \(page.name)\n\n\(page.facts.joined(separator: "\n"))"
    }

    /// Saves a page. A page with the same title is rewritten, so the agent updates a page instead of adding a second copy. Returns the
    /// page's id, or an empty string when the database refused the write or runs on memory only, where the page would be gone at the
    /// next launch.
    public func write(title: String, body: String) -> String {
        if let reason = database.unavailableReason {
            NSLog("ironpet: cannot save a memory page: \(reason)")
            return ""
        }
        let at = now()
        do {
            return try database.write { db in
                try Self.save(title: title, body: body, date: Self.day(at), replace: true, db, now: at)
            }
        } catch {
            NSLog("ironpet: cannot save a memory page: \(error.localizedDescription)")
            return ""
        }
    }

    /// Deletes a page and forgets its facts, and logs each delete with a tombstone.
    public func delete(id: String) throws {
        let at = now()
        try database.write { db in
            guard let entity = try Self.resolve(id, db) else { throw AgentError("There is no memory page with that id.") }
            var log = try SyncLogWriter(db, now: at)
            log?.agent = .default
            for row in try db.rows("SELECT ref FROM standalone_memory_claims WHERE entity = ? AND invalid_at IS NULL", [entity]) {
                guard let ref = row[0] as? String else { continue }
                try db.execute("UPDATE standalone_memory_claims SET invalid_at = ? WHERE ref = ?", [at.timeIntervalSince1970, ref])
                try log?.delete(SyncLog.memoryClaim, ref)
            }
            try db.execute("DELETE FROM standalone_memory_entities WHERE id = ?", [entity])
            try log?.delete(SyncLog.memoryEntity, entity)
            try log?.save()
        }
    }

    // MARK: Facts the person edits

    /// One valid fact of a page with the ref the sync log names it by.
    public struct Claim: Equatable, Sendable {
        public var ref: String
        public var text: String
        public var date: String
        public var pinned: Bool
    }

    /// The valid facts of a page, in the order they were added. Empty for a page that is not here.
    public func claims(of page: String) throws -> [Claim] {
        try database.read { db in
            try db.rows("SELECT ref, text, date, pinned FROM standalone_memory_claims WHERE entity = ? AND invalid_at IS NULL ORDER BY rowid", [page])
                .compactMap { row in
                    guard let ref = row[0] as? String, let text = row[1] as? String else { return nil }
                    return Claim(ref: ref, text: text, date: row[2] as? String ?? "", pinned: (row[3] as? Int64 ?? 0) != 0)
                }
        }
    }

    /// Forgets one fact. The fact is gone on the phone at once, and its delete is logged as the user's, so the next sync takes it off the
    /// Mac too. A fact that is not here throws.
    public func forget(claim ref: String) throws {
        let at = now()
        try database.write { db in
            guard try !db.rows("SELECT 1 FROM standalone_memory_claims WHERE ref = ? AND invalid_at IS NULL", [ref]).isEmpty else {
                throw AgentError("There is no memory fact with that id.")
            }
            var log = try SyncLogWriter(db, now: at)
            log?.byUser = true
            try db.execute("UPDATE standalone_memory_claims SET invalid_at = ? WHERE ref = ?", [at.timeIntervalSince1970, ref])
            try log?.delete(SyncLog.memoryClaim, ref)
            try log?.save()
        }
    }

    /// Pins or unpins one fact, and logs the change as the user's, so the next sync sets it on the Mac too.
    public func pin(claim ref: String, pinned: Bool) throws {
        let at = now()
        try database.write { db in
            guard try !db.rows("SELECT 1 FROM standalone_memory_claims WHERE ref = ? AND invalid_at IS NULL", [ref]).isEmpty else {
                throw AgentError("There is no memory fact with that id.")
            }
            var log = try SyncLogWriter(db, now: at)
            log?.byUser = true
            try db.execute("UPDATE standalone_memory_claims SET pinned = ? WHERE ref = ?", [Int64(pinned ? 1 : 0), ref])
            try log?.set(SyncLog.memoryClaim, ref, [("pinned", Int64(pinned ? 1 : 0))], rowAgent: nil)
            try log?.save()
        }
    }

    // MARK: Notes the person writes

    /// The longest note the Mac keeps by default (`memory.noteMaxLength`). IronPetKit cannot reach the Mac's `MemoryNote.clean`, so the
    /// phone applies its length and shape rules, but not the check for keys and tokens.
    public static let noteMaxLength = 240

    /// A note as one line: comment markers and a list marker removed, runs of whitespace as one space. Throws for an empty note and
    /// for one over `noteMaxLength`, with a sentence the screen shows as it is.
    public static func cleanNote(_ raw: String) throws -> String {
        var text = raw.replacingOccurrences(of: "<!--", with: "").replacingOccurrences(of: "-->", with: "")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        for marker in ["- ", "* "] where text.hasPrefix(marker) { text.removeFirst(marker.count) }
        guard !text.isEmpty else { throw AgentError("Write a note first.") }
        guard text.count <= noteMaxLength else { throw AgentError("A note is one line of at most \(noteMaxLength) characters.") }
        return text
    }

    private static func sameNote(_ a: String, _ b: String) -> Bool {
        a.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == b.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Adds a note as the last fact of a page, and logs it as the user's. Returns the new fact's ref. A note whose text is on the page
    /// already (ignoring case and spaces at the ends) throws, and so does a page that is not here. Unlike `write`, it keeps every other
    /// fact of the page.
    @discardableResult
    public func add(note raw: String, toPage id: String) throws -> String {
        let text = try Self.cleanNote(raw)
        let at = now()
        return try database.write { db in
            guard let entity = try Self.resolve(id, db) else { throw AgentError("There is no memory page with that id.") }
            return try Self.appendNote(text, to: entity, at: at, db)
        }
    }

    /// Adds a note to the page with this title, which it makes as a topic page when there is none. Returns the page's id and the new
    /// fact's ref.
    @discardableResult
    public func add(note raw: String, title: String) throws -> (page: String, claim: String) {
        let text = try Self.cleanNote(raw)
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AgentError("Give the page a title.") }
        let at = now()
        return try database.write { db in
            // With no body, `save` only finds or makes the page and leaves its facts alone.
            let page = try Self.save(title: title, body: "", date: Self.day(at), replace: false, db, now: at)
            return (page, try Self.appendNote(text, to: page, at: at, db))
        }
    }

    private static func appendNote(_ text: String, to entity: String, at: Date, _ db: Database.Connection) throws -> String {
        let held = try db.rows("SELECT text FROM standalone_memory_claims WHERE entity = ? AND invalid_at IS NULL", [entity]).compactMap { $0[0] as? String }
        guard !held.contains(where: { sameNote($0, text) }) else { throw AgentError("That note is already on this page.") }
        var log = try SyncLogWriter(db, now: at)
        log?.byUser = true
        let ref = try addClaim(text, to: entity, date: day(at), pinned: false, node: log?.node, byUser: true, db, log: &log)
        try log?.save()
        return ref
    }

    /// Changes the text of a fact the way the Mac's `editClaim` does: the old fact is forgotten and a new one with the new text is added
    /// to the same page, keeping the pinned state, both logged as the user's. Returns the new fact's ref, or the old one when the text
    /// did not change. A text another fact of the page has throws.
    @discardableResult
    public func edit(claim ref: String, to raw: String) throws -> String {
        let text = try Self.cleanNote(raw)
        let at = now()
        return try database.write { db in
            guard let old = try db.rows("SELECT entity, text, pinned FROM standalone_memory_claims WHERE ref = ? AND invalid_at IS NULL", [ref]).first,
                  let entity = old[0] as? String, let oldText = old[1] as? String else {
                throw AgentError("There is no memory fact with that id.")
            }
            if text == oldText { return ref }
            let others = try db.rows("SELECT text FROM standalone_memory_claims WHERE entity = ? AND ref != ? AND invalid_at IS NULL", [entity, ref])
                .compactMap { $0[0] as? String }
            guard !others.contains(where: { Self.sameNote($0, text) }) else { throw AgentError("That note is already on this page.") }
            var log = try SyncLogWriter(db, now: at)
            log?.byUser = true
            try db.execute("UPDATE standalone_memory_claims SET invalid_at = ? WHERE ref = ?", [at.timeIntervalSince1970, ref])
            try log?.delete(SyncLog.memoryClaim, ref)
            let new = try Self.addClaim(text, to: entity, date: Self.day(at), pinned: (old[2] as? Int64 ?? 0) != 0, node: log?.node, byUser: true, db, log: &log)
            try log?.save()
            return new
        }
    }

    // MARK: Writing

    /// The id of a page made from a title: `topic:` and the title normalized as the Mac's `EntityMatcher.normalize` does, so the same
    /// title names the same page on both.
    static func pageID(_ title: String) -> String { "topic:" + normalize(title) }

    /// Lowercased, without spaces or punctuation at the ends, and with each run of whitespace as one space.
    static func normalize(_ text: String) -> String {
        text.lowercased().trimmingCharacters(in: CharacterSet.whitespaces.union(.punctuationCharacters))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The facts of a text: each non-empty line, trimmed, once.
    static func facts(_ body: String) -> [String] {
        var seen = Set<String>()
        return body.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// Saves a page inside a write, and logs it. `replace` forgets the facts that are not in `body`; without it the facts are added to
    /// what the page holds, as an import of two pages with one title does. `legacy` is a pre-616 id to keep as a second name. Returns
    /// the page's id.
    @discardableResult
    static func save(title: String, body: String, date: String, replace: Bool, legacy: String? = nil, _ db: Database.Connection,
                     now: Date) throws -> String {
        let normalized = normalize(title)
        // A page whose name is this title, or the page this title would make: a page renamed on another device keeps its id.
        let existing = try db.rows("SELECT id, name FROM standalone_memory_entities ORDER BY rowid")
            .first { ($0[1] as? String).map(normalize) == normalized || (!normalized.isEmpty && ($0[0] as? String) == pageID(title)) }?
            .first as? String
        var log = try SyncLogWriter(db, now: now)
        log?.agent = .default
        let id: String
        if let existing {
            id = existing
        } else {
            let ref = try newRef("page", db)
            id = normalized.isEmpty ? "topic:" + ref : pageID(title)
            let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
            try db.execute("""
                INSERT INTO standalone_memory_entities(id, type, name, aliases, identifiers, mentions, ref, sources) VALUES(?, 'topic', ?, '', '', 0, ?, '')
                """, [id, name, ref])
            try log?.set(SyncLog.memoryEntity, id, [("type", "topic"), ("name", name), ("aliases", ""), ("identifiers", ""),
                                                     ("mentions", Int64(0)), ("ref", ref), ("sources", "")], rowAgent: nil)
        }
        let lines = facts(body)
        let held = try db.rows("SELECT ref, text FROM standalone_memory_claims WHERE entity = ? AND invalid_at IS NULL ORDER BY rowid", [id])
            .compactMap { row -> (ref: String, lines: [String])? in
                guard let ref = row[0] as? String, let text = row[1] as? String else { return nil }
                // A fact from another device may hold several lines or spaces at its ends; it stays while each of its lines does.
                return (ref, facts(text))
            }
        if replace {
            for claim in held where !claim.lines.allSatisfy(lines.contains) {
                try db.execute("UPDATE standalone_memory_claims SET invalid_at = ? WHERE ref = ?", [now.timeIntervalSince1970, claim.ref])
                try log?.delete(SyncLog.memoryClaim, claim.ref)
            }
        }
        let node = log?.node
        for text in lines where !held.contains(where: { $0.lines.contains(text) }) {
            try addClaim(text, to: id, date: date, node: node, db, log: &log)
        }
        if let legacy {
            try db.execute("INSERT OR IGNORE INTO standalone_memory_ids(legacy, entity) VALUES(?, ?)", [legacy, id])
        }
        try log?.save()
        return id
    }

    /// Adds a fact to a page and logs it. A fact is appended to its page once, as on the Mac, and its own fields take their version from
    /// the append.
    @discardableResult
    private static func addClaim(_ text: String, to id: String, date: String, pinned: Bool = false, node: String?, byUser: Bool = false,
                                 _ db: Database.Connection, log: inout SyncLogWriter?) throws -> String {
        let ref = try newRef("claim", db)
        let agent = byUser ? nil : node.map { SyncLog.agentRecordID(AgentID.default.rawValue, node: $0) }
        try db.execute("""
            INSERT INTO standalone_memory_claims(ref, entity, text, date, sources, pinned, node_id, agent_id) VALUES(?, ?, ?, ?, '', ?, ?, ?)
            """, [ref, id, text, date, Int64(pinned ? 1 : 0), node, agent])
        guard var writer = log else { return ref }
        let fields: [(String, Database.Value)] = [("entity", id), ("date", date), ("sources", ""), ("pinned", Int64(pinned ? 1 : 0))]
        var object = Dictionary(uniqueKeysWithValues: fields)
        object["text"] = text
        let value = SyncLog.json(object)
        let version = try writer.log(.append, SyncLog.memoryEntity, id, field: "claims", entry: ref, value: value, rowAgent: nil)
        try writer.store("\(SyncLog.memoryEntity).claims", ref, "entry", version, value)
        for (field, value) in fields { try writer.store(SyncLog.memoryClaim, ref, field, version, SyncLog.json(value)) }
        log = writer
        return ref
    }

    // MARK: The user's page

    /// The id and built-in name of the page about the user, the same as the Mac's.
    static let mePage = "me"
    private static let meName = "About me"

    /// Saves what the user said about themselves as facts of the `me` page, which the Mac keeps too. Each fact starts with its
    /// question's lead (`AboutYouQuestion.memoryLead`), so a changed answer replaces the fact of the earlier one. Returns how many
    /// facts are on the page for these answers, or nil when the database refused the write.
    public func saveAboutYou(_ facts: [(lead: String, fact: String)]) -> Int? {
        if let reason = database.unavailableReason {
            NSLog("ironpet: cannot save the About you answers: \(reason)")
            return nil
        }
        let at = now()
        do {
            return try database.write { db in
                var log = try SyncLogWriter(db, now: at)
                log?.agent = .default
                try Self.ensureMe(db, log: &log)
                let held = try db.rows("SELECT ref, text FROM standalone_memory_claims WHERE entity = ? AND invalid_at IS NULL ORDER BY rowid", [Self.mePage])
                    .compactMap { row -> (ref: String, text: String)? in
                        guard let ref = row[0] as? String, let text = row[1] as? String else { return nil }
                        return (ref, text)
                    }
                var count = 0
                for (lead, fact) in facts {
                    let same = held.first { $0.text == fact }
                    for old in held where old.text != fact && old.text.hasPrefix(lead + ":") {
                        try db.execute("UPDATE standalone_memory_claims SET invalid_at = ? WHERE ref = ?", [at.timeIntervalSince1970, old.ref])
                        try log?.delete(SyncLog.memoryClaim, old.ref)
                    }
                    if same == nil {
                        try Self.addClaim(fact, to: Self.mePage, date: Self.day(at), node: log?.node, db, log: &log)
                    }
                    count += 1
                }
                try log?.save()
                return count
            }
        } catch {
            NSLog("ironpet: cannot save the About you answers: \(error.localizedDescription)")
            return nil
        }
    }

    /// Makes the `me` page when this phone has none, with the Mac's name and aliases for it. A phone that paired with a Mac first has the
    /// Mac's page already, and keeps its name.
    private static func ensureMe(_ db: Database.Connection, log: inout SyncLogWriter?) throws {
        guard try db.rows("SELECT 1 FROM standalone_memory_entities WHERE id = ?", [mePage]).isEmpty else { return }
        let ref = try newRef("page", db)
        let aliases = "me\nabout me"
        try db.execute("""
            INSERT INTO standalone_memory_entities(id, type, name, aliases, identifiers, mentions, ref, sources) VALUES(?, 'me', ?, ?, '', 0, ?, '')
            """, [mePage, meName, aliases, ref])
        try log?.set(SyncLog.memoryEntity, mePage, [("type", "me"), ("name", meName), ("aliases", aliases), ("identifiers", ""),
                                                    ("mentions", Int64(0)), ("ref", ref), ("sources", "")], rowAgent: nil)
    }

    /// Moves the facts of the pages "About me: <question>" that earlier versions wrote into the `me` page, and deletes those pages. A
    /// fact moves by setting its `entity`, as the Mac's page merge does, so a delete of the page on another device does not take it down
    /// (the rule for deletes: a fact deletes with its page only while it is still on it). Returns how many facts moved.
    @discardableResult
    public func moveAboutMePages() -> Int {
        let at = now()
        do {
            return try database.write { db in
                let pages = try db.rows("SELECT id FROM standalone_memory_entities WHERE type = 'topic' AND lower(name) LIKE 'about me: %' ORDER BY rowid")
                    .compactMap { $0[0] as? String }
                guard !pages.isEmpty else { return 0 }
                var log = try SyncLogWriter(db, now: at)
                log?.agent = .default
                try Self.ensureMe(db, log: &log)
                var moved = 0
                for page in pages {
                    for row in try db.rows("SELECT ref FROM standalone_memory_claims WHERE entity = ? AND invalid_at IS NULL", [page]) {
                        guard let ref = row[0] as? String else { continue }
                        try db.execute("UPDATE standalone_memory_claims SET entity = ? WHERE ref = ?", [Self.mePage, ref])
                        try log?.set(SyncLog.memoryClaim, ref, [("entity", Self.mePage)], rowAgent: nil)
                        moved += 1
                    }
                    try db.execute("UPDATE standalone_memory_claims SET invalid_at = ? WHERE entity = ? AND invalid_at IS NULL", [at.timeIntervalSince1970, page])
                    try db.execute("DELETE FROM standalone_memory_entities WHERE id = ?", [page])
                    try log?.delete(SyncLog.memoryEntity, page)
                }
                try log?.save()
                return moved
            }
        } catch {
            NSLog("ironpet: cannot move the About me pages: \(error.localizedDescription)")
            return 0
        }
    }

    /// Imports a page of `standalone-memory.json` once: a page whose old id is known already is skipped.
    static func importPage(_ page: LocalMemoryPage, _ db: Database.Connection) throws {
        guard try db.rows("SELECT 1 FROM standalone_memory_ids WHERE legacy = ?", [page.id]).isEmpty else { return }
        try save(title: page.title, body: page.body, date: "", replace: false, legacy: page.id, db, now: Date())
    }

    /// Migration 616: each page of `standalone_memory` becomes a page with one fact per line, keeps its old id as a second name, and
    /// its `memory_page` record is logged as deleted, so a peer that had it drops it too. The old table goes.
    static func migratePages(_ db: Database.Connection) throws {
        let rows = try db.rows("SELECT id, title, body FROM standalone_memory ORDER BY rowid")
        let now = Date()
        for row in rows {
            guard let id = row[0] as? String, let title = row[1] as? String, let body = row[2] as? String else { continue }
            try save(title: title, body: body, date: "", replace: false, legacy: id, db, now: now)
            guard var log = try SyncLogWriter(db, now: now) else { continue }
            log.agent = .default
            try log.delete(SyncLog.memoryPage, id)
            try log.save()
        }
        try db.execute("DROP TABLE standalone_memory")
    }

    /// The page an id names: the page's own id, its ref, or its id before migration 616. Nil when no stored page has it.
    static func resolve(_ id: String, _ db: Database.Connection) throws -> String? {
        let rows = try db.rows("""
            SELECT id FROM standalone_memory_entities WHERE id = ?1 OR ref = ?1
            UNION ALL SELECT e.id FROM standalone_memory_ids i JOIN standalone_memory_entities e ON e.id = i.entity WHERE i.legacy = ?1
            """, [id])
        return rows.first?.first as? String
    }

    /// A new `page_` or `claim_` ref with 12 hex digits, as the Mac's node-safe ids have, that no page or fact here uses.
    private static func newRef(_ kind: String, _ db: Database.Connection) throws -> String {
        let digits = Array("0123456789abcdef")
        while true {
            let ref = kind + "_" + String((0..<12).map { _ in digits.randomElement()! })
            if try db.rows("SELECT 1 FROM standalone_memory_entities WHERE ref = ?1 UNION ALL SELECT 1 FROM standalone_memory_claims WHERE ref = ?1",
                           [ref]).isEmpty { return ref }
        }
    }

    /// `yyyy-MM-dd` in the phone's time zone, the day a fact was said, as the Mac dates its facts.
    static func day(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}

/// `memory_write`: only a standalone phone has it, because only there the phone owns the memory.
public struct MemoryWriteTool: AgentTool {
    let memory: LocalMemory
    public init(_ memory: LocalMemory) { self.memory = memory }
    public var name: String { "memory_write" }
    public var detail: String { "Save a fact worth keeping about the user, a person or a project as a memory page. A page with the same title is replaced." }
    public var schema: [String: AgentJSON] {
        Self.objectSchema(["title": Self.property("string", "A short page title"), "body": Self.property("string", "The text to keep")], required: ["title", "body"])
    }
    public func run(_ arguments: [String: Any]) async throws -> String {
        let title = try AgentArguments.required(arguments, "title")
        let body = try AgentArguments.required(arguments, "body")
        let id = memory.write(title: title, body: body)
        guard !id.isEmpty else { throw AgentError("The page could not be saved on the phone.") }
        return "Saved as \(id)."
    }
}
