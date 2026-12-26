#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// A dated line of what Ghost knows about an entity, with the sources that said it. A claim that stops being true keeps its row with
/// `invalidAt` set, so it leaves the page and stays in its history.
package struct MemoryClaim: Equatable, Identifiable, Codable {
    package init(
        id: Int64,
        ref: String,
        entity: String,
        text: String,
        date: String,
        sources: [String],
        invalidAt: Date?,
        pinned: Bool,
        work: Bool,
        occurredStart: String? = nil,
        occurredEnd: String? = nil
    ) {
        self.id = id
        self.ref = ref
        self.entity = entity
        self.text = text
        self.date = date
        self.sources = sources
        self.invalidAt = invalidAt
        self.pinned = pinned
        self.work = work
        self.occurredStart = occurredStart
        self.occurredEnd = occurredEnd
    }

    package let id: Int64
    /// The public `claim_<hex>` ref that agents cite. It never changes and is never reused.
    package let ref: String
    package let entity: String
    package let text: String
    /// `yyyy-MM-dd`, the day it was last said. Empty for a note a person wrote by hand.
    package let date: String
    package let sources: [String]
    /// When the claim stopped holding. Nil while it holds.
    package let invalidAt: Date?
    /// A pinned claim is never replaced, and a claim that would replace it is added beside it instead.
    package let pinned: Bool
    /// True when a note on the user's page is about current work: a project, organization, tool, issue or PR, or money. False on
    /// every other page and on notes written before the scan tagged them.
    package let work: Bool
    /// `yyyy-MM-dd`, when the event or state in this claim began (or happened, when `occurredEnd` is nil). Nil when unspecified.
    package let occurredStart: String?
    /// `yyyy-MM-dd`, when the event or state in this claim ended. Nil when unspecified or single-day / open-ended.
    package let occurredEnd: String?

    package var note: MemoryNote {
        MemoryNote(text: text, date: date.isEmpty ? nil : date, source: sources.last ?? MemoryNote.userSource)
    }
}

/// An entity's page: who or what it is, and how it is named.
package struct MemoryEntity: Equatable, Identifiable, Codable {
    package let id: String
    /// The public `page_<hex>` ref of the page. It never changes and is never reused.
    package let ref: String
    package let type: EntityType
    package let name: String
    package let aliases: [String]
    package let identifiers: [String]
    /// How many times it has come up. A new entity is a stub until it has come up `EntityMemoryStore.stubMentions` times.
    package let mentions: Int
    /// Where it was mentioned (`chat:ab12cd34`, `meeting:<folder>`), oldest first, at most `EntityMemoryStore.maxSources`.
    package var sources: [String] = []

    package var isStub: Bool { type == .person && mentions < EntityMemoryStore.stubMentions }
    package var record: EntityRecord { EntityRecord(id: id, type: type, name: name, aliases: aliases, identifiers: identifiers) }
}

/// Who the user is, as the `me` page records it: the full name, other names and display names, and email addresses.
package struct UserIdentity: Equatable {
    package init(name: String? = nil, aliases: [String] = [], identifiers: [String] = []) {
        self.name = name
        self.aliases = aliases
        self.identifiers = identifiers
    }

    /// Nil until the user's name is known.
    package var name: String?
    package var aliases: [String]
    package var identifiers: [String]

    package var isEmpty: Bool { name == nil && aliases.isEmpty && identifiers.isEmpty }
}

/// A typed link from one entity to another, such as `works_on`.
package struct MemoryLink: Equatable {
    package let type: String
    package let from: String
    package let to: String
    package let count: Int
    package let firstSeen: Date
    package let lastSeen: Date
    package let sources: [String]
}

/// One entity with its valid claims (newest first) and its links.
package struct EntityPage: Equatable {
    package let entity: MemoryEntity
    package let claims: [MemoryClaim]
    package let links: [MemoryLink]
}

