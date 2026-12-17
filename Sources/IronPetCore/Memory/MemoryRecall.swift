import Foundation

/// Fused memory recall over full-text search (FTS5), entity-overlap search, and optional
/// extra channels (such as future embedding search). Ranked lists from each channel are merged
/// with Reciprocal Rank Fusion (RRF, `k = 60`) and packed up to a caller-supplied token budget.
package enum MemoryRecall {
    /// Default RRF smoothing constant (`score = sum(1 / (k + rank))`, 1-based rank).
    package static let defaultRRFK: Double = 60

    /// Default per-channel candidate limit fetched before RRF fusion and token-budget packing.
    package static let defaultCandidateLimit = 30

    /// Retrieval channel that produced a ranked list of candidates.
    package enum Channel: String, CaseIterable, Codable, Hashable, Sendable {
        case fts
        case entity
        case embedding

        fileprivate var sortOrder: Int {
            switch self {
            case .fts: return 0
            case .entity: return 1
            case .embedding: return 2
            }
        }
    }

    /// Kind of recalled item. `chat`, `meeting` and `note` mirror `MemoryIndex.Kind` and share
    /// the same `<kind>:<ref>` id format used by `memory_search` and `memory_get`.
    package enum ItemKind: String, CaseIterable, Codable, Hashable, Sendable {
        case chat, meeting, note, link
    }

    /// One candidate returned by a retrieval channel before fusion.
    package struct Candidate: Equatable, Sendable {
        package init(
            id: String,
            kind: ItemKind,
            title: String,
            text: String,
            at: Date,
            entityID: String? = nil,
            claimRef: String? = nil
        ) {
            self.id = id
            self.kind = kind
            self.title = title
            self.text = text
            self.at = at
            self.entityID = entityID
            self.claimRef = claimRef
        }

        /// Stable identifier used to deduplicate and fuse the same item across channels.
        /// Claims use `note:claim:<id>` in both FTS5 and entity-overlap search so RRF combines them.
        package let id: String
        package let kind: ItemKind
        package let title: String
        package let text: String
        package let at: Date
        /// Owning entity id for entity-backed claims and links, when known.
        package let entityID: String?
        /// Public `claim_<hex>` ref for active claims, when known.
        package let claimRef: String?
    }

    /// A candidate after RRF fusion, carrying its fused score, contributing channels and token cost.
    package struct ScoredCandidate: Equatable, Sendable {
        package init(candidate: Candidate, score: Double, channels: [Channel], estimatedTokens: Int) {
            self.candidate = candidate
            self.score = score
            self.channels = channels
            self.estimatedTokens = estimatedTokens
        }

        package let candidate: Candidate
        package let score: Double
        package let channels: [Channel]
        package let estimatedTokens: Int
    }

    /// Outcome of packing fused candidates into a token budget.
    package struct RecallResult: Equatable, Sendable {
        package init(items: [ScoredCandidate], usedTokens: Int, tokenBudget: Int, totalCandidates: Int) {
            self.items = items
            self.usedTokens = usedTokens
            self.tokenBudget = tokenBudget
            self.totalCandidates = totalCandidates
        }

        package let items: [ScoredCandidate]
        package let usedTokens: Int
        package let tokenBudget: Int
        /// Total number of unique fused candidates before budget truncation.
        package let totalCandidates: Int
    }

    /// Extension hook for plugging additional retrieval channels (for example, an embedding index)
    /// into `recall` so they run concurrently with FTS5 and entity-overlap search.
    package struct SearchChannel: Sendable {
        package let channel: Channel
        package let search: @Sendable (_ query: String, _ limit: Int) async -> [Candidate]

        package init(channel: Channel, search: @escaping @Sendable (_ query: String, _ limit: Int) async -> [Candidate]) {
            self.channel = channel
            self.search = search
        }
    }

    // MARK: Token estimation & budget packing

    /// Deterministic token estimate using ~4 characters per token (`ceil(chars / 4)`).
    /// Returns 0 for empty or whitespace-only strings and at least 1 for any non-empty text.
    package static func estimateTokens(_ text: String) -> Int {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }
        return max(1, (trimmed.count + 3) / 4)
    }

    /// Estimated token cost of one candidate as rendered (`title: text`, or `text` when untitled).
    package static func estimateTokens(for candidate: Candidate) -> Int {
        let rendered = candidate.title.isEmpty ? candidate.text : "\(candidate.title): \(candidate.text)"
        return estimateTokens(rendered)
    }

    /// Packs ranked candidates in order until the next item would exceed `tokenBudget`.
    /// Preserves rank order and never exceeds `tokenBudget`; zero/negative budgets or an
    /// oversized first item return an empty list with `usedTokens == 0`.
    package static func packWithinBudget(_ ranked: [ScoredCandidate], tokenBudget: Int) -> RecallResult {
        let budget = max(0, tokenBudget)
        guard budget > 0, !ranked.isEmpty else {
            return RecallResult(items: [], usedTokens: 0, tokenBudget: budget, totalCandidates: ranked.count)
        }
        var kept: [ScoredCandidate] = []
        var used = 0
        for item in ranked {
            let cost = max(0, item.estimatedTokens)
            if used + cost > budget { break }
            kept.append(item)
            used += cost
        }
        return RecallResult(items: kept, usedTokens: used, tokenBudget: budget, totalCandidates: ranked.count)
    }

    // MARK: Reciprocal Rank Fusion

    /// Merges channel-tagged ranked candidate lists with Reciprocal Rank Fusion:
    /// `score(item) = sum(1.0 / (k + rank))` where `rank` is 1-based within each list.
    /// Duplicates within a single list count only at their highest (earliest) rank.
    package static func rrfMerge(
        lists: [(channel: Channel, candidates: [Candidate])],
        k: Double = defaultRRFK
    ) -> [ScoredCandidate] {
        let smoothing = max(1, k)
        // Sort channels into a fixed order so floating-point addition and tie-breaking are deterministic
        // regardless of concurrent task completion order.
        let orderedLists = lists.sorted { $0.channel.sortOrder < $1.channel.sortOrder }

        struct Entry {
            var candidate: Candidate
            var score: Double
            var channels: [Channel]
        }

        var entries: [String: Entry] = [:]
        for (channel, list) in orderedLists {
            var seenInList: Set<String> = []
            var rank = 0
            for candidate in list {
                guard seenInList.insert(candidate.id).inserted else { continue }
                rank += 1
                let contribution = 1.0 / (smoothing + Double(rank))
                if var existing = entries[candidate.id] {
                    existing.score += contribution
                    if !existing.channels.contains(channel) {
                        existing.channels.append(channel)
                    }
                    existing.candidate = preferred(existing.candidate, candidate)
                    entries[candidate.id] = existing
                } else {
                    entries[candidate.id] = Entry(candidate: candidate, score: contribution, channels: [channel])
                }
            }
        }

        let scored = entries.values.map { entry in
            ScoredCandidate(
                candidate: entry.candidate,
                score: entry.score,
                channels: entry.channels.sorted { $0.sortOrder < $1.sortOrder },
                estimatedTokens: estimateTokens(for: entry.candidate)
            )
        }

        return scored.sorted { a, b in
            if abs(a.score - b.score) > 1e-12 { return a.score > b.score }
            if a.channels.count != b.channels.count { return a.channels.count > b.channels.count }
            if a.candidate.at != b.candidate.at { return a.candidate.at > b.candidate.at }
            return a.candidate.id < b.candidate.id
        }
    }

    /// Convenience overload for fusing untagged ranked candidate lists with RRF.
    package static func rrfMerge(lists: [[Candidate]], k: Double = defaultRRFK) -> [ScoredCandidate] {
        let channels = Channel.allCases
        let tagged: [(channel: Channel, candidates: [Candidate])] = lists.enumerated().map { offset, list in
            (channel: channels[offset % channels.count], candidates: list)
        }
        // When more lists than enum cases are passed, fuse each list independently without collapsing ranks.
        if lists.count <= channels.count {
            return rrfMerge(lists: tagged, k: k)
        }
        let smoothing = max(1, k)
        struct Entry {
            var candidate: Candidate
            var score: Double
            var hits: Int
        }
        var entries: [String: Entry] = [:]
        for list in lists {
            var seenInList: Set<String> = []
            var rank = 0
            for candidate in list {
                guard seenInList.insert(candidate.id).inserted else { continue }
                rank += 1
                let contribution = 1.0 / (smoothing + Double(rank))
                if var existing = entries[candidate.id] {
                    existing.score += contribution
                    existing.hits += 1
                    existing.candidate = preferred(existing.candidate, candidate)
                    entries[candidate.id] = existing
                } else {
                    entries[candidate.id] = Entry(candidate: candidate, score: contribution, hits: 1)
                }
            }
        }
        return entries.values.map { entry in
            ScoredCandidate(
                candidate: entry.candidate,
                score: entry.score,
                channels: [],
                estimatedTokens: estimateTokens(for: entry.candidate)
            )
        }.sorted { a, b in
            if abs(a.score - b.score) > 1e-12 { return a.score > b.score }
            if a.candidate.at != b.candidate.at { return a.candidate.at > b.candidate.at }
            return a.candidate.id < b.candidate.id
        }
    }

    /// When two channels return the same item (for example, FTS5 with a truncated snippet and entity
    /// search with the full claim text and `claimRef`), keep the richer representation.
    private static func preferred(_ current: Candidate, _ incoming: Candidate) -> Candidate {
        if current.claimRef == nil, incoming.claimRef != nil { return incoming }
        if incoming.claimRef == nil, current.claimRef != nil { return current }
        if incoming.entityID != nil, current.entityID == nil { return incoming }
        if incoming.text.count > current.text.count { return incoming }
        return current
    }

    // MARK: End-to-end fused recall

    /// Runs FTS5 search, entity-overlap search and any `extraChannels` concurrently, fuses the
    /// ranked lists via RRF (`k = 60`), and packs results up to `tokenBudget`.
    package static func recall(
        query: String,
        tokenBudget: Int,
        store: EntityMemoryStore,
        index: MemoryIndex? = nil,
        kinds: Set<ItemKind>? = nil,
        since: Date? = nil,
        until: Date? = nil,
        candidateLimit: Int = defaultCandidateLimit,
        k: Double = defaultRRFK,
        extraChannels: [SearchChannel] = []
    ) async -> RecallResult {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, tokenBudget > 0 else {
            return RecallResult(items: [], usedTokens: 0, tokenBudget: max(0, tokenBudget), totalCandidates: 0)
        }
        let (storeDB, resolvedIndex) = await MainActor.run { (store.database, index ?? store.index) }
        return await recall(
            query: trimmed,
            tokenBudget: tokenBudget,
            database: storeDB,
            index: resolvedIndex,
            kinds: kinds,
            since: since,
            until: until,
            candidateLimit: candidateLimit,
            k: k,
            extraChannels: extraChannels
        )
    }

    /// Core concurrent recall over a thread-safe `Database` and `MemoryIndex`.
    package static func recall(
        query: String,
        tokenBudget: Int,
        database: Database,
        index: MemoryIndex,
        kinds: Set<ItemKind>? = nil,
        since: Date? = nil,
        until: Date? = nil,
        candidateLimit: Int = defaultCandidateLimit,
        k: Double = defaultRRFK,
        extraChannels: [SearchChannel] = []
    ) async -> RecallResult {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, tokenBudget > 0 else {
            return RecallResult(items: [], usedTokens: 0, tokenBudget: max(0, tokenBudget), totalCandidates: 0)
        }
        let limit = max(1, min(candidateLimit, 100))

        let lists: [(channel: Channel, candidates: [Candidate])] = await withTaskGroup(
            of: (channel: Channel, candidates: [Candidate]).self
        ) { group in
            group.addTask {
                (.fts, ftsSearch(trimmed, index: index, kinds: kinds, since: since, until: until, limit: limit))
            }
            group.addTask {
                (.entity, entityOverlapSearch(trimmed, database: database, kinds: kinds, since: since, until: until, limit: limit))
            }
            for extra in extraChannels {
                group.addTask {
                    (extra.channel, await extra.search(trimmed, limit))
                }
            }
            var collected: [(channel: Channel, candidates: [Candidate])] = []
            for await result in group {
                if !result.candidates.isEmpty {
                    collected.append(result)
                }
            }
            return collected
        }

        let fused = rrfMerge(lists: lists, k: k)
        return packWithinBudget(fused, tokenBudget: tokenBudget)
    }

    /// Synchronous variant of `recall` for synchronous callers such as `MemoryMCP`.
    package static func recallSync(
        query: String,
        tokenBudget: Int,
        database: Database,
        index: MemoryIndex,
        kinds: Set<ItemKind>? = nil,
        since: Date? = nil,
        until: Date? = nil,
        candidateLimit: Int = defaultCandidateLimit,
        k: Double = defaultRRFK
    ) -> RecallResult {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, tokenBudget > 0 else {
            return RecallResult(items: [], usedTokens: 0, tokenBudget: max(0, tokenBudget), totalCandidates: 0)
        }
        let limit = max(1, min(candidateLimit, 100))
        let fts = ftsSearch(trimmed, index: index, kinds: kinds, since: since, until: until, limit: limit)
        let entity = entityOverlapSearch(trimmed, database: database, kinds: kinds, since: since, until: until, limit: limit)
        let lists: [(channel: Channel, candidates: [Candidate])] = [
            (.fts, fts),
            (.entity, entity),
        ].filter { !$0.candidates.isEmpty }
        let fused = rrfMerge(lists: lists, k: k)
        return packWithinBudget(fused, tokenBudget: tokenBudget)
    }

    // MARK: FTS5 channel

    /// Full-text search over `memory_docs` via `MemoryIndex`. Tries strict all-words match first;
    /// if a multi-word natural-language query has no strict match, falls back to an FTS5 `OR` query
    /// over its content words ordered by BM25 rank.
    package static func ftsSearch(
        _ query: String,
        index: MemoryIndex,
        kinds: Set<ItemKind>? = nil,
        since: Date? = nil,
        until: Date? = nil,
        limit: Int = defaultCandidateLimit
    ) -> [Candidate] {
        let ftsKinds: Set<MemoryIndex.Kind>?
        if let kinds {
            var mapped: Set<MemoryIndex.Kind> = []
            if kinds.contains(.chat) { mapped.insert(.chat) }
            if kinds.contains(.meeting) { mapped.insert(.meeting) }
            if kinds.contains(.note) { mapped.insert(.note) }
            guard !mapped.isEmpty else { return [] }
            ftsKinds = mapped
        } else {
            ftsKinds = nil
        }

        let strictHits = index.search(query, kinds: ftsKinds, since: since, until: until, limit: limit)
        if !strictHits.isEmpty {
            return strictHits.map(candidate(from:))
        }

        // Fall back to OR over content words when a multi-word query finds no strict AND hit.
        let tokens = contentWords(query)
        guard tokens.count > 1 else { return [] }
        let orMatch = tokens.map { "\"\($0)\"" }.joined(separator: " OR ")
        return rawFTSSearch(match: orMatch, database: index.database, kinds: ftsKinds, since: since, until: until, limit: limit)
            .map(candidate(from:))
    }

    private static func rawFTSSearch(
        match: String,
        database: Database,
        kinds: Set<MemoryIndex.Kind>?,
        since: Date?,
        until: Date?,
        limit: Int
    ) -> [MemoryIndex.Hit] {
        var clauses = ["memory_fts MATCH ?"], args: [Database.Value] = [match]
        if let kinds, !kinds.isEmpty {
            clauses.append("d.kind IN (\(kinds.map { _ in "?" }.joined(separator: ", ")))")
            args += kinds.map(\.rawValue).sorted()
        }
        if let since { clauses.append("d.at >= ?"); args.append(since.timeIntervalSince1970) }
        if let until { clauses.append("d.at < ?"); args.append(until.timeIntervalSince1970) }
        args.append(max(1, min(limit, 100)))
        let sql = """
            SELECT d.kind, d.ref, d.at, d.title, snippet(memory_fts, 0, '[', ']', '…', 24)
            FROM memory_fts JOIN memory_docs d ON d.id = memory_fts.rowid
            WHERE \(clauses.joined(separator: " AND ")) ORDER BY rank, d.at DESC LIMIT ?
            """
        let rows = (try? database.read { try $0.rows(sql, args) }) ?? []
        return rows.compactMap { row in
            guard let kind = (row[0] as? String).flatMap(MemoryIndex.Kind.init(rawValue:)),
                  let ref = row[1] as? String else { return nil }
            return MemoryIndex.Hit(
                kind: kind,
                ref: ref,
                at: Date(timeIntervalSince1970: row[2] as? Double ?? 0),
                title: row[3] as? String ?? "",
                snippet: row[4] as? String ?? ""
            )
        }
    }

    private static func candidate(from hit: MemoryIndex.Hit) -> Candidate {
        let kind: ItemKind
        switch hit.kind {
        case .chat: kind = .chat
        case .meeting: kind = .meeting
        case .note: kind = .note
        }
        return Candidate(
            id: "\(hit.kind.rawValue):\(hit.ref)",
            kind: kind,
            title: hit.title,
            text: hit.snippet,
            at: hit.at
        )
    }

    // MARK: Entity-overlap channel

    /// Finds entities whose name, alias or identifier appears in `query` and returns their active
    /// claims and links ranked by match strength, word overlap and recency.
    package static func entityOverlapSearch(
        _ query: String,
        database: Database,
        kinds: Set<ItemKind>? = nil,
        since: Date? = nil,
        until: Date? = nil,
        limit: Int = defaultCandidateLimit
    ) -> [Candidate] {
        let wantNotes = kinds == nil || kinds!.contains(.note)
        let wantLinks = kinds == nil || kinds!.contains(.link)
        guard wantNotes || wantLinks else { return [] }

        let entities = loadEntities(from: database)
        guard !entities.isEmpty else { return [] }

        let matched = matchedEntities(in: query, from: entities)
        guard !matched.isEmpty else { return [] }

        let entityNames = Dictionary(uniqueKeysWithValues: entities.map { ($0.id, $0.name) })
        let queryWords = Set(contentWords(query))
        var candidates: [Candidate] = []
        var seenLinkIDs: Set<String> = []

        for entity in matched {
            if wantNotes {
                let claims = loadActiveClaims(of: entity.id, from: database)
                let rankedClaims = claims.enumerated().sorted { a, b in
                    let overlapA = Set(contentWords(a.element.text)).intersection(queryWords).count
                    let overlapB = Set(contentWords(b.element.text)).intersection(queryWords).count
                    if overlapA != overlapB { return overlapA > overlapB }
                    if a.element.pinned != b.element.pinned { return a.element.pinned }
                    if a.element.date != b.element.date { return a.element.date > b.element.date }
                    return a.offset < b.offset
                }.map(\.element)

                for claim in rankedClaims {
                    let at = parseDay(claim.date) ?? Date.distantPast
                    if let since, at < since { continue }
                    if let until, at >= until { continue }
                    candidates.append(Candidate(
                        id: "note:\(MemoryIndex.claimRef(claim.id))",
                        kind: .note,
                        title: pageTitle(entity),
                        text: claim.text,
                        at: at,
                        entityID: entity.id,
                        claimRef: claim.ref
                    ))
                    if candidates.count >= limit { return candidates }
                }
            }

            if wantLinks {
                let links = loadLinks(of: entity.id, from: database)
                for link in links {
                    if let since, link.lastSeen < since { continue }
                    if let until, link.lastSeen >= until { continue }
                    let linkID = "link:\(link.from)|\(link.type)|\(link.to)"
                    guard seenLinkIDs.insert(linkID).inserted else { continue }
                    let fromName = entityNames[link.from] ?? link.from
                    let toName = entityNames[link.to] ?? link.to
                    candidates.append(Candidate(
                        id: linkID,
                        kind: .link,
                        title: pageTitle(entity),
                        text: "\(fromName) \(link.type) \(toName)",
                        at: link.lastSeen,
                        entityID: entity.id
                    ))
                    if candidates.count >= limit { return candidates }
                }
            }
        }

        return candidates
    }

    /// Entities mentioned in `query` by identifier, full name/alias, or person first/last name,
    /// sorted by match strength (identifier > name/alias > person name part), then mentions.
    package static func matchedEntities(in query: String, from entities: [MemoryEntity]) -> [MemoryEntity] {
        let lowerQuery = query.lowercased()
        let foldedQuery = EntityMatcher.fold(query)
        guard !foldedQuery.isEmpty else { return [] }
        let paddedFolded = " " + foldedQuery + " "
        let foldedWords = Set(foldedQuery.split(separator: " ").map(String.init))

        // Built-in aliases on `me` ("me", "about me") should not match arbitrary questions like "tell me about Ana".
        let genericMeAliases: Set<String> = ["me", "about me"]

        var scored: [(entity: MemoryEntity, strength: Int)] = []
        for entity in entities {
            var strength = 0

            // 1. Identifiers (email, repo key, domain) — exact token/boundary match on lowercased query.
            for identifier in entity.identifiers {
                let key = identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard key.count >= 3 else { continue }
                if containsBounded(key, in: lowerQuery) {
                    strength = max(strength, 3)
                }
            }

            // 2. Name and aliases (including bracketed acronyms such as "Self Service Portal (SSP)").
            let names = [entity.name] + entity.aliases
            for rawName in names {
                let folded = EntityMatcher.fold(rawName)
                guard !folded.isEmpty else { continue }
                if entity.type == .me, genericMeAliases.contains(folded) { continue }
                if matchesPhrase(folded, inPadded: paddedFolded, words: foldedWords) {
                    strength = max(strength, 2)
                }
                // Also match bracketed acronym or base name inside "Name (ACR)"
                if let open = rawName.lastIndex(of: "("), let close = rawName.lastIndex(of: ")"), open < close {
                    let base = EntityMatcher.fold(String(rawName[..<open]))
                    let inner = EntityMatcher.fold(String(rawName[rawName.index(after: open)..<close]))
                    if matchesPhrase(base, inPadded: paddedFolded, words: foldedWords)
                        || matchesPhrase(inner, inPadded: paddedFolded, words: foldedWords) {
                        strength = max(strength, 2)
                    }
                }
            }

            // 3. Person first/last name part (3+ chars) when full name did not already match.
            if strength == 0, entity.type == .person {
                let parts = EntityMatcher.fold(entity.name).split(separator: " ").map(String.init)
                if parts.count > 1, parts.contains(where: { $0.count >= 3 && !stopWords.contains($0) && foldedWords.contains($0) }) {
                    strength = 1
                }
            }

            if strength > 0 {
                scored.append((entity, strength))
            }
        }

        return scored.sorted { a, b in
            if a.strength != b.strength { return a.strength > b.strength }
            if a.entity.mentions != b.entity.mentions { return a.entity.mentions > b.entity.mentions }
            return a.entity.id < b.entity.id
        }.map(\.entity)
    }

    private static func matchesPhrase(_ folded: String, inPadded padded: String, words: Set<String>) -> Bool {
        guard folded.count >= 2 else { return false }
        if folded.contains(" ") {
            return padded.contains(" \(folded) ")
        }
        if folded.count == 2, stopWords.contains(folded) { return false }
        return words.contains(folded)
    }

    /// Checks whether `needle` appears in `haystack` without being glued to adjacent alphanumeric
    /// characters, so `ana@acme.com` matches inside `"ask ana@acme.com?"` but `acme.com` does not
    /// match inside `notacme.company`.
    private static func containsBounded(_ needle: String, in haystack: String) -> Bool {
        var start = haystack.startIndex
        while let range = haystack.range(of: needle, range: start..<haystack.endIndex) {
            let beforeOK: Bool
            if range.lowerBound == haystack.startIndex {
                beforeOK = true
            } else {
                let prev = haystack[haystack.index(before: range.lowerBound)]
                beforeOK = !prev.isLetter && !prev.isNumber
            }
            let afterOK: Bool
            if range.upperBound == haystack.endIndex {
                afterOK = true
            } else {
                let next = haystack[range.upperBound]
                afterOK = !next.isLetter && !next.isNumber
            }
            if beforeOK && afterOK { return true }
            start = range.upperBound
        }
        return false
    }

    // MARK: Database reads

    private static func loadEntities(from database: Database) -> [MemoryEntity] {
        (try? database.read { db in
            try db.rows("SELECT id, type, name, aliases, identifiers, mentions, ref, sources FROM memory_entities").compactMap { row in
                guard let id = row[0] as? String,
                      let type = (row[1] as? String).flatMap(EntityType.init(rawValue:)),
                      let name = row[2] as? String,
                      let ref = row[6] as? String else { return nil }
                return MemoryEntity(
                    id: id,
                    ref: ref,
                    type: type,
                    name: name,
                    aliases: splitLines(row[3] as? String),
                    identifiers: splitLines(row[4] as? String),
                    mentions: Int(row[5] as? Int64 ?? 0),
                    sources: splitLines(row[7] as? String)
                )
            }
        }) ?? []
    }

    private static func loadActiveClaims(of entityID: String, from database: Database) -> [MemoryClaim] {
        (try? database.read { db in
            try db.rows(
                "SELECT id, entity, text, date, sources, invalid_at, pinned, ref, work FROM memory_claims WHERE entity = ? AND invalid_at IS NULL ORDER BY date DESC, id DESC",
                [entityID]
            ).compactMap { row in
                guard let id = row[0] as? Int64,
                      let entity = row[1] as? String,
                      let text = row[2] as? String,
                      let ref = row[7] as? String else { return nil }
                return MemoryClaim(
                    id: id,
                    ref: ref,
                    entity: entity,
                    text: text,
                    date: row[3] as? String ?? "",
                    sources: splitLines(row[4] as? String),
                    invalidAt: (row[5] as? Double).map(Date.init(timeIntervalSince1970:)),
                    pinned: (row[6] as? Int64 ?? 0) != 0,
                    work: (row[8] as? Int64 ?? 0) != 0
                )
            }
        }) ?? []
    }

    private static func loadLinks(of entityID: String, from database: Database) -> [MemoryLink] {
        (try? database.read { db in
            try db.rows(
                "SELECT type, from_entity, to_entity, count, first_seen, last_seen, sources FROM memory_links WHERE from_entity = ? OR to_entity = ? ORDER BY count DESC, last_seen DESC",
                [entityID, entityID]
            ).compactMap { row in
                guard let type = row[0] as? String,
                      let from = row[1] as? String,
                      let to = row[2] as? String else { return nil }
                return MemoryLink(
                    type: type,
                    from: from,
                    to: to,
                    count: Int(row[3] as? Int64 ?? 0),
                    firstSeen: Date(timeIntervalSince1970: row[4] as? Double ?? 0),
                    lastSeen: Date(timeIntervalSince1970: row[5] as? Double ?? 0),
                    sources: splitLines(row[6] as? String)
                )
            }
        }) ?? []
    }

    private static func pageTitle(_ entity: MemoryEntity) -> String {
        switch entity.type {
        case .me: return "About me"
        case .person: return "Person · \(entity.name)"
        case .project: return "Project · \(entity.name)"
        case .org, .tool, .topic: return "\(entity.type.rawValue.capitalized) · \(entity.name)"
        }
    }

    private static func splitLines(_ text: String?) -> [String] {
        (text ?? "").split(separator: "\n").map(String.init)
    }

    private static func parseDay(_ text: String) -> Date? {
        guard MemoryNote.isDay(text) else { return nil }
        let parts = text.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return Calendar.current.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    private static func contentWords(_ text: String) -> [String] {
        var seen: Set<String> = []
        return EntityMatcher.fold(text)
            .split(separator: " ")
            .map(String.init)
            .filter { $0.count >= 3 && !stopWords.contains($0) && seen.insert($0).inserted }
    }

    private static let stopWords: Set<String> = [
        "a", "an", "and", "are", "as", "at", "be", "by", "did", "do", "does", "for", "from",
        "had", "has", "have", "he", "her", "his", "how", "in", "is", "it", "its", "me", "my",
        "no", "not", "of", "on", "or", "our", "she", "so", "that", "the", "their", "them",
        "there", "these", "they", "this", "to", "up", "us", "was", "we", "were", "what",
        "when", "where", "which", "who", "why", "will", "with", "you", "your",
    ]
}