/// Ghost's memory as entity pages in `ironpet.db`. An entity (the user, a person, a project) has dated claims, and links to other
/// entities. A claim that a newer one makes wrong is replaced: the old one is invalidated, not deleted, so Undo and history can show it.
/// The chat preamble, the memory tools, the learning pass and Settings all read and write through here.
@MainActor
package final class EntityMemoryStore: MemoryStore {
    /// How many times a person must come up before the preamble names them unasked, so one-off names stay out.
    package nonisolated static let stubMentions = 2
    /// How many mention sources a page keeps. The oldest drop first.
    package nonisolated static let maxSources = 20
    /// Where Export writes Markdown copies of the pages. Read at each export, so a test can point it at a temp folder.
    package nonisolated(unsafe) static var exportDirectory = Paths.root.appendingPathComponent("memory-export")

    private nonisolated static let currentLock = NSLock()
    private nonisolated(unsafe) static var storedCurrent: EntityMemoryStore?
    private nonisolated static var current: EntityMemoryStore? {
        get {
            currentLock.lock()
            defer { currentLock.unlock() }
            return storedCurrent
        }
        set {
            currentLock.lock()
            storedCurrent = newValue
            currentLock.unlock()
        }
    }

    /// The app's store when `shared` has made it, for a read off the main actor. `shared` makes it on the main actor.
    package nonisolated static var openStore: EntityMemoryStore? { current }
    /// The app's store. `AppDelegate` sets it once the database is open. A store asked for before that runs in memory.
    package static var shared: EntityMemoryStore {
        get {
            if let current { return current }
            let store = EntityMemoryStore(database: Database.open(path: nil, migrations: MemoryIndex.migrations).database)
            current = store
            return store
        }
        set { current = newValue }
    }

    package nonisolated let database: Database
    package nonisolated let index: MemoryIndex
    package var now: () -> Date = Date.init
    package var calendar = Calendar.current
    /// The agent the writes are stamped with in the claims and the change log. Set only for the length of `acting(as:_:)`.
    private var agent = AgentID.default

    package init(database: Database, index: MemoryIndex? = nil) {
        self.database = database
        self.index = index ?? MemoryIndex(database: database)
        ensureMe()
    }

    /// Where a write goes: the page it lands on and how the page is titled.
    private struct Target {
        let id: String
        let type: EntityType
        let name: String
        let identifiers: [String]
        /// The person a claim is about, for a people note.
        let person: String?
    }

    /// What a write did, as the transaction left it.
    private struct Written {
        let claim: Int64
        let removed: [MemoryClaim]
        let note: MemoryNote
        let target: Target
        let bumped: Bool
        /// True when a late-arriving text tried to replace a strictly newer claim, so the incoming fact was stored in history
        /// without invalidating the newer claim.
        var historical: Bool = false
    }

    /// A `Database.write` that logs the pages, claims and links it touched in the sync change log, in the same transaction.
    func syncedWrite<T>(_ body: (Database.Connection) throws -> T) throws -> T {
        let agent = agent
        return try database.write { db in
            let value = try body(db)
            try SyncLog.record(db, agent: agent, now: now())
            return value
        }
    }

    /// Runs `body` with its writes stamped as `agent`'s. The store is on the main actor, so no other write runs in between.
    package func acting<T>(as agent: AgentID, _ body: () -> T) -> T {
        let previous = self.agent
        self.agent = agent
        defer { self.agent = previous }
        return body()
    }

    // MARK: Reading

    /// Every entity, the user's page first, then people, projects and the rest by name.
    package nonisolated func entities() -> [MemoryEntity] {
        let rows = (try? database.read { try Self.entityRows($0) }) ?? []
        return rows.sorted { a, b in
            if (a.type == .me) != (b.type == .me) { return a.type == .me }
            if a.type.sortRank != b.type.sortRank { return a.type.sortRank < b.type.sortRank }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    /// The pages the Memory section lists: one with a valid fact, or a page that was mentioned and is not a stub. The inbox links names
    /// to these. It is one read of the entities and one of the pages that hold a fact, so it stays cheap with hundreds of pages.
    package func linkablePages() -> [MemoryEntity] {
        (try? database.read { db in
            let withFacts = Set(try db.rows("SELECT DISTINCT entity FROM memory_claims WHERE invalid_at IS NULL").compactMap { $0[0] as? String })
            return try Self.entityRows(db).filter { withFacts.contains($0.id) || (!$0.sources.isEmpty && !$0.isStub) }
        }) ?? []
    }

    /// Every entity's record, for the matcher.
    private nonisolated func records() -> [EntityRecord] {
        ((try? database.read { try Self.entityRows($0) }) ?? []).map(\.record)
    }

    /// The valid claims of one entity, newest first.
    package nonisolated func claims(of entity: String) -> [MemoryClaim] {
        (try? database.read { try Self.claims($0, where: "entity = ? AND invalid_at IS NULL", [entity]) }) ?? []
    }

    /// The claims of one entity that stopped holding, newest first. They are what Undo and the history show.
    package func history(of entity: String) -> [MemoryClaim] {
        (try? database.read { try Self.claims($0, where: "entity = ? AND invalid_at IS NOT NULL", order: "invalid_at DESC, id DESC", [entity]) }) ?? []
    }

    /// A page by name, alias or identifier. Ambiguous or unknown names are refused rather than guessed.
    /// The page with this `page_` ref, the same page `page(_:)` gives for its name.
    package func page(ref: String) -> EntityPage? {
        guard let entity = entities().first(where: { $0.ref == ref }) else { return nil }
        return EntityPage(entity: entity, claims: claims(of: entity.id), links: links(of: entity.id))
    }

    package func page(_ name: String) -> Result<EntityPage, MemoryError> {
        switch EntityMatcher.match(name: name, identifiers: [name], in: records()) {
        case .found(let id):
            guard let entity = entities().first(where: { $0.id == id }) else { return .failure(MemoryError(message: "no page named \(name)")) }
            return .success(EntityPage(entity: entity, claims: claims(of: id), links: links(of: id)))
        case .none:
            return .failure(MemoryError(message: "no page named \(name) yet"))
        case .ambiguous(let ids):
            return .failure(MemoryError(message: "more than one page matches \(name): \(names(ids).joined(separator: ", ")). Say which."))
        }
    }

    /// The links of one entity, in either direction, optionally of one type.
    package func links(_ name: String, type: String?) -> Result<[MemoryLink], MemoryError> {
        switch page(name) {
        case .failure(let failure): return .failure(failure)
        case .success(let page):
            return .success(links(of: page.entity.id).filter { type == nil || $0.type == type })
        }
    }

    private func links(of entity: String) -> [MemoryLink] {
        (try? database.read {
            try $0.rows("""
                SELECT type, from_entity, to_entity, count, first_seen, last_seen, sources FROM memory_links
                WHERE from_entity = ? OR to_entity = ? ORDER BY last_seen DESC
                """, [entity, entity]).compactMap(Self.link)
        }) ?? []
    }

    private nonisolated func names(_ ids: [String]) -> [String] {
        let all = entities()
        return ids.map { id in all.first { $0.id == id }?.name ?? id }
    }

    // MARK: Writing

    package func replace(_ replacing: [String], with raw: String, scope: MemoryScope, person: String? = nil, project: ProjectKey? = nil,
                         entity: String? = nil, source: String, reason: String? = nil, changeSource: String? = nil) -> Result<MemoryNote, MemoryError> {
        replace(replacing, with: raw, scope: scope, person: person, project: project, entity: entity, source: source, reason: reason,
                changeSource: changeSource, pin: false, work: nil, occurredStart: nil, occurredEnd: nil, statedAt: nil)
    }

    /// `replace`, as the scan writes a note. `pin` pins the claim, unless the user unpinned or edited that fact (`isUnpinned`). `work`
    /// tags it as about current work or not; nil leaves the tag of a claim that is already there, and a new claim untagged.
    /// `occurredStart` / `occurredEnd` record when the event or state happened (`yyyy-MM-dd`), separate from `date` (when it was stated).
    /// `statedAt` is the incoming text's timestamp (defaults to `now()`): if `replacing` targets a claim whose stated `date` is strictly
    /// newer than `statedAt`, that newer claim is kept active and the incoming fact is recorded in history instead of overwriting it.
    package func replace(_ replacing: [String], with raw: String, scope: MemoryScope, person: String? = nil, project: ProjectKey? = nil,
                         entity: String? = nil, source: String, reason: String? = nil, changeSource: String? = nil,
                         pin: Bool = false, work: Bool? = nil, occurredStart: String? = nil, occurredEnd: String? = nil,
                         statedAt: Date? = nil) -> Result<MemoryNote, MemoryError> {
        let text: String
        switch MemoryNote.clean(raw) {
        case .success(let cleaned): text = cleaned
        case .failure(let rejection): return .failure(MemoryError(message: rejection.message))
        }
        let target: Target
        switch resolve(scope, person: person, project: project, entity: entity) {
        case .success(let found): target = found
        case .failure(let failure): return .failure(failure)
        }
        let at = now()
        let stated = statedAt ?? at
        let day = MemoryNote.day(stated, calendar: calendar)
        let occurred = MemoryNote.cleanOccurred(start: occurredStart, end: occurredEnd)
        let key = MemoryNote.normalized(text)
        let old = Set(replacing.map(MemoryNote.normalized).filter { !$0.isEmpty && $0 != key })
        // A claim is named by its text or by its `claim_` ref, which the digest prompt lists.
        let refs = Set(replacing.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { $0.hasPrefix("claim_") })
        let reason = MemoryNote.cleanReason(reason)
        let outcome: Result<Written, MemoryError>
        do {
            outcome = try syncedWrite { db -> Result<Written, MemoryError> in
                let valid = try Self.claims(db, where: "entity = ? AND invalid_at IS NULL", [target.id])
                let matched = valid.filter { !$0.pinned && (old.contains(MemoryNote.normalized($0.text)) || refs.contains($0.ref.lowercased())) }
                // Refused before anything is written, so a refusal leaves no page, mention or claim behind.
                guard matched.count <= MemoryNote.maxForget else {
                    return .failure(MemoryError(message: "a note may replace at most \(MemoryNote.maxForget) others; \(matched.count) match"))
                }
                let newer = matched.filter { MemoryNote.isDay($0.date) && MemoryNote.isDay(day) && $0.date > day }
                let removed = matched.filter { !(MemoryNote.isDay($0.date) && MemoryNote.isDay(day) && $0.date > day) }
                try Self.ensureEntity(db, target)
                try db.execute("UPDATE memory_entities SET mentions = mentions + 1 WHERE id = ?", [target.id])
                try Self.addSource(db, target.id, source)
                // Late-arrival guard: a proposal from older text must never overwrite a claim whose stated date is strictly newer.
                // Keep the newer claim active and store the incoming older fact as an already-invalidated historical claim.
                if !newer.isEmpty {
                    let existing = valid.first(where: { MemoryNote.normalized($0.text) == key })
                    if let existing {
                        return .success(Written(claim: existing.id, removed: [], note: MemoryNote(text: existing.text, date: day, source: source),
                                                target: target, bumped: true, historical: true))
                    }
                    try db.execute("INSERT INTO memory_claims(entity, text, date, sources, invalid_at, pinned, work, ref, occurred_start, occurred_end, node_id, agent_id) VALUES(?, ?, ?, ?, ?, 0, ?, ?, ?, ?, ?, ?)",
                                   [target.id, text, day, source, at.timeIntervalSince1970, work == true ? 1 : 0, try Self.reference(.claim, db),
                                    occurred.start, occurred.end] + Provenance.current(db, agent: agent).columns)
                    let claim = try Self.lastID(db)
                    return .success(Written(claim: claim, removed: [], note: MemoryNote(text: text, date: day, source: source),
                                            target: target, bumped: false, historical: true))
                }
                // The same fact again: its claim moves to the newer stated day and gains the source, and no second copy is added. Older
                // claims it makes wrong are still invalidated.
                if let same = valid.first(where: { MemoryNote.normalized($0.text) == key }) {
                    let latestDay = (MemoryNote.isDay(same.date) && MemoryNote.isDay(day) && same.date > day) ? same.date : day
                    let nextStart = occurred.start ?? same.occurredStart
                    let nextEnd = occurred.end ?? same.occurredEnd
                    try db.execute("UPDATE memory_claims SET date = ?, sources = ?, occurred_start = ?, occurred_end = ? WHERE id = ?",
                                   [latestDay, Self.joined(Self.merged(same.sources, [source])), nextStart, nextEnd, same.id])
                    try Self.tag(db, same, pin: pin, work: work, also: text)
                    for stale in removed {
                        try db.execute("UPDATE memory_claims SET invalid_at = ? WHERE id = ?", [at.timeIntervalSince1970, stale.id])
                    }
                    return .success(Written(claim: same.id, removed: removed, note: MemoryNote(text: same.text, date: latestDay, source: source),
                                            target: target, bumped: true))
                }
                // The same fact in other words: the claim already on this page moves to the newer stated day and gains the source, and
                // its text stays. Only valid, unpinned claims that this call does not replace count, so a pinned note is never touched.
                let replacedIDs = Set(removed.map(\.id))
                let candidates = valid.filter { !$0.pinned && !replacedIDs.contains($0.id) }
                if let near = NearDuplicate.best(for: text, in: candidates, text: \.text) {
                    let latestDay = (MemoryNote.isDay(near.date) && MemoryNote.isDay(day) && near.date > day) ? near.date : day
                    let nextStart = occurred.start ?? near.occurredStart
                    let nextEnd = occurred.end ?? near.occurredEnd
                    try db.execute("UPDATE memory_claims SET date = ?, sources = ?, occurred_start = ?, occurred_end = ? WHERE id = ?",
                                   [latestDay, Self.joined(Self.merged(near.sources, [source])), nextStart, nextEnd, near.id])
                    try Self.tag(db, near, pin: pin, work: work, also: text)
                    for stale in removed {
                        try db.execute("UPDATE memory_claims SET invalid_at = ? WHERE id = ?", [at.timeIntervalSince1970, stale.id])
                    }
                    return .success(Written(claim: near.id, removed: removed, note: MemoryNote(text: near.text, date: latestDay, source: source),
                                            target: target, bumped: true))
                }
                let pinned = try pin && !Self.isUnpinned(db, entity: target.id, text)
                try db.execute("INSERT INTO memory_claims(entity, text, date, sources, invalid_at, pinned, work, ref, occurred_start, occurred_end, node_id, agent_id) VALUES(?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, ?, ?)",
                               [target.id, text, day, source, pinned ? 1 : 0, work == true ? 1 : 0, try Self.reference(.claim, db),
                                occurred.start, occurred.end] + Provenance.current(db, agent: agent).columns)
                let claim = try Self.lastID(db)
                for stale in removed {
                    try db.execute("UPDATE memory_claims SET invalid_at = ? WHERE id = ?", [at.timeIntervalSince1970, stale.id])
                }
                return .success(Written(claim: claim, removed: removed, note: MemoryNote(text: text, date: day, source: source),
                                        target: target, bumped: false))
            }
        } catch {
            return .failure(MemoryError(message: "could not save the note: \(error.localizedDescription)"))
        }
        switch outcome {
        case .failure(let failure):
            return .failure(failure)
        case .success(let written):
            if written.historical {
                return .success(written.note)
            }
            if written.bumped {
                // The same fact again is not a change, but each older claim it removed is logged as a forget, so Undo can bring it back.
                for stale in written.removed {
                    index.record(at: at, file: written.target.id, section: written.target.person, action: .forgot, note: stale.note.line,
                                 previous: String(stale.id), source: changeSource ?? source, claim: stale.id, reason: reason)
                    index.removeClaim(stale.id)
                }
            } else {
                let previous = written.removed.isEmpty ? nil : Self.joined(written.removed.map { String($0.id) })
                index.record(at: at, file: written.target.id, section: written.target.person, action: written.removed.isEmpty ? .added : .replaced,
                             note: written.note.line, previous: previous, source: changeSource ?? source, claim: written.claim, reason: reason)
                index.indexClaim(written.claim, title: Self.title(written.target), text: written.note.text, at: at)
                written.removed.forEach { index.removeClaim($0.id) }
            }
            return .success(written.note)
        }
    }

    /// The hourly merge pass: one claim takes the place of several on one page. Every named claim must be valid and unpinned, or nothing
    /// changes. The merged claims stay in the page's history, so Undo brings them back.
    package func merge(_ entity: String, replacing ids: [Int64], with raw: String, source: String) -> Result<MemoryNote, MemoryError> {
        let text: String
        switch MemoryNote.clean(raw) {
        case .success(let cleaned): text = cleaned
        case .failure(let rejection): return .failure(MemoryError(message: rejection.message))
        }
        guard Set(ids).count >= 2, let page = entities().first(where: { $0.id == entity }) else {
            return .failure(MemoryError(message: "a merge needs a page and two or more claims"))
        }
        let at = now()
        let day = MemoryNote.day(at, calendar: calendar)
        let wanted = Set(ids)
        let outcome: Result<(claim: Int64, merged: [MemoryClaim]), MemoryError>
        do {
            outcome = try syncedWrite { db -> Result<(claim: Int64, merged: [MemoryClaim]), MemoryError> in
                let valid = try Self.claims(db, where: "entity = ? AND invalid_at IS NULL", [entity])
                let merged = valid.filter { wanted.contains($0.id) }
                guard merged.count == wanted.count, merged.allSatisfy({ !$0.pinned }) else {
                    return .failure(MemoryError(message: "some of those claims are pinned or no longer hold"))
                }
                let sources = merged.reduce([String]()) { Self.merged($0, $1.sources) }
                // One personal fact among them makes the merged note personal, so a reader that leaves work notes out keeps it.
                let work = merged.allSatisfy(\.work)
                try db.execute("INSERT INTO memory_claims(entity, text, date, sources, invalid_at, pinned, work, ref, node_id, agent_id) VALUES(?, ?, ?, ?, NULL, 0, ?, ?, ?, ?)",
                               [entity, text, day, Self.joined(sources), work ? 1 : 0, try Self.reference(.claim, db)] + Provenance.current(db, agent: agent).columns)
                let claim = try Self.lastID(db)
                for old in merged { try db.execute("UPDATE memory_claims SET invalid_at = ? WHERE id = ?", [at.timeIntervalSince1970, old.id]) }
                return .success((claim, merged))
            }
        } catch {
            return .failure(MemoryError(message: "could not merge the claims: \(error.localizedDescription)"))
        }
        switch outcome {
        case .failure(let failure):
            return .failure(failure)
        case .success(let written):
            let target = Target(id: entity, type: page.type, name: page.name, identifiers: page.identifiers,
                                person: page.type == .person ? page.name : nil)
            index.record(at: at, file: entity, section: target.person, action: .replaced, note: MemoryNote(text: text, date: day, source: source).line,
                         previous: Self.joined(written.merged.map { String($0.id) }), source: source, claim: written.claim)
            index.indexClaim(written.claim, title: Self.title(target), text: text, at: at)
            written.merged.forEach { index.removeClaim($0.id) }
            return .success(MemoryNote(text: text, date: day, source: source))
        }
    }

    /// What `mergePages` did.
    package struct PageMerge: Equatable {
        package struct Merged: Equatable {
            package let name: String
            /// The valid facts that moved.
            package let facts: Int
            package let links: Int
        }

        package let kept: MemoryEntity
        package let merged: [Merged]
        /// How many valid facts the kept page has now.
        package let facts: Int
    }

    /// Merges pages of one type into `keep`, in one transaction, so a failure leaves every page as it was. Every claim moves with its
    /// text, date, sources, ref, pin and provenance (earlier facts too, so the history follows). Links are repointed at `keep`, and a
    /// link that would join `keep` to itself is dropped. Each merged page's name and aliases become aliases of `keep`, so a later note
    /// about that name lands there. The merged pages are deleted. This cannot be undone. Each of `others` and `keep` is a page id, a
    /// `page_` ref, or a name or alias that is not ambiguous.
    package func mergePages(_ others: [String], into keep: String) -> Result<PageMerge, MemoryError> {
        let all = entities()
        func find(_ key: String) -> Result<MemoryEntity, MemoryError> {
            if let page = all.first(where: { $0.id == key || $0.ref == key }) { return .success(page) }
            switch EntityMatcher.match(name: key, identifiers: [key], in: all.map(\.record)) {
            case .found(let id): return all.first { $0.id == id }.map { .success($0) } ?? .failure(MemoryError(message: "no page named \(key)"))
            case .none: return .failure(MemoryError(message: "no page named \(key)"))
            case .ambiguous(let ids): return .failure(MemoryError(message: "more than one page matches \(key): \(names(ids).joined(separator: ", ")). Say which."))
            }
        }
        let kept: MemoryEntity
        switch find(keep) {
        case .success(let page): kept = page
        case .failure(let failure): return .failure(failure)
        }
        var pages: [MemoryEntity] = []
        for key in others {
            switch find(key) {
            case .failure(let failure): return .failure(failure)
            case .success(let page):
                if page.id != kept.id, !pages.contains(where: { $0.id == page.id }) { pages.append(page) }
            }
        }
        guard !pages.isEmpty else { return .failure(MemoryError(message: "name at least one other page to merge into \(kept.name)")) }
        guard !pages.contains(where: { $0.type == .me }) else {
            return .failure(MemoryError(message: "the page about the user cannot be merged into another page"))
        }
        // A person page that is the user merges into the user's page. Nothing else does.
        if kept.type == .me {
            if let other = pages.first(where: { $0.type != .person }) {
                return .failure(MemoryError(message: "\(other.name) is a \(other.type.label.lowercased()) page; only person pages merge into the user's page"))
            }
        } else if let other = pages.first(where: { $0.type != kept.type }) {
            return .failure(MemoryError(message: "\(other.name) is a \(other.type.label.lowercased()) page and \(kept.name) is a \(kept.type.label.lowercased()) page; only pages of one type merge"))
        }
        do {
            let outcome = try syncedWrite { db -> (merged: [PageMerge.Merged], moved: [Int64]) in
                var aliases = kept.aliases
                var identifiers = kept.identifiers
                var mentions = kept.mentions
                var mentionSources = kept.sources
                var merged: [PageMerge.Merged] = []
                var moved: [Int64] = []
                for page in pages {
                    let valid = try db.rows("SELECT id FROM memory_claims WHERE entity = ? AND invalid_at IS NULL", [page.id]).compactMap { $0[0] as? Int64 }
                    moved += valid
                    try db.execute("UPDATE memory_claims SET entity = ? WHERE entity = ?", [kept.id, page.id])
                    try db.execute("UPDATE OR IGNORE memory_unpinned SET entity = ? WHERE entity = ?", [kept.id, page.id])
                    try db.execute("DELETE FROM memory_unpinned WHERE entity = ?", [page.id])
                    try db.execute("UPDATE memory_changes SET file = ? WHERE file = ?", [kept.id, page.id])
                    try db.execute("UPDATE memory_changes SET previous = ? WHERE action = 'moved' AND previous = ?", [kept.id, page.id])
                    let links = try db.rows("""
                        SELECT type, from_entity, to_entity, count, first_seen, last_seen, sources FROM memory_links
                        WHERE from_entity = ? OR to_entity = ?
                        """, [page.id, page.id]).compactMap(Self.link)
                    try db.execute("DELETE FROM memory_links WHERE from_entity = ? OR to_entity = ?", [page.id, page.id])
                    var linked = 0
                    for link in links {
                        let from = link.from == page.id ? kept.id : link.from
                        let to = link.to == page.id ? kept.id : link.to
                        guard from != to else { continue }
                        linked += 1
                        if let row = try db.rows("SELECT count, first_seen, last_seen, sources FROM memory_links WHERE from_entity = ? AND to_entity = ? AND type = ?",
                                                 [from, to, link.type]).first {
                            let sources = Self.merged(Self.lines(row[3] as? String), link.sources)
                            try db.execute("UPDATE memory_links SET count = ?, first_seen = ?, last_seen = ?, sources = ? WHERE from_entity = ? AND to_entity = ? AND type = ?",
                                           [(row[0] as? Int64 ?? 0) + Int64(link.count),
                                            min(row[1] as? Double ?? 0, link.firstSeen.timeIntervalSince1970),
                                            max(row[2] as? Double ?? 0, link.lastSeen.timeIntervalSince1970),
                                            Self.joined(sources), from, to, link.type])
                        } else {
                            try db.execute("INSERT INTO memory_links(from_entity, to_entity, type, first_seen, last_seen, count, sources) VALUES(?, ?, ?, ?, ?, ?, ?)",
                                           [from, to, link.type, link.firstSeen.timeIntervalSince1970, link.lastSeen.timeIntervalSince1970,
                                            Int64(link.count), Self.joined(link.sources)])
                        }
                    }
                    aliases = Self.merged(aliases, [page.name] + page.aliases)
                    identifiers = Self.merged(identifiers, page.identifiers)
                    mentions += page.mentions
                    mentionSources = Array(Self.merged(mentionSources, page.sources).suffix(Self.maxSources))
                    try db.execute("DELETE FROM memory_entities WHERE id = ?", [page.id])
                    merged.append(PageMerge.Merged(name: page.name, facts: valid.count, links: linked))
                }
                let own = EntityMatcher.normalize(kept.name)
                aliases.removeAll { EntityMatcher.normalize($0) == own }
                try db.execute("UPDATE memory_entities SET aliases = ?, identifiers = ?, mentions = ?, sources = ? WHERE id = ?",
                               [Self.joined(aliases), Self.joined(identifiers), Int64(mentions), Self.joined(mentionSources), kept.id])
                return (merged, moved)
            }
            // The search index titles each fact with its page, so the moved facts take the kept page's title.
            syncIndex(outcome.moved)
            guard let entity = entities().first(where: { $0.id == kept.id }) else { return .failure(MemoryError(message: "the kept page is gone")) }
            return .success(PageMerge(kept: entity, merged: outcome.merged, facts: claims(of: kept.id).count))
        } catch {
            return .failure(MemoryError(message: "could not merge the pages: \(error.localizedDescription)"))
        }
    }

    /// Records that two entities are linked, such as a person who works on a project. Each pair and type is kept once: when it comes up
    /// again its count and last-seen time move.
    @discardableResult
    package func link(from: String, to: String, type: String, source: String) -> Bool {
        let at = now().timeIntervalSince1970
        do {
            try syncedWrite { db in
                if let row = try db.rows("SELECT sources FROM memory_links WHERE from_entity = ? AND to_entity = ? AND type = ?",
                                         [from, to, type]).first {
                    let sources = Self.merged(Self.lines(row.first as? String), [source])
                    try db.execute("UPDATE memory_links SET count = count + 1, last_seen = ?, sources = ? WHERE from_entity = ? AND to_entity = ? AND type = ?",
                                   [at, Self.joined(sources), from, to, type])
                } else {
                    try db.execute("INSERT INTO memory_links(from_entity, to_entity, type, first_seen, last_seen, count, sources) VALUES(?, ?, ?, ?, ?, 1, ?)",
                                   [from, to, type, at, at, source])
                }
            }
            return true
        } catch {
            return false
        }
    }

    /// An entity a reflection pass saw: a name, its type, other names it goes by, and keys such as an email address.
    package struct SeenEntity: Equatable {
        package init(name: String, type: EntityType, aliases: [String] = [], identifiers: [String] = []) {
            self.name = name
            self.type = type
            self.aliases = aliases
            self.identifiers = identifiers
        }

        package var name: String
        package var type: EntityType
        package var aliases: [String]
        package var identifiers: [String]
    }

    /// Records that an entity came up in `source`, with no fact. A known name, alias or identifier finds its page; otherwise a page is
    /// made. A new alias or identifier is added to the page, and a source the page does not have yet counts as one more mention. A work
    /// item, the user's own page, and a name that fits more than one page of the type are refused. Returns the page's id.
    @discardableResult
    package func noteMention(_ seen: SeenEntity, source: String) -> Result<String, MemoryError> {
        guard seen.type != .me, !WorkItemGuard.isWorkItem(seen.name), let name = MemoryNote.personName(seen.name) else {
            return .failure(MemoryError(message: "\(seen.name) cannot be a page"))
        }
        let identifiers = seen.identifiers.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && !WorkItemGuard.isWorkItem($0) }
        let known = records()
        if seen.type == .person, Self.isUser(name, identifiers: identifiers, in: known) { return .success("me") }
        let id: String
        switch EntityMatcher.match(name: name, identifiers: identifiers, type: seen.type, in: known) {
        case .found(let found): id = found
        case .none:
            if let other = Self.otherType(name, seen.type, in: known) { id = other.id } else {
                id = seen.type == .person ? EntityMatcher.personID(name) : Self.namedID(seen.type, name)
            }
        case .ambiguous(let ids):
            return .failure(MemoryError(message: "more than one page matches \(name): \(names(ids).joined(separator: ", ")). Say which."))
        }
        // An alias that already names another page of the type would make both ambiguous, so it is not taken.
        let aliases = seen.aliases.compactMap(MemoryNote.personName).filter { alias in
            guard !WorkItemGuard.isWorkItem(alias) else { return false }
            if case .found(let other) = EntityMatcher.match(name: alias, type: seen.type, in: known) { return other == id }
            return !known.contains { $0.type == seen.type && $0.id != id && EntityMatcher.normalize($0.name) == EntityMatcher.normalize(alias) }
        }
        do {
            try syncedWrite { db in
                try Self.ensureEntity(db, Target(id: id, type: known.first { $0.id == id }?.type ?? seen.type, name: name, identifiers: identifiers, person: nil))
                let row = try db.rows("SELECT name, aliases, sources FROM memory_entities WHERE id = ?", [id]).first
                let own = EntityMatcher.normalize(row?[0] as? String ?? name)
                var all = Self.lines(row?[1] as? String)
                for alias in aliases where EntityMatcher.normalize(alias) != own && !all.contains(where: { EntityMatcher.normalize($0) == EntityMatcher.normalize(alias) }) {
                    all.append(alias)
                }
                try db.execute("UPDATE memory_entities SET aliases = ? WHERE id = ?", [Self.joined(all), id])
                if !Self.lines(row?[2] as? String).contains(source) {
                    try db.execute("UPDATE memory_entities SET mentions = mentions + 1 WHERE id = ?", [id])
                    try Self.addSource(db, id, source)
                }
            }
        } catch {
            return .failure(MemoryError(message: "could not note the mention: \(error.localizedDescription)"))
        }
        return .success(id)
    }

    // MARK: The user

    /// The name the `me` page has until the user's own name is known, and the aliases it always keeps.
    package nonisolated static let defaultUserName = "About me"
    private nonisolated static let builtInUserAliases = ["me", "about me"]

    /// The user's name, aliases and email addresses from the `me` page. The page's built-in name and aliases are left out.
    package func userIdentity() -> UserIdentity {
        guard let me = entities().first(where: { $0.type == .me }) else { return UserIdentity() }
        let builtIn = Set((Self.builtInUserAliases + [Self.defaultUserName]).map(EntityMatcher.fold))
        return UserIdentity(name: builtIn.contains(EntityMatcher.fold(me.name)) ? nil : me.name,
                            aliases: me.aliases.filter { !builtIn.contains(EntityMatcher.fold($0)) }, identifiers: me.identifiers)
    }

    /// What `recordUser` changed.
    package struct UserUpdate: Equatable {
        /// Names and addresses the `me` page did not have before.
        package var added: [String] = []
        /// The person pages that were the user and merged into `me`.
        package var merged: [String] = []
    }

    /// Adds the names and email addresses a reflection pass saw for the user to the `me` page. The first full name becomes the page's
    /// name; later names become aliases. A work item, an empty name and an address that is not an email address are skipped. With
    /// `merge`, every person page that is the user then merges into `me` (see `isUserPage`). Outside text passes `merge: false`, since
    /// a merge cannot be undone and a misread screen must not fold someone else's page into the user's.
    @discardableResult
    package func recordUser(_ seen: UserIdentity, source: String, merge: Bool = true) -> UserUpdate {
        func usable(_ raw: String?) -> String? {
            guard let name = MemoryNote.personName(raw), !name.contains("@"), !WorkItemGuard.isWorkItem(name),
                  CaptureRedactor.redact(name).report.isEmpty else { return nil }
            return name
        }
        // A name or address the user removed from their page is never learned again.
        let rejected = rejectedUserValues()
        let fullName = usable(seen.name).flatMap { rejected.contains(EntityMatcher.fold($0)) ? nil : $0 }
        let names = ([fullName] + seen.aliases.map(usable)).compactMap { $0 }.filter { !rejected.contains(EntityMatcher.fold($0)) }
        let emails = seen.identifiers.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter(Self.isEmail)
            .filter { !rejected.contains(EntityMatcher.fold($0)) }
        var update = UserUpdate()
        guard !names.isEmpty || !emails.isEmpty else { return update }
        do {
            update.added = try syncedWrite { db -> [String] in
                guard let row = try db.rows("SELECT name, aliases, identifiers FROM memory_entities WHERE id = 'me'").first else { return [] }
                var name = row[0] as? String ?? Self.defaultUserName
                var aliases = Self.lines(row[1] as? String)
                var identifiers = Self.lines(row[2] as? String)
                var added: [String] = []
                if let fullName, EntityMatcher.fold(name) == EntityMatcher.fold(Self.defaultUserName) {
                    name = fullName
                    added.append(fullName)
                }
                for alias in names where EntityMatcher.fold(alias) != EntityMatcher.fold(name)
                    && !aliases.contains(where: { EntityMatcher.fold($0) == EntityMatcher.fold(alias) }) {
                    aliases.append(alias)
                    added.append(alias)
                }
                // The built-in name stays an alias, so "About me" still finds the page.
                if !aliases.contains(where: { EntityMatcher.fold($0) == EntityMatcher.fold(Self.defaultUserName) }),
                   EntityMatcher.fold(name) != EntityMatcher.fold(Self.defaultUserName) {
                    aliases.append(Self.defaultUserName.lowercased())
                }
                for email in emails where !identifiers.contains(where: { EntityMatcher.normalize($0) == EntityMatcher.normalize(email) }) {
                    identifiers.append(email)
                    added.append(email)
                }
                guard !added.isEmpty else { return [] }
                try db.execute("UPDATE memory_entities SET name = ?, aliases = ?, identifiers = ? WHERE id = 'me'",
                               [name, Self.joined(aliases), Self.joined(identifiers)])
                try Self.addSource(db, "me", source)
                return added
            }
        } catch {
            return update
        }
        guard merge else { return update }
        let known = records()
        // Only the names and addresses this pass gave decide the merge. A name an earlier screen pass added to `me` never does.
        let builtIn = Set((Self.builtInUserAliases + [Self.defaultUserName]).map(EntityMatcher.fold))
        let duplicates = known.filter { Self.isUserPage($0, names: Set(names.map(EntityMatcher.fold)).subtracting(builtIn),
                                                       addresses: Set(emails.map(EntityMatcher.normalize)), in: known) }
        if !duplicates.isEmpty, case .success(let merge) = mergePages(duplicates.map(\.id), into: "me") {
            update.merged = merge.merged.map(\.name)
        }
        return update
    }

    /// The cursor row that lists the names and addresses the user removed from their page, one folded value per line.
    package nonisolated static let rejectedUserKey = "memory:user-rejected"

    private func rejectedUserValues() -> Set<String> {
        Set((index.cursor(Self.rejectedUserKey)?.item ?? "").split(separator: "\n").map(String.init))
    }

    private func setRejected(adding added: [String] = [], removing removed: [String] = []) {
        var values = rejectedUserValues().union(added.map(EntityMatcher.fold))
        values.subtract(removed.map(EntityMatcher.fold))
        index.setCursor(Self.rejectedUserKey, item: values.filter { !$0.isEmpty }.sorted().joined(separator: "\n"), at: now())
    }

    /// The user sets their own name on the `me` page. The previous name is dropped, not kept as an alias, and the scan does not learn
    /// it again. An empty name puts the page back to "About me". The page id stays `me` and the facts are left as they are.
    package func setUserName(_ raw: String) -> Result<UserIdentity, MemoryError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let name: String
        if trimmed.isEmpty {
            name = Self.defaultUserName
        } else {
            guard let cleaned = MemoryNote.personName(trimmed) else {
                return .failure(MemoryError(message: "a name is one line of at most 60 characters"))
            }
            guard CaptureRedactor.redact(cleaned).report.isEmpty else {
                return .failure(MemoryError(message: "the name looks like it holds a key, token or password, so it was not saved"))
            }
            name = cleaned
        }
        guard let me = entities().first(where: { $0.type == .me }) else { return .failure(MemoryError(message: "there is no page about the user")) }
        let old = EntityMatcher.fold(me.name)
        let new = EntityMatcher.fold(name)
        var aliases = me.aliases.filter { EntityMatcher.fold($0) != new && EntityMatcher.fold($0) != old }
        for builtIn in Self.builtInUserAliases where builtIn != new && !aliases.contains(where: { EntityMatcher.fold($0) == builtIn }) {
            aliases.append(builtIn)
        }
        do {
            try syncedWrite { db in
                try db.execute("UPDATE memory_entities SET name = ?, aliases = ? WHERE id = 'me'", [name, Self.joined(aliases)])
            }
        } catch {
            return .failure(MemoryError(message: "could not save the name: \(error.localizedDescription)"))
        }
        let builtIn = Set((Self.builtInUserAliases + [Self.defaultUserName]).map(EntityMatcher.fold))
        setRejected(adding: old != new && !builtIn.contains(old) ? [me.name] : [], removing: [name])
        return .success(userIdentity())
    }

    /// The user removes a wrong alias or email address from the `me` page. The scan does not learn it again. The built-in aliases stay.
    /// False when the page has no such alias or address.
    @discardableResult
    package func removeFromUser(_ value: String) -> Bool {
        let wanted = EntityMatcher.fold(value)
        guard !wanted.isEmpty, !Self.builtInUserAliases.contains(wanted), let me = entities().first(where: { $0.type == .me }) else { return false }
        let aliases = me.aliases.filter { EntityMatcher.fold($0) != wanted }
        let identifiers = me.identifiers.filter { EntityMatcher.fold($0) != wanted }
        guard aliases.count != me.aliases.count || identifiers.count != me.identifiers.count else { return false }
        do {
            try syncedWrite { db in
                try db.execute("UPDATE memory_entities SET aliases = ?, identifiers = ? WHERE id = 'me'", [Self.joined(aliases), Self.joined(identifiers)])
            }
        } catch {
            return false
        }
        setRejected(adding: [value])
        return true
    }

    /// True when a person page is the user, including one made before the user's name was known: it has one of `addresses`, its name
    /// is one of `names`, or one of its multi-word aliases is. Both come from the chat pass that calls it, never from `me` as a whole. A one-word name such as "Sam" counts only
    /// when no other person page fits it, and a one-word alias never does, so a colleague "Sam Lee" with the alias "Sam" stays.
    private static func isUserPage(_ record: EntityRecord, names: Set<String>, addresses: Set<String>, in known: [EntityRecord]) -> Bool {
        guard record.type == .person else { return false }
        if record.identifiers.contains(where: { addresses.contains(EntityMatcher.normalize($0)) }) { return true }
        let own = EntityMatcher.fold(record.name)
        if names.contains(own) {
            return own.contains(" ") || EntityMatcher.match(name: record.name, type: .person, in: known.filter { $0.type == .person }) == .found(record.id)
        }
        return record.aliases.contains { alias in
            let folded = EntityMatcher.fold(alias)
            return folded.contains(" ") && names.contains(folded)
        }
    }

    /// True for one `local@domain.tld` address with no spaces.
    private static func isEmail(_ text: String) -> Bool {
        let parts = text.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !text.contains(where: \.isWhitespace) else { return false }
        let domain = parts[1].split(separator: ".", omittingEmptySubsequences: false)
        return domain.count >= 2 && domain.allSatisfy { !$0.isEmpty }
    }

    /// The pages a person's name could mean, when it matches more than one. Nil when it matches none or one, so nothing needs asking.
    package func ambiguousPeople(_ name: String) -> [String]? {
        if case .ambiguous(let ids) = EntityMatcher.match(name: name, type: .person, in: records()) { return names(ids) }
        return nil
    }

    package func forget(_ query: String, scope: MemoryScope? = nil, person: String? = nil, project: ProjectKey? = nil,
                        entity: String? = nil, source: String) -> Result<[ForgottenNote], MemoryError> {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return .failure(MemoryError(message: "say which note to forget")) }
        let ids: [String]
        switch pagesToSearch(scope: scope, person: person, project: project, entity: entity) {
        case .success(let found): ids = found
        case .failure(let failure): return .failure(failure)
        }
        let all = entities()
        let matches: [MemoryClaim] = ids.flatMap { claims(of: $0) }.filter { claim in
            words.allSatisfy(claim.text.lowercased().contains)
        }
        guard !matches.isEmpty else { return .failure(MemoryError(message: "no note matches \"\(query)\"")) }
        guard matches.count <= MemoryNote.maxForget else {
            let list = matches.prefix(10).map { "- \($0.text)" }.joined(separator: "\n")
            return .failure(MemoryError(message: "\(matches.count) notes match \"\(query)\"; nothing was removed. Be more specific:\n\(list)"))
        }
        let at = now()
        do {
            try syncedWrite { db in
                for claim in matches {
                    try db.execute("UPDATE memory_claims SET invalid_at = ? WHERE id = ?", [at.timeIntervalSince1970, claim.id])
                }
            }
        } catch {
            return .failure(MemoryError(message: "could not forget the notes: \(error.localizedDescription)"))
        }
        return .success(matches.map { claim in
            let entity = all.first { $0.id == claim.entity }
            index.record(at: at, file: claim.entity, section: entity?.type == .person ? entity?.name : nil, action: .forgot,
                         note: claim.note.line, previous: String(claim.id), source: source, claim: claim.id)
            index.removeClaim(claim.id)
            return ForgottenNote(page: entity?.name ?? claim.entity, section: entity?.type == .person ? entity?.name : nil, note: claim.note)
        })
    }

    /// Reverses one change. A claim that changed since (replaced, pinned away, forgotten again) cannot be found in the state the change
    /// left it, so the undo is refused and the change stays.
    @discardableResult
    package func undo(_ change: MemoryChange) -> Result<Void, MemoryError> {
        guard !change.undone else { return .success(()) }
        guard let claim = change.claim else {
            return .failure(MemoryError(message: "that change was made before notes moved into ironpet's database, so it cannot be undone here"))
        }
        let changed = MemoryError(message: "that note has changed since, so it cannot be undone")
        let at = now()
        let previous = (change.previous ?? "").split(separator: "\n").compactMap { Int64($0) }
        let touched: [Int64]
        do {
            let result = try syncedWrite { db -> Result<[Int64], MemoryError> in
                func invalidate(_ id: Int64) throws -> Bool {
                    guard let row = try Self.claim(db, id: id), row.invalidAt == nil else { return false }
                    try db.execute("UPDATE memory_claims SET invalid_at = ? WHERE id = ?", [at.timeIntervalSince1970, id])
                    return true
                }
                func restore(_ id: Int64) throws -> Bool {
                    guard let row = try Self.claim(db, id: id), row.invalidAt != nil else { return false }
                    try db.execute("UPDATE memory_claims SET invalid_at = NULL WHERE id = ?", [id])
                    return true
                }
                switch change.action {
                case .added:
                    guard try invalidate(claim) else { return .failure(changed) }
                    return .success([claim])
                case .forgot:
                    guard try restore(claim) else { return .failure(changed) }
                    return .success([claim])
                case .replaced:
                    guard try invalidate(claim) else { return .failure(changed) }
                    for id in previous {
                        guard try restore(id) else { return .failure(changed) }
                    }
                    return .success([claim] + previous)
                case .moved:
                    // The claim must still be valid and still on the page the move put it on.
                    guard let from = change.previous, let row = try Self.claim(db, id: claim), row.invalidAt == nil,
                          row.entity == change.file else { return .failure(changed) }
                    try db.execute("UPDATE memory_claims SET entity = ? WHERE id = ?", [from, claim])
                    return .success([claim])
                case .tidied, .edited:
                    return .failure(MemoryError(message: "that change was made by the earlier file editor and cannot be undone here"))
                }
            }
            switch result {
            case .failure(let failure): return .failure(failure)
            case .success(let ids): touched = ids
            }
        } catch {
            return .failure(MemoryError(message: "could not undo: \(error.localizedDescription)"))
        }
        syncIndex(touched)
        index.markUndone(change.id)
        return .success(())
    }

    /// One claim and the page it is about, as the one-time re-sort decided.
    package struct Move: Equatable {
        package init(claim: Int64, scope: MemoryScope, entity: String) {
            self.claim = claim
            self.scope = scope
            self.entity = entity
        }

        package let claim: Int64
        /// `project`, `org`, `topic` or `tool`.
        package let scope: MemoryScope
        package let entity: String
    }

    /// Moves claims to the page they are about, keeping each one's text, date, sources, ref and pin. A claim that is pinned, no longer
    /// holds, or is already on that page stays. Each move writes a `moved` change, so Undo puts the claim back. Nothing is deleted.
    /// Returns how many claims moved.
    @discardableResult
    package func move(_ moves: [Move], source: String) -> Int {
        var moved = 0
        for move in moves {
            guard move.scope.namedType != nil, !WorkItemGuard.isWorkItem(move.entity), let name = MemoryNote.personName(move.entity),
                  case .success(let target) = named(move.scope.namedType ?? .project, name) else { continue }
            let at = now()
            let outcome = try? syncedWrite { db -> (claim: MemoryClaim, from: String)? in
                guard let claim = try Self.claim(db, id: move.claim), claim.invalidAt == nil, !claim.pinned, claim.entity != target.id else { return nil }
                try Self.ensureEntity(db, target)
                try db.execute("UPDATE memory_entities SET mentions = mentions + 1 WHERE id = ?", [target.id])
                try db.execute("UPDATE memory_claims SET entity = ? WHERE id = ?", [target.id, claim.id])
                return (claim, claim.entity)
            }
            guard let outcome else { continue }
            index.record(at: at, file: target.id, section: nil, action: .moved, note: outcome.claim.note.line, previous: outcome.from, source: source,
                         claim: outcome.claim.id)
            syncIndex([outcome.claim.id])
            moved += 1
        }
        return moved
    }

    // MARK: Unsorted notes and page deletion, for the cleanup

    /// A project note from a chat that named no project. It waits for the cleanup instead of landing on the chat's folder page.
    package struct UnsortedNote: Equatable, Identifiable {
        package let id: Int64
        package let text: String
        package let date: String
        package let source: String
        /// The name of the folder the chat ran in, as a hint for the cleanup.
        package let folder: String
    }

    /// Keeps a note that names no project until the cleanup files it. Returns the note as it was cleaned, or why it was refused.
    package func park(_ raw: String, folder: String?, source: String) -> Result<MemoryNote, MemoryError> {
        let text: String
        switch MemoryNote.clean(raw) {
        case .success(let cleaned): text = cleaned
        case .failure(let rejection): return .failure(MemoryError(message: rejection.message))
        }
        let day = MemoryNote.day(now(), calendar: calendar)
        let key = MemoryNote.normalized(text)
        do {
            try syncedWrite { db in
                let waiting = try db.rows("SELECT text FROM memory_unsorted").compactMap { $0[0] as? String }
                guard !waiting.contains(where: { MemoryNote.normalized($0) == key }) else { return }
                try db.execute("INSERT INTO memory_unsorted(text, date, source, folder) VALUES(?, ?, ?, ?)", [text, day, source, folder ?? ""])
            }
        } catch {
            return .failure(MemoryError(message: "could not keep the note: \(error.localizedDescription)"))
        }
        return .success(MemoryNote(text: text, date: day, source: source))
    }

    /// The notes waiting for the cleanup, oldest first.
    package func unsorted() -> [UnsortedNote] {
        ((try? database.read { try $0.rows("SELECT id, text, date, source, folder FROM memory_unsorted ORDER BY id") }) ?? []).compactMap { row in
            guard let id = row[0] as? Int64, let text = row[1] as? String else { return nil }
            return UnsortedNote(id: id, text: text, date: row[2] as? String ?? "", source: row[3] as? String ?? "", folder: row[4] as? String ?? "")
        }
    }

    /// Files a waiting note on the page it is about, then removes it from the waiting list. A refused note stays waiting.
    @discardableResult
    package func file(unsorted id: Int64, scope: MemoryScope, entity: String, source: String) -> Bool {
        guard let note = unsorted().first(where: { $0.id == id }), scope.namedType != nil else { return false }
        guard case .success = replace([], with: note.text, scope: scope, entity: entity, source: note.source.isEmpty ? source : note.source) else { return false }
        discard(unsorted: id)
        return true
    }

    /// Drops a waiting note the user does not want kept.
    package func discard(unsorted id: Int64) {
        try? syncedWrite { try $0.execute("DELETE FROM memory_unsorted WHERE id = ?", [id]) }
    }

    /// Deletes a page: forgets its facts (the change log keeps them, so Undo brings them back) and its links, then removes the page when
    /// no earlier fact refers to it. A page with history stays, empty and out of the list. Never the user's page.
    @discardableResult
    package func deletePage(_ key: String, source: String) -> Bool {
        guard let entity = entities().first(where: { $0.id == key || $0.ref == key }), entity.type != .me else { return false }
        guard forgetPage(entity.id, source: source) else { return false }
        guard history(of: entity.id).isEmpty else { return true }
        _ = try? syncedWrite { db in
            try db.execute("DELETE FROM memory_links WHERE from_entity = ? OR to_entity = ?", [entity.id, entity.id])
            try db.execute("DELETE FROM memory_entities WHERE id = ?", [entity.id])
        }
        return true
    }

    /// Pins or unpins a valid claim. A pinned claim is not replaced, and a replacement is added beside it. The user unpinning a fact is
    /// remembered, so the scan does not pin it again.
    @discardableResult
    package func setPinned(_ claim: Int64, _ pinned: Bool) -> Bool {
        let at = now()
        return (try? syncedWrite { db -> Bool in
            guard let row = try Self.claim(db, id: claim), row.invalidAt == nil else { return false }
            try db.execute("UPDATE memory_claims SET pinned = ? WHERE id = ?", [pinned ? 1 : 0, claim])
            if row.pinned, !pinned { try Self.rememberUnpinned(db, entity: row.entity, [row.text], at: at) }
            return true
        }) ?? false
    }

    /// The valid pinned claims of a page, oldest first.
    package func pinnedClaims(of entity: String) -> [MemoryClaim] {
        (try? database.read { try Self.claims($0, where: "entity = ? AND invalid_at IS NULL AND pinned = 1", order: "id ASC", [entity]) }) ?? []
    }

    /// True when the user unpinned this fact on the page, or edited it while it was pinned, so the scan must not pin it.
    package func isUnpinned(_ text: String, entity: String) -> Bool {
        (try? database.read { try Self.isUnpinned($0, entity: entity, text) }) ?? false
    }

    /// Replaces one valid claim with edited text. The previous wording moves to the page's history and is logged in `memory_changes`,
    /// while the edited claim keeps its pinned state and merged sources. Returns the existing claim unchanged when the text is identical.
    package func editClaim(_ id: Int64, to raw: String, source: String = MemoryNote.userSource) -> Result<MemoryClaim, MemoryError> {
        let text: String
        switch MemoryNote.clean(raw) {
        case .success(let cleaned): text = cleaned
        case .failure(let rejection): return .failure(MemoryError(message: rejection.message))
        }
        let at = now()
        let day = MemoryNote.day(at, calendar: calendar)
        let key = MemoryNote.normalized(text)
        let outcome: Result<(claim: MemoryClaim, replaced: MemoryClaim?, entity: MemoryEntity), MemoryError>
        do {
            outcome = try syncedWrite { db in
                guard let old = try Self.claims(db, where: "id = ? AND invalid_at IS NULL", [id]).first else {
                    return .failure(MemoryError(message: "that fact is no longer on this page"))
                }
                guard let entity = try Self.entityRows(db).first(where: { $0.id == old.entity }) else {
                    return .failure(MemoryError(message: "that page no longer exists"))
                }
                if text == old.text { return .success((old, nil, entity)) }
                let valid = try Self.claims(db, where: "entity = ? AND invalid_at IS NULL", [old.entity])
                if valid.contains(where: { $0.id != old.id && MemoryNote.normalized($0.text) == key }) {
                    return .failure(MemoryError(message: "that fact is already on this page"))
                }
                let sources = Self.merged(old.sources, [source])
                let ref = try Self.reference(.claim, db)
                try db.execute("INSERT INTO memory_claims(entity, text, date, sources, invalid_at, pinned, work, ref, occurred_start, occurred_end, node_id, agent_id) VALUES(?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, ?, ?)",
                               [old.entity, text, day, Self.joined(sources), old.pinned ? 1 : 0, old.work ? 1 : 0, ref, old.occurredStart, old.occurredEnd] + Provenance.current(db, agent: agent).columns)
                let newID = try Self.lastID(db)
                try db.execute("UPDATE memory_claims SET invalid_at = ? WHERE id = ?", [at.timeIntervalSince1970, old.id])
                // The user decided how this pinned fact reads, so the scan never pins either wording on its own again.
                if old.pinned { try Self.rememberUnpinned(db, entity: old.entity, [old.text, text], at: at) }
                let claim = MemoryClaim(id: newID, ref: ref, entity: old.entity, text: text, date: day, sources: sources, invalidAt: nil, pinned: old.pinned, work: old.work, occurredStart: old.occurredStart, occurredEnd: old.occurredEnd)
                return .success((claim, old, entity))
            }
        } catch {
            return .failure(MemoryError(message: "could not save the edit: \(error.localizedDescription)"))
        }
        switch outcome {
        case .failure(let failure):
            return .failure(failure)
        case .success(let written):
            if let old = written.replaced {
                let section = written.entity.type == .person ? written.entity.name : nil
                index.record(at: at, file: written.entity.id, section: section, action: .replaced, note: written.claim.note.line,
                             previous: String(old.id), source: source, claim: written.claim.id)
                index.indexClaim(written.claim.id, title: Self.title(written.entity), text: written.claim.text, at: at)
                index.removeClaim(old.id)
            }
            return .success(written.claim)
        }
    }

    /// Adds a new fact directly to an existing page (by id or `page_` ref). Refuses empty, too-long, secret, or duplicate facts.
    package func addClaim(_ raw: String, to pageKey: String, source: String = MemoryNote.userSource) -> Result<MemoryClaim, MemoryError> {
        let text: String
        switch MemoryNote.clean(raw) {
        case .success(let cleaned): text = cleaned
        case .failure(let rejection): return .failure(MemoryError(message: rejection.message))
        }
        let at = now()
        let day = MemoryNote.day(at, calendar: calendar)
        let key = MemoryNote.normalized(text)
        let outcome: Result<(claim: MemoryClaim, entity: MemoryEntity), MemoryError>
        do {
            outcome = try syncedWrite { db in
                guard let entity = try Self.entityRows(db).first(where: { $0.id == pageKey || $0.ref == pageKey }) else {
                    return .failure(MemoryError(message: "that page no longer exists"))
                }
                let valid = try Self.claims(db, where: "entity = ? AND invalid_at IS NULL", [entity.id])
                if valid.contains(where: { MemoryNote.normalized($0.text) == key }) {
                    return .failure(MemoryError(message: "that fact is already on this page"))
                }
                let ref = try Self.reference(.claim, db)
                try db.execute("INSERT INTO memory_claims(entity, text, date, sources, invalid_at, pinned, ref, node_id, agent_id) VALUES(?, ?, ?, ?, NULL, 0, ?, ?, ?)",
                               [entity.id, text, day, source, ref] + Provenance.current(db, agent: agent).columns)
                let newID = try Self.lastID(db)
                try db.execute("UPDATE memory_entities SET mentions = mentions + 1 WHERE id = ?", [entity.id])
                let claim = MemoryClaim(id: newID, ref: ref, entity: entity.id, text: text, date: day, sources: [source], invalidAt: nil, pinned: false, work: false)
                return .success((claim, entity))
            }
        } catch {
            return .failure(MemoryError(message: "could not add the fact: \(error.localizedDescription)"))
        }
        switch outcome {
        case .failure(let failure):
            return .failure(failure)
        case .success(let written):
            let section = written.entity.type == .person ? written.entity.name : nil
            index.record(at: at, file: written.entity.id, section: section, action: .added, note: written.claim.note.line,
                         previous: nil, source: source, claim: written.claim.id)
            index.indexClaim(written.claim.id, title: Self.title(written.entity), text: written.claim.text, at: at)
            return .success(written.claim)
        }
    }

    /// Renames a page. On `me` it sets the user's name through `setUserName`. Any other page keeps the previous name as an alias when it differs beyond case, replaces whole-word mentions of
    /// the old name in this page's valid facts (keeping previous wordings in history), and retitles all valid claims in the search index.
    package func renamePage(_ pageKey: String, to raw: String, source: String = MemoryNote.userSource) -> Result<MemoryEntity, MemoryError> {
        if pageKey == "me" || entities().first(where: { $0.type == .me })?.ref == pageKey {
            return setUserName(raw).flatMap { _ in
                entities().first { $0.type == .me }.map { .success($0) } ?? .failure(MemoryError(message: "there is no page about the user"))
            }
        }
        guard let name = MemoryNote.personName(raw) else {
            return .failure(MemoryError(message: "a page name is one line of at most 60 characters"))
        }
        guard CaptureRedactor.redact(name).report.isEmpty else {
            return .failure(MemoryError(message: "the name looks like it holds a key, token or password, so it was not saved"))
        }
        let at = now()
        let day = MemoryNote.day(at, calendar: calendar)
        let newNorm = EntityMatcher.normalize(name)
        let outcome: Result<(entity: MemoryEntity, rewritten: [(old: MemoryClaim, new: MemoryClaim)], validIDs: [Int64]), MemoryError>
        do {
            outcome = try syncedWrite { db in
                let all = try Self.entityRows(db)
                guard let entity = all.first(where: { $0.id == pageKey || $0.ref == pageKey }) else {
                    return .failure(MemoryError(message: "that page no longer exists"))
                }
                guard entity.type != .me else {
                    return .failure(MemoryError(message: "the About me page cannot be renamed"))
                }
                if name == entity.name {
                    return .success((entity, [], []))
                }
                if let clash = all.first(where: { $0.id != entity.id && $0.type == entity.type && EntityMatcher.normalize($0.name) == newNorm }) {
                    return .failure(MemoryError(message: "another \(entity.type.label.lowercased()) page is already named \(clash.name)"))
                }
                var aliases = entity.aliases
                if EntityMatcher.normalize(entity.name) != newNorm {
                    aliases = Self.merged(aliases, [entity.name])
                }
                aliases.removeAll { EntityMatcher.normalize($0) == newNorm }
                try db.execute("UPDATE memory_entities SET name = ?, aliases = ? WHERE id = ?",
                               [name, Self.joined(aliases), entity.id])

                let valid = try Self.claims(db, where: "entity = ? AND invalid_at IS NULL", [entity.id])
                var rewritten: [(old: MemoryClaim, new: MemoryClaim)] = []
                var validIDs: [Int64] = []
                for claim in valid {
                    let replaced = Self.replacingWholeWord(entity.name, with: name, in: claim.text)
                    guard replaced != claim.text, case .success(let cleaned) = MemoryNote.clean(replaced) else {
                        validIDs.append(claim.id)
                        continue
                    }
                    let sources = Self.merged(claim.sources, [source])
                    let ref = try Self.reference(.claim, db)
                    try db.execute("INSERT INTO memory_claims(entity, text, date, sources, invalid_at, pinned, work, ref, occurred_start, occurred_end, node_id, agent_id) VALUES(?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, ?, ?)",
                                   [entity.id, cleaned, day, Self.joined(sources), claim.pinned ? 1 : 0, claim.work ? 1 : 0, ref, claim.occurredStart, claim.occurredEnd] + Provenance.current(db, agent: agent).columns)
                    let newID = try Self.lastID(db)
                    try db.execute("UPDATE memory_claims SET invalid_at = ? WHERE id = ?", [at.timeIntervalSince1970, claim.id])
                    let updated = MemoryClaim(id: newID, ref: ref, entity: entity.id, text: cleaned, date: day, sources: sources, invalidAt: nil, pinned: claim.pinned, work: claim.work, occurredStart: claim.occurredStart, occurredEnd: claim.occurredEnd)
                    rewritten.append((claim, updated))
                    validIDs.append(newID)
                }
                let updatedEntity = MemoryEntity(id: entity.id, ref: entity.ref, type: entity.type, name: name, aliases: aliases,
                                                 identifiers: entity.identifiers, mentions: entity.mentions, sources: entity.sources)
                return .success((updatedEntity, rewritten, validIDs))
            }
        } catch {
            return .failure(MemoryError(message: "could not rename the page: \(error.localizedDescription)"))
        }
        switch outcome {
        case .failure(let failure):
            return .failure(failure)
        case .success(let written):
            let section = written.entity.type == .person ? written.entity.name : nil
            for pair in written.rewritten {
                index.record(at: at, file: written.entity.id, section: section, action: .replaced, note: pair.new.note.line,
                             previous: String(pair.old.id), source: source, claim: pair.new.id)
                index.removeClaim(pair.old.id)
            }
            if !written.validIDs.isEmpty {
                syncIndex(written.validIDs)
            }
            return .success(written.entity)
        }
    }

    /// Replaces whole-word, case-insensitive occurrences of `oldName` with `newName` using Unicode letter/number/underscore boundaries
    /// so hyphenated or accented names match cleanly without touching substrings of longer words.
    private static func replacingWholeWord(_ oldName: String, with newName: String, in text: String) -> String {
        guard !oldName.isEmpty else { return text }
        let escaped = NSRegularExpression.escapedPattern(for: oldName)
        guard let regex = try? NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}_])\(escaped)(?![\\p{L}\\p{N}_])", options: [.caseInsensitive]) else {
            return text
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let template = NSRegularExpression.escapedTemplate(for: newName)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }

    /// The change log, newest first.
    package func recentChanges(limit: Int = 20) -> [MemoryChange] { index.changes(limit: limit) }

    /// Deletes every claim, entity, link and change, and the old note files and Markdown copies that hold the same facts. Chats and
    /// meetings stay searchable.
    package func forgetEverything() {
        try? database.write { db in
            try db.execute("DELETE FROM memory_links")
            try db.execute("DELETE FROM memory_claims")
            try db.execute("DELETE FROM memory_entities")
            try db.execute("DELETE FROM memory_unsorted")
            try db.execute("DELETE FROM memory_unpinned")
            // The change log keeps the deletes, but not the facts and names it logged before.
            try SyncLog.record(db, now: now())
            try SyncLog.forgetMemoryValues(db)
        }
        index.clearNotes()
        index.setCursor(Self.rejectedUserKey, item: "", at: now())
        for folder in [LegacyMemoryFiles.directory, Self.exportDirectory] {
            try? FileManager.default.removeItem(at: folder)
        }
        ensureMe()
    }

    /// Rebuilds the search documents of every valid claim from the database.
    package func reindex() {
        index.clearClaims()
        for entity in entities() {
            for claim in claims(of: entity.id) {
                index.indexClaim(claim.id, title: Self.title(entity), text: claim.text, at: Self.day(claim.date) ?? now())
            }
        }
    }

    // MARK: The prompt

    /// One scope's valid claims for a prompt: whole notes, newest first, within `bytes`. For people, the ones the message names come
    /// first, then the ones that have come up often enough to be named unasked.
    package nonisolated func recall(_ scope: MemoryScope, project: ProjectKey?, bytes: Int, naming message: String) -> String {
        switch scope {
        case .me:
            return Self.pinnedFirst(claims(of: "me"), bytes: bytes)
        case .project:
            guard let project else { return "" }
            return Self.budget(notes(of: Self.projectID(project)), bytes: bytes, grouped: false)
        case .people:
            return Self.budget(peopleNotes(naming: message), bytes: bytes, grouped: true)
        case .org, .topic, .tool:
            // These pages are not in the chat's context. The agent reads one with memory_page.
            return ""
        }
    }

    /// The notes of the organization, topic, tool and project pages whose name or alias the text names, so the digest agent can put a
    /// restated note's exact text in `replaces`. `excluding` is a page the caller already sends. Each page gets at most `bytes / 2`
    /// and the pages together at most `bytes`; a page with no note is left out.
    package func namedPageNotes(naming message: String, excluding: String? = nil, bytes: Int) -> [(page: String, notes: String)] {
        let text = message.lowercased()
        let words = Set(text.split { !$0.isLetter && !$0.isNumber && $0 != "-" && $0 != "'" }.map(String.init))
        func names(_ page: MemoryEntity) -> Bool {
            ([page.name] + page.aliases).contains { name in
                let lower = name.lowercased()
                guard lower.count >= 3 else { return false }
                return lower.contains(" ") ? text.contains(lower) : words.contains(lower)
            }
        }
        var left = bytes
        var result: [(page: String, notes: String)] = []
        for page in entities() where [.org, .topic, .tool, .project].contains(page.type) && page.id != excluding && names(page) {
            guard left > 0 else { break }
            let notes = Self.budget(self.notes(of: page.id), bytes: min(left, bytes / 2), grouped: false)
            guard !notes.isEmpty else { continue }
            result.append((page: "\(page.type.rawValue) \(page.name)", notes: notes))
            left -= notes.utf8.count
        }
        return result
    }

    package nonisolated func location(_ scope: MemoryScope, project: ProjectKey?, entity: String? = nil) -> String? {
        switch scope {
        case .me: return "me"
        case .people: return "people"
        case .project, .org, .topic, .tool:
            if case .success(let target) = resolve(scope, person: nil, project: project, entity: entity) { return target.name }
            return nil
        }
    }

    private nonisolated func notes(of entity: String) -> [(note: MemoryNote, section: String?)] {
        claims(of: entity).reversed().map { ($0.note, nil) }
    }

    private nonisolated func peopleNotes(naming message: String) -> [(note: MemoryNote, section: String?)] {
        let words = Set(message.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "-" && $0 != "'" }.map(String.init))
        let text = message.lowercased()
        let people = entities().filter { $0.type == .person }
        let named = people.filter { person in
            let lower = person.name.lowercased()
            return lower.contains(" ") ? text.contains(lower) : words.contains(lower)
        }
        let namedIDs = Set(named.map(\.id))
        // The most recently noted people come next, as many as fit; each person's claims are listed with their name as the heading.
        let rest = people.filter { !namedIDs.contains($0.id) && !$0.isStub }
            .map { (person: $0, latest: claims(of: $0.id).first?.date ?? "") }
            .sorted { $0.latest > $1.latest }
            .map(\.person)
        return (named + rest).flatMap { person in
            claims(of: person.id).reversed().map { ($0.note, person.name) }
        }
    }

    /// The pinned claims, oldest first, then the newest others that fit in what is left of `bytes`. Pinned claims are always listed, so
    /// newer notes never push them out. When they alone pass `bytes`, that is logged, since a scan that pins too much grows the prompt.
    package nonisolated static func pinnedFirst(_ claims: [MemoryClaim], bytes: Int) -> String {
        let pinned = claims.filter(\.pinned).sorted { $0.id < $1.id }.map(\.note.line)
        let used = pinned.reduce(0) { $0 + $1.utf8.count + 1 }
        if used > bytes { NSLog("ironpet: \(pinned.count) pinned notes take \(used) bytes, over the \(bytes) for the user's page") }
        let rest = budget(claims.filter { !$0.pinned }.reversed().map { ($0.note, nil) }, bytes: max(0, bytes - used), grouped: false)
        return (pinned + (rest.isEmpty ? [] : [rest])).joined(separator: "\n")
    }

    /// The facts about the user for a reply draft of `conversation`: every pinned fact, then the newest others within `bytes`. The limit
    /// counts only the others, so pinned facts are never cut. A note about current work stays out unless it names someone in the
    /// conversation (see `conversationNames`). `ownNames` are names the user goes by that the About me page may not have yet, such as
    /// the Mac account's full name and the display names in Settings.
    package func draftRecall(naming conversation: String, bytes: Int, ownNames: [String] = []) -> String {
        Self.draftFacts(claims(of: "me"), names: conversationNames(in: conversation, ownNames: ownNames), bytes: bytes)
    }

    /// The people the conversation names: the names and aliases of person pages it contains, with each word of the page's name, and
    /// the names `ReplyDraft.names` finds in it that are not the name of a project, organization, topic or tool page. Those found names
    /// leave out every word of the About me page's name and aliases and of `ownNames`, since the user is not someone else.
    package func conversationNames(in conversation: String, ownNames extra: [String] = []) -> [String] {
        let text = conversation.lowercased()
        let words = Self.capitalizedWords(conversation)
        let own = userIdentity()
        let ownNames = Set(([own.name].compactMap { $0 } + own.aliases + extra).flatMap { [$0] + $0.split(separator: " ").map(String.init) }.map { $0.lowercased() })
        var seen: Set<String> = []
        // A one-word name counts only where it is capitalized, so a page named "Will" is not found in "I will".
        func appears(_ name: String) -> Bool {
            let lower = name.lowercased()
            return lower.count >= 3 && (lower.contains(" ") ? text.contains(lower) : words.contains(lower))
        }
        let all = entities()
        var pages: [String] = []
        for person in all where person.type == .person {
            let names = [person.name] + person.aliases
            guard names.contains(where: appears) else { continue }
            // A note names a person as "Ana" as often as "Ana Lopez", so each part of the page's name counts too. Parts of aliases do
            // not, since an alias such as "The Boss" would make "the" a name.
            let parts: [String] = person.name.split(separator: " ").map(String.init).filter { $0.count >= 3 }
            pages += names + parts
        }
        let things = Set(all.filter { $0.type != .person && $0.type != .me }.flatMap { [$0.name] + $0.aliases }.map { $0.lowercased() })
        // The user's own names leave out only the guessed names, so "Ana" of a matched page "Ana Lopez" stays when the user is "Ana Rivera".
        let guessed = ReplyDraft.names(in: conversation, limit: 20).filter { !things.contains($0.lowercased()) && !ownNames.contains($0.lowercased()) }
        return (pages + guessed).filter { seen.insert($0.lowercased()).inserted }
    }

    /// The lowercased words of `text` that start with a capital letter.
    private static func capitalizedWords(_ text: String) -> Set<String> {
        Set(text.split { !$0.isLetter && !$0.isNumber && $0 != "-" && $0 != "'" }.filter { $0.first?.isUppercase == true }.map { $0.lowercased() })
    }

    /// `draftRecall` on given claims: the pinned ones oldest first, then the newest others within `bytes`, without work notes that
    /// name none of `names`. A name with a space matches as a phrase without case; a one-word name matches a capitalized whole word,
    /// so "Bill" does not match "the tax bill".
    package static func draftFacts(_ claims: [MemoryClaim], names: [String], bytes: Int) -> String {
        let lowerNames = names.map { $0.lowercased() }.filter { !$0.isEmpty }
        func namesSomeone(_ text: String) -> Bool {
            let lower = text.lowercased()
            let words = capitalizedWords(text)
            return lowerNames.contains { $0.contains(" ") ? lower.contains($0) : words.contains($0) }
        }
        let pinned = claims.filter(\.pinned).sorted { $0.id < $1.id }.map(\.note.line)
        let others = claims.filter { !$0.pinned && (!$0.work || namesSomeone($0.text)) }
        let rest = budget(others.sorted { $0.id < $1.id }.map { ($0.note, nil) }, bytes: bytes, grouped: false)
        return (pinned + (rest.isEmpty ? [] : [rest])).joined(separator: "\n")
    }

    /// Newest first, as whole lines, until the next one would pass `bytes`. Grouped under `## name` headings when `grouped`, which
    /// is how people are shown. When some are left out, one more line says how many and where to find them.
    package nonisolated static func budget(_ notes: [(note: MemoryNote, section: String?)], bytes: Int, grouped: Bool) -> String {
        let ordered = notes.enumerated().sorted { a, b in
            let (da, db) = (a.element.note.date ?? "", b.element.note.date ?? "")
            return da != db ? da > db : a.offset > b.offset
        }.map(\.element)
        var kept: [(note: MemoryNote, section: String?)] = [], used = 0
        for item in ordered {
            let size = item.note.line.utf8.count + 1
            if used + size > bytes { break }
            kept.append(item)
            used += size
        }
        var lines: [String]
        if grouped {
            var order: [String] = []
            var bySection: [String: [String]] = [:]
            for item in kept {
                let name = item.section ?? ""
                if bySection[name] == nil { order.append(name) }
                bySection[name, default: []].append(item.note.line)
            }
            lines = order.flatMap { ($0.isEmpty ? [] : ["## \($0)"]) + (bySection[$0] ?? []) }
        } else {
            lines = kept.map(\.note.line)
        }
        let left = notes.count - kept.count
        if left > 0 { lines.append("(\(left) older note\(left == 1 ? "" : "s") not shown; use memory_search to find them.)") }
        return lines.joined(separator: "\n")
    }

    // MARK: Import and export

    /// Writes one page's claims from the earlier note files, once, through `MemoryMigration`. A claim with the same text as one the page
    /// already holds is skipped. Returns how many were added. Throws when the database cannot write, so the migration is not marked done.
    @discardableResult
    package func importPage(id: String, type: EntityType, name: String, identifiers: [String], mentions: Int, notes: [MemoryNote]) throws -> Int {
        let target = Target(id: id, type: type, name: name, identifiers: identifiers, person: type == .person ? name : nil)
        let day = now()
        let added = try syncedWrite { db -> [(id: Int64, text: String)] in
            try Self.ensureEntity(db, target)
            try db.execute("UPDATE memory_entities SET mentions = max(mentions, ?) WHERE id = ?", [mentions, id])
            var known = Set(try Self.claims(db, where: "entity = ? AND invalid_at IS NULL", [id]).map { MemoryNote.normalized($0.text) })
            var result: [(id: Int64, text: String)] = []
            for note in notes where !known.contains(MemoryNote.normalized(note.text)) {
                try db.execute("INSERT INTO memory_claims(entity, text, date, sources, invalid_at, pinned, ref, node_id, agent_id) VALUES(?, ?, ?, ?, NULL, 0, ?, ?, ?)",
                               [id, note.text, note.date ?? "", note.source, try Self.reference(.claim, db)] + Provenance.current(db, agent: agent).columns)
                result.append((try Self.lastID(db), note.text))
                known.insert(MemoryNote.normalized(note.text))
            }
            return result
        }
        for claim in added {
            index.indexClaim(claim.id, title: Self.title(target), text: claim.text, at: day)
        }
        return added.count
    }

    /// Writes each page with valid claims as a Markdown file in `exportDirectory`: `me.md`, `people.md` and `projects/<name>-<hash>.md`. A
    /// copy for reading or for another tool; nothing reads it back, and an edit to it changes nothing in ironpet.
    package func exportMarkdown() -> Result<URL, MemoryError> {
        let folder = Self.exportDirectory
        let files = FileManager.default
        do {
            try files.createDirectory(at: folder.appendingPathComponent("projects"), withIntermediateDirectories: true)
            var written: Set<String> = []
            for entity in entities() where entity.type == .me || entity.type == .person || entity.type == .project {
                let valid = claims(of: entity.id).reversed()
                guard !valid.isEmpty || entity.type == .me else { continue }
                let lines = valid.map { $0.note.line }
                switch entity.type {
                case .me:
                    try Self.write("# About me\n\n" + Self.body(lines), to: folder.appendingPathComponent("me.md"))
                    written.insert("me.md")
                case .person:
                    continue
                case .project:
                    let key = String(entity.id.dropFirst("project:".count))
                    let name = "projects/" + Self.fileName(entity.name, key: key)
                    let header = key.hasPrefix("/") ? "Workspace: \(key)" : "Repo: \(key)"
                    try Self.write("# \(entity.name)\n\n\(header)\n\n" + Self.body(lines), to: folder.appendingPathComponent(name))
                    written.insert(name)
                default:
                    continue
                }
            }
            let people = entities().filter { $0.type == .person && !claims(of: $0.id).isEmpty }
            let peopleFile = folder.appendingPathComponent("people.md")
            if !people.isEmpty {
                let sections = people.map { person in "## \(person.name)\n\n" + Self.body(claims(of: person.id).reversed().map { $0.note.line }) }
                try Self.write("# People\n\n" + sections.joined(separator: "\n"), to: peopleFile)
            } else {
                try? files.removeItem(at: peopleFile)
            }
            // A project with nothing left, or one that is gone, must not keep its forgotten notes in the copy.
            let projectFolder = folder.appendingPathComponent("projects")
            for url in (try? files.contentsOfDirectory(at: projectFolder, includingPropertiesForKeys: nil)) ?? [] where url.pathExtension == "md" {
                if !written.contains("projects/" + url.lastPathComponent) { try? files.removeItem(at: url) }
            }
            return .success(folder)
        } catch {
            return .failure(MemoryError(message: "could not export the notes to \(folder.path): \(error.localizedDescription)"))
        }
    }

    // MARK: Helpers

    private func ensureMe() {
        try? syncedWrite { db in
            try db.execute("INSERT OR IGNORE INTO memory_entities(id, type, name, aliases, identifiers, mentions, ref) VALUES('me', 'me', 'About me', 'me\nabout me', '', 0, ?)", [try Self.reference(.page, db)])
        }
    }

    /// The pages a forget looks at: the named person's, the named entity's, or for a scope, its pages. With no scope it looks at every page.
    private func pagesToSearch(scope: MemoryScope?, person: String?, project: ProjectKey?, entity: String?) -> Result<[String], MemoryError> {
        if let name = MemoryNote.personName(person) {
            switch EntityMatcher.match(name: name, type: .person, in: records()) {
            case .found(let id): return .success([id])
            case .none: return .failure(MemoryError(message: "no note matches \"\(name)\""))
            case .ambiguous(let ids): return .failure(MemoryError(message: "more than one person matches \(name): \(names(ids).joined(separator: ", "))"))
            }
        }
        let all = entities()
        if let scope, let type = scope.namedType, let name = MemoryNote.personName(entity) {
            switch EntityMatcher.match(name: name, identifiers: [name], type: type, in: records()) {
            case .found(let id): return .success([id])
            case .none: return .failure(MemoryError(message: "no \(type.label.lowercased()) page named \(name)"))
            case .ambiguous(let ids): return .failure(MemoryError(message: "more than one page matches \(name): \(names(ids).joined(separator: ", ")). Say which."))
            }
        }
        let people = all.filter { $0.type == .person }.map(\.id)
        let projectPage = project.map(Self.projectID).map { [$0] } ?? []
        func pages(_ type: EntityType) -> [String] { all.filter { $0.type == type }.map(\.id) }
        switch scope {
        case nil:
            // Notes are filed by what they are about, so a forget with no scope looks at every page, the chat's project first.
            let rest = all.map(\.id).filter { $0 != "me" && !people.contains($0) && !projectPage.contains($0) }
            return .success(["me"] + people + projectPage + rest)
        case .me?: return .success(["me"])
        case .people?: return .success(people)
        case .project?: return .success(projectPage.isEmpty ? pages(.project) : projectPage)
        case .org?: return .success(pages(.org))
        case .topic?: return .success(pages(.topic))
        case .tool?: return .success(pages(.tool))
        }
    }

    private nonisolated func resolve(_ scope: MemoryScope, person: String?, project: ProjectKey?, entity: String?) -> Result<Target, MemoryError> {
        switch scope {
        case .me:
            return .success(Target(id: "me", type: .me, name: "About me", identifiers: [], person: nil))
        case .people:
            guard let name = MemoryNote.personName(person) else { return .failure(MemoryError(message: "a note about a person needs the person's name")) }
            if Self.isUser(name, in: records()) {
                return .success(Target(id: "me", type: .me, name: "About me", identifiers: [], person: nil))
            }
            switch EntityMatcher.match(name: name, type: .person, in: records()) {
            case .found(let id):
                let existing = entities().first { $0.id == id }
                return .success(Target(id: id, type: .person, name: existing?.name ?? name, identifiers: [], person: existing?.name ?? name))
            case .none:
                return .success(Target(id: EntityMatcher.personID(name), type: .person, name: name, identifiers: [], person: name))
            case .ambiguous(let ids):
                return .failure(MemoryError(message: "more than one person matches \(name): \(names(ids).joined(separator: ", ")). Say which."))
            }
        case .project, .org, .topic, .tool:
            let type = scope.namedType ?? .project
            if WorkItemGuard.isWorkItem(entity) {
                return .failure(MemoryError(message: "a ticket, issue or PR is not a page; file the note on the project it belongs to and keep the reference in the note"))
            }
            if let name = MemoryNote.personName(entity) { return named(type, name) }
            guard scope == .project else {
                return .failure(MemoryError(message: "a note about \(type.label.lowercased()) needs its name in entity"))
            }
            guard let project else { return .failure(MemoryError(message: "there is no project folder to keep a project note for")) }
            return .success(Target(id: Self.projectID(project), type: .project, name: project.name, identifiers: [project.key], person: nil))
        }
    }

    /// The page of a project, organization, topic or tool by the name it was given. A known name, alias or identifier finds the page that
    /// has it; a name that matches nothing makes a new page. Two pages with the name are refused, not guessed.
    private nonisolated func named(_ type: EntityType, _ name: String) -> Result<Target, MemoryError> {
        switch EntityMatcher.match(name: name, identifiers: [name], type: type, in: records()) {
        case .found(let id):
            guard let existing = entities().first(where: { $0.id == id }) else { return .failure(MemoryError(message: "no page named \(name)")) }
            return .success(Target(id: id, type: type, name: existing.name, identifiers: [], person: nil))
        case .none:
            // A page of another type with the name is still that page: it keeps its type, and the note goes on it.
            if let other = Self.otherType(name, type, in: records()) { return .success(Target(id: other.id, type: other.type, name: other.name, identifiers: [], person: nil)) }
            return .success(Target(id: Self.namedID(type, name), type: type, name: name, identifiers: [], person: nil))
        case .ambiguous(let ids):
            return .failure(MemoryError(message: "more than one \(type.label.lowercased()) matches \(name): \(names(ids).joined(separator: ", ")). Say which."))
        }
    }

    /// The page of another type that a name finds by its name, alias or acronym. Never the user's page or a person's, and only when
    /// exactly one page fits, so a new page is not made for a name an existing page already has.
    private nonisolated static func otherType(_ name: String, _ type: EntityType, in known: [EntityRecord]) -> EntityRecord? {
        let others = known.filter { $0.type != type && $0.type != .me && $0.type != .person }
        // The same name on another type is deliberately another page ("Band" the app and "Band" the team).
        let exact = EntityMatcher.normalize(name)
        guard !others.contains(where: { ([$0.name] + $0.aliases).contains { EntityMatcher.normalize($0) == exact } }),
              case .found(let id) = EntityMatcher.match(name: name, in: others) else { return nil }
        return others.first { $0.id == id }
    }

    /// True when the name or an identifier is one of the user's own: the name, an alias or an identifier of the `me` page.
    private nonisolated static func isUser(_ name: String, identifiers: [String] = [], in known: [EntityRecord]) -> Bool {
        EntityMatcher.isUser(name: name, identifiers: identifiers, in: known)
    }

    /// The id of a page made from a name: `project:ironpet`, `org:acme`. A project found by its repo has `project:<repo key>` instead.
    private nonisolated static func namedID(_ type: EntityType, _ name: String) -> String { type.rawValue + ":" + EntityMatcher.normalize(name) }

    package nonisolated static func projectID(_ project: ProjectKey) -> String { "project:" + project.key }

    nonisolated private static func title(_ target: Target) -> String {
        switch target.type {
        case .me: return "About me"
        case .person: return "Person · \(target.name)"
        case .project: return "Project · \(target.name)"
        case .org, .tool, .topic: return "\(target.type.rawValue.capitalized) · \(target.name)"
        }
    }

    private static func title(_ entity: MemoryEntity) -> String {
        title(Target(id: entity.id, type: entity.type, name: entity.name, identifiers: entity.identifiers, person: nil))
    }

    /// Brings the search documents of these claims in line with the database: a valid claim is indexed, an invalid one removed.
    private func syncIndex(_ ids: [Int64]) {
        let rows = (try? database.read { db in try ids.compactMap { try Self.claim(db, id: $0) } }) ?? []
        let entities = self.entities()
        for claim in rows {
            guard claim.invalidAt == nil, let entity = entities.first(where: { $0.id == claim.entity }) else {
                index.removeClaim(claim.id)
                continue
            }
            index.indexClaim(claim.id, title: Self.title(entity), text: claim.text, at: Self.day(claim.date) ?? now())
        }
    }

    /// `syncIndex` inside the caller's write, for claims written outside the store: the changes `SyncLog.apply` takes from another node.
    nonisolated package static func syncIndex(_ db: Database.Connection, claims ids: [Int64], now: Date) throws {
        for id in ids {
            guard let claim = try claim(db, id: id) else { continue }
            guard claim.invalidAt == nil,
                  let page = try db.rows("SELECT type, name FROM memory_entities WHERE id = ?", [claim.entity]).first,
                  let type = (page[0] as? String).flatMap(EntityType.init(rawValue:)), let name = page[1] as? String else {
                try MemoryIndex.removeClaim(db, id)
                continue
            }
            let target = Target(id: claim.entity, type: type, name: name, identifiers: [], person: nil)
            try MemoryIndex.indexClaim(db, id, title: title(target), text: claim.text, at: day(claim.date) ?? now)
        }
    }

    /// A new `page_<hex>` or `claim_<hex>` ref (see `RecordID`), unused by any page or claim.
    nonisolated private static func reference(_ kind: RecordKind, _ db: Database.Connection) throws -> String {
        try RecordID.make(kind, taken: { ref in
            try !db.rows("SELECT 1 FROM memory_entities WHERE ref = ? UNION ALL SELECT 1 FROM memory_claims WHERE ref = ?",
                         [ref, ref]).isEmpty
        })
    }

    /// Adds `source` to a page's mention sources, once, keeping the newest `maxSources`.
    private static func addSource(_ db: Database.Connection, _ id: String, _ source: String) throws {
        let current = lines(try db.rows("SELECT sources FROM memory_entities WHERE id = ?", [id]).first?.first as? String)
        guard !current.contains(source) else { return }
        try db.execute("UPDATE memory_entities SET sources = ? WHERE id = ?", [joined(Array((current + [source]).suffix(maxSources))), id])
    }

    private static func ensureEntity(_ db: Database.Connection, _ target: Target) throws {
        try db.execute("INSERT OR IGNORE INTO memory_entities(id, type, name, aliases, identifiers, mentions, ref) VALUES(?, ?, ?, '', '', 0, ?)",
                       [target.id, target.type.rawValue, target.name, try reference(.page, db)])
        guard !target.identifiers.isEmpty else { return }
        let current = (try db.rows("SELECT identifiers FROM memory_entities WHERE id = ?", [target.id]).first?.first as? String) ?? ""
        let merged = merged(current.isEmpty ? [] : current.components(separatedBy: "\n"), target.identifiers)
        try db.execute("UPDATE memory_entities SET identifiers = ? WHERE id = ?", [joined(merged), target.id])
    }

    /// Pins a claim the scan wrote again, unless the user unpinned it or the wording the scan gave (`also`), and sets its work tag.
    private static func tag(_ db: Database.Connection, _ claim: MemoryClaim, pin: Bool, work: Bool?, also text: String) throws {
        if pin, !claim.pinned, try !isUnpinned(db, entity: claim.entity, claim.text), try !isUnpinned(db, entity: claim.entity, text) {
            try db.execute("UPDATE memory_claims SET pinned = 1 WHERE id = ?", [claim.id])
        }
        if let work, work != claim.work {
            try db.execute("UPDATE memory_claims SET work = ? WHERE id = ?", [work ? 1 : 0, claim.id])
        }
    }

    private static func rememberUnpinned(_ db: Database.Connection, entity: String, _ texts: [String], at: Date) throws {
        for text in texts {
            let key = MemoryNote.normalized(text)
            guard !key.isEmpty else { continue }
            try db.execute("INSERT OR REPLACE INTO memory_unpinned(entity, key, text, at) VALUES(?, ?, ?, ?)", [entity, key, text, at.timeIntervalSince1970])
        }
    }

    /// The same text, or the same fact in other words (`NearDuplicate`), as one the user unpinned on the page.
    private static func isUnpinned(_ db: Database.Connection, entity: String, _ text: String) throws -> Bool {
        let key = MemoryNote.normalized(text)
        let rows = try db.rows("SELECT key, text FROM memory_unpinned WHERE entity = ?", [entity])
        return rows.contains { row in (row[0] as? String) == key || NearDuplicate.areNear(row[1] as? String ?? "", text) }
    }

    private nonisolated static func entityRows(_ db: Database.Connection) throws -> [MemoryEntity] {
        try db.rows("SELECT id, type, name, aliases, identifiers, mentions, ref, sources FROM memory_entities").compactMap { row in
            guard let id = row[0] as? String, let type = (row[1] as? String).flatMap(EntityType.init(rawValue:)),
                  let name = row[2] as? String, let ref = row[6] as? String else { return nil }
            return MemoryEntity(id: id, ref: ref, type: type, name: name, aliases: lines(row[3] as? String),
                                identifiers: lines(row[4] as? String), mentions: Int(row[5] as? Int64 ?? 0), sources: lines(row[7] as? String))
        }
    }

    nonisolated private static func claims(_ db: Database.Connection, where condition: String, order: String = "date DESC, id DESC",
                                           _ args: [Database.Value]) throws -> [MemoryClaim] {
        try db.rows("SELECT id, entity, text, date, sources, invalid_at, pinned, ref, work, occurred_start, occurred_end FROM memory_claims WHERE \(condition) ORDER BY \(order)",
                    args).compactMap(claim)
    }

    nonisolated private static func claim(_ db: Database.Connection, id: Int64) throws -> MemoryClaim? {
        try db.rows("SELECT id, entity, text, date, sources, invalid_at, pinned, ref, work, occurred_start, occurred_end FROM memory_claims WHERE id = ?", [id]).first.flatMap(claim)
    }

    nonisolated private static func claim(_ row: [Database.Value]) -> MemoryClaim? {
        guard let id = row[0] as? Int64, let entity = row[1] as? String, let text = row[2] as? String,
              let ref = row[7] as? String else { return nil }
        let occurredStart = row.count > 9 ? MemoryNote.cleanDay(row[9] as? String) : nil
        let occurredEnd = row.count > 10 ? MemoryNote.cleanDay(row[10] as? String) : nil
        return MemoryClaim(id: id, ref: ref, entity: entity, text: text, date: row[3] as? String ?? "", sources: lines(row[4] as? String),
                           invalidAt: (row[5] as? Double).map(Date.init(timeIntervalSince1970:)), pinned: (row[6] as? Int64 ?? 0) != 0,
                           work: (row[8] as? Int64 ?? 0) != 0, occurredStart: occurredStart, occurredEnd: occurredEnd)
    }

    nonisolated private static func link(_ row: [Database.Value]) -> MemoryLink? {
        guard let type = row[0] as? String, let from = row[1] as? String, let to = row[2] as? String else { return nil }
        return MemoryLink(type: type, from: from, to: to, count: Int(row[3] as? Int64 ?? 0),
                          firstSeen: Date(timeIntervalSince1970: row[4] as? Double ?? 0),
                          lastSeen: Date(timeIntervalSince1970: row[5] as? Double ?? 0), sources: lines(row[6] as? String))
    }

    private static func lastID(_ db: Database.Connection) throws -> Int64 {
        (try db.rows("SELECT last_insert_rowid()").first?.first as? Int64) ?? 0
    }

    nonisolated private static func lines(_ text: String?) -> [String] {
        (text ?? "").split(separator: "\n").map(String.init)
    }

    private static func joined(_ values: [String]) -> String { values.joined(separator: "\n") }

    private static func merged(_ existing: [String], _ more: [String]) -> [String] {
        existing + more.filter { !existing.contains($0) }
    }

    nonisolated private static func day(_ text: String) -> Date? {
        guard MemoryNote.isDay(text) else { return nil }
        let parts = text.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return Calendar.current.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    private static func body(_ lines: [String]) -> String {
        lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    }

    private static func write(_ text: String, to url: URL) throws {
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// `<name>-<8 hex>.md`, the name made of letters and digits, so a file name is safe and stable for the same key.
    private static func fileName(_ name: String, key: String) -> String {
        let slug = name.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
        let digest = SHA256.hash(data: Data(key.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        return "\(slug)-\(digest).md"
    }
}

private extension EntityType {
    /// Where a type sits in a list: the user, then people, projects and the rest.
    var sortRank: Int {
        switch self {
        case .me: return 0
        case .person: return 1
        case .project: return 2
        case .org, .tool, .topic: return 3
        }
    }
}
