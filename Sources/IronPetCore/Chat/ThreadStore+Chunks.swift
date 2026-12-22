import Foundation

/// How a thread's items are stored (format 2). The thread's header `<id>.d/header.json` holds its fields and `count`, never its items.
/// The items live beside it in `<id>.d/NNNNNN.json`, each file a JSON array of `chunkSize` items by position in the thread (the last
/// one holds the rest). No `<id>.json` is left, so a build from before the change, which lists only those files, never sees the thread.
/// A read of the newest page opens the last one or two chunk files, and a save writes the chunks that changed, so neither touches the
/// older thousands. A file `<id>.json` without `count` is format 1, with every item inline. The first read that needs items splits it into chunks, moves
/// its header into the folder and removes the file.
extension ThreadStore {
    /// Items per chunk file.
    package static let chunkSize = 50
    /// The items a chat window reads when it opens a thread and for each step back. The phone asks for the same number.
    package static let pageSize = 50

    /// How many items were decoded from chunk files and from format 1 files. A test reads it to check that an open reads one page.
    package nonisolated(unsafe) static var itemDecodeCount = 0
    /// How many chunk files were written. A test reads it to check that a save writes only what changed.
    package nonisolated(unsafe) static var chunkWriteCount = 0

    private static let lock = NSRecursiveLock()

    /// What the files hold for the newest items of a thread, as the last save or read left it, with the stamp of the header file then.
    /// A save compares the items it gets with it and writes only the chunks that differ. A header file with another stamp, such as one
    /// a test deleted or sync replaced, drops it.
    private struct Known {
        var start: Int
        var items: [ChatSession.Item]
        var stamp: String
        var end: Int { start + items.count }
    }

    private nonisolated(unsafe) static var known: [String: Known] = [:]
    /// The chunk number each item was last seen in, per thread file. A hint: a lookup checks the chunk before it trusts it.
    private nonisolated(unsafe) static var chunkOf: [String: [UUID: Int]] = [:]

    private static func chunkDirectory(_ id: String) -> URL { folder(id) }

    private static func chunkFile(_ id: String, _ number: Int) -> URL {
        chunkDirectory(id).appendingPathComponent(String(format: "%06d.json", number))
    }

    private static func key(_ id: String) -> String { file(id).path }

    // MARK: Saving

    /// Writes `thread`: its header, and its items from `windowStart` on. The saved items before `windowStart` stay as they are, so a chat
    /// that holds only its newest items saves without reading the rest. A thread with `windowStart` 0 replaces every item.
    package static func save(_ thread: ChatThread) {
        if let database {
            var reported = thread
            var removed: [UUID] = []
            do {
                let result = try dbSave(thread, in: database)
                reported.items = result.changed
                removed = result.removed
            } catch {
                NSLog("ironpet: could not save thread \(thread.id) in database: \(error)")
                return
            }
            SyncFiles.shared?.threadInDatabase(reported)
            didSave?(reported, removed)
            return
        }
        var reported = thread
        var removed: [UUID] = []
        lock.lock()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let id = thread.id
            // A window that starts after the first item needs the saved items before it, so a file in the old format is split first.
            if thread.windowStart > 0, known[key(id)] == nil { try migrate(id) }
            let result = try write(thread)
            reported.items = result.changed
            removed = result.removed
        } catch {
            lock.unlock()
            NSLog("ironpet: could not save thread \(thread.id): \(error)")
            return
        }
        lock.unlock()
        // After the file: when the log write fails, the next launch's catch-up logs the file.
        SyncFiles.shared?.thread(reported, file: file(thread.id))
        didSave?(reported, removed)
    }

    private static func write(_ thread: ChatThread) throws -> (changed: [ChatSession.Item], removed: [UUID]) {
        let id = thread.id, start = thread.windowStart, window = thread.items
        let total = start + window.count
        let now = known[key(id)].flatMap { $0.stamp == SyncFiles.stamp(file(id)) ? $0 : nil }
        try FileManager.default.createDirectory(at: chunkDirectory(id), withIntermediateDirectories: true)
        let size = chunkSize
        var changed: [ChatSession.Item] = []
        var gone: [UUID] = []
        if let now {
            for (offset, item) in window.enumerated() {
                let index = start + offset
                if index < now.start || index >= now.end || now.items[index - now.start] != item { changed.append(item) }
            }
            let kept = Set(window.map(\.id))
            gone = now.items.filter { !kept.contains($0.id) }.map(\.id)
        } else {
            changed = window
        }
        var map = chunkOf[key(id)] ?? [:]
        if total > 0, start / size <= (total - 1) / size {
            for number in (start / size)...((total - 1) / size) {
                let low = number * size, high = min(low + size, total)
                let from = max(low, start)
                let slice = window[(from - start)..<(high - start)]
                // The same items in the same chunk as the last save need no write, unless the file is gone.
                if let now, now.start <= from, high <= now.end, high == min(low + size, now.end),
                   slice.elementsEqual(now.items[(from - now.start)..<(high - now.start)]),
                   FileManager.default.fileExists(atPath: chunkFile(id, number).path) { continue }
                var items: [ChatSession.Item] = []
                if low < start {
                    let before = try readChunk(id, number)
                    guard before.count >= start - low else { throw CocoaError(.fileReadCorruptFile) }
                    items = Array(before.prefix(start - low))
                }
                items += slice
                try encoder.encode(items).write(to: chunkFile(id, number), options: .atomic)
                chunkWriteCount += 1
                for item in items { map[item.id] = number }
            }
        }
        // Chunks past the end, left by a thread that got shorter.
        let last = total == 0 ? -1 : (total - 1) / size
        for url in (try? FileManager.default.contentsOfDirectory(at: chunkDirectory(id), includingPropertiesForKeys: nil)) ?? [] {
            if let number = Int(url.deletingPathExtension().lastPathComponent), number > last { try? FileManager.default.removeItem(at: url) }
        }
        var header = thread
        header.items = []
        header.storedCount = total
        try encoder.encode(header).write(to: file(id), options: .atomic)
        // The header is in place, so the single file of format 1 is no longer the thread's. The change log's row follows the thread.
        if FileManager.default.fileExists(atPath: legacyFile(id).path) {
            try FileManager.default.removeItem(at: legacyFile(id))
            SyncFiles.shared?.moved(from: legacyFile(id), to: file(id))
        }
        known[key(id)] = Known(start: start, items: window, stamp: SyncFiles.stamp(file(id)))
        chunkOf[key(id)] = map
        // The store keeps the items of a few threads, the ones saved last. A sync pass that writes thousands keeps none of them.
        while known.count > 8, let other = known.keys.first(where: { $0 != key(id) }) { known[other] = nil; chunkOf[other] = nil }
        return (changed, gone)
    }

    /// Deletes a thread's files and what the store remembers of it. The change log's delete is the caller's.
    package static func delete(_ id: String) {
        if let database {
            dbDelete(id, in: database)
            return
        }
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: legacyFile(id))
        try? FileManager.default.removeItem(at: chunkDirectory(id))
        known[key(id)] = nil
        chunkOf[key(id)] = nil
    }

    // MARK: Reading

    /// How many files `load` and `all` decoded. Tests read it to check that a save does not decode a thread.
    package nonisolated(unsafe) static var decodeCount = 0

    /// A thread with every item. For the scans that read all the text. A chat reads `tail` and `page` instead.
    package static func load(_ id: String) -> ChatThread? {
        header(id).map(hydrate)
    }

    /// A thread as its header file holds it, without reading chunks. A thread saved with paging has no items here (`storedCount` is its
    /// count), and one in the old format has them inline. The file is not changed.
    package static func header(_ id: String) -> ChatThread? {
        if let database { return dbHeader(id, in: database) }
        lock.lock()
        defer { lock.unlock() }
        return readHeaderFile(id)
    }

    /// `header` for a read that needs the chunks: a thread in the old format is split into chunks first.
    private static func chunkedHeader(_ id: String) -> ChatThread? {
        guard var thread = readHeaderFile(id) else { return nil }
        if thread.storedCount == nil {
            guard (try? migrate(id)) != nil, let migrated = readHeaderFile(id) else { return nil }
            thread = migrated
        }
        thread.items = []
        return thread
    }

    /// The newest `limit` items of a thread, with its header: `storedCount` items in all, and `windowStart` the index of the first one
    /// returned. With `track`, a chat takes the thread up: the next `save` of its items writes only the chunks that changed.
    package static func tail(_ id: String, limit: Int = pageSize, track: Bool = false) -> ChatThread? {
        if let database { return dbTail(id, limit: limit, in: database) }
        lock.lock()
        defer { lock.unlock() }
        guard var thread = chunkedHeader(id), let count = thread.storedCount else { return nil }
        let start = max(0, count - max(limit, 0))
        guard let items = try? read(id, from: start, to: count) else { return nil }
        thread.items = items
        thread.windowStart = start
        if track { known[key(id)] = Known(start: start, items: items, stamp: SyncFiles.stamp(file(id))) }
        return thread
    }

    /// `limit` items that precede the item `before`, oldest first, and whether the thread holds older ones than those. With `visible`,
    /// only items it accepts count and come back. Nil when no item has the id `before`, so a client never merges a page it cannot place.
    /// `before` nil starts at the end.
    package static func page(_ id: String, before: UUID?, limit: Int, visible: ((ChatSession.Item) -> Bool)? = nil) -> (items: [ChatSession.Item], hasMore: Bool, start: Int)? {
        if let database {
            guard let count = dbHeader(id, in: database)?.storedCount else { return nil }
            var end = count
            if let before {
                guard let idx = dbPosition(of: before, in: id, in: database) else { return nil }
                end = idx
            }
            return dbPage(id, endingAt: end, limit: limit, visible: visible, in: database)
        }
        lock.lock()
        defer { lock.unlock() }
        guard let count = chunkedHeader(id)?.storedCount else { return nil }
        var end = count
        if let before {
            guard let index = index(of: before, in: id, count: count) else { return nil }
            end = index
        }
        return page(id, endingAt: end, limit: limit, visible: visible)
    }

    /// `page` for the items before position `end` of the thread.
    package static func page(_ id: String, endingAt end: Int, limit: Int, visible: ((ChatSession.Item) -> Bool)? = nil) -> (items: [ChatSession.Item], hasMore: Bool, start: Int)? {
        if let database { return dbPage(id, endingAt: end, limit: limit, visible: visible, in: database) }
        lock.lock()
        defer { lock.unlock() }
        guard chunkedHeader(id)?.storedCount != nil else { return nil }
        var picked: [ChatSession.Item] = []
        var first = end
        var position = end
        while position > 0 {
            let number = (position - 1) / chunkSize
            let base = number * chunkSize
            guard let chunk = try? readChunk(id, number) else { return nil }
            position = min(position, base + chunk.count)
            while position > base {
                position -= 1
                let item = chunk[position - base]
                guard visible?(item) ?? true else { continue }
                if picked.count == limit { return (picked.reversed(), true, first) }
                picked.append(item)
                first = position
            }
        }
        return (picked.reversed(), false, first)
    }

    /// `limit` of the items `visible` accepts, oldest first, before the item `before` of a chat that holds `window`, the newest items of
    /// `thread`, with `earlier` saved items before it. The window comes first, then the store, so the older thousands are read a chunk
    /// at a time and only as far back as the page reaches. Also whether older ones exist. Nil when `before` names an item neither has.
    package static func page(window: [ChatSession.Item], earlier: Int, thread: String?, before: UUID?, limit: Int,
                             visible: ((ChatSession.Item) -> Bool)? = nil) -> (items: [ChatSession.Item], hasMore: Bool)? {
        var end = window.count
        if let before {
            if let index = window.firstIndex(where: { $0.id == before }) {
                end = index
            } else if earlier > 0, let thread, let position = position(of: before, in: thread), position < earlier {
                return page(thread, endingAt: position, limit: limit, visible: visible).map { ($0.items, $0.hasMore) }
            } else {
                return nil
            }
        }
        // One more than asked for tells whether older ones exist.
        var picked: [ChatSession.Item] = []
        var index = end
        while index > 0, picked.count <= limit {
            index -= 1
            if visible?(window[index]) ?? true { picked.append(window[index]) }
        }
        if picked.count <= limit, earlier > 0, let thread,
           let older = page(thread, endingAt: earlier, limit: limit + 1 - picked.count, visible: visible) {
            picked += older.items.reversed()
        }
        return (Array(picked.prefix(limit).reversed()), picked.count > limit)
    }

    /// The items at positions `range` of the thread. For a chat window that grows backward to a given item.
    package static func items(_ id: String, from lower: Int, to upper: Int) -> [ChatSession.Item]? {
        if let database {
            guard dbHeader(id, in: database) != nil else { return nil }
            return dbItems(id, from: lower, to: upper, in: database)
        }
        lock.lock()
        defer { lock.unlock() }
        guard chunkedHeader(id)?.storedCount != nil else { return nil }
        return try? read(id, from: lower, to: upper)
    }

    /// The position of the item in the thread, or nil.
    package static func position(of item: UUID, in id: String) -> Int? {
        if let database { return dbPosition(of: item, in: id, in: database) }
        lock.lock()
        defer { lock.unlock() }
        guard let count = chunkedHeader(id)?.storedCount else { return nil }
        return index(of: item, in: id, count: count)
    }

    /// The ids of the items `matches` accepts, oldest first, over the whole saved thread. One chunk is decoded at a time.
    package static func search(_ id: String, matches: (ChatSession.Item) -> Bool) -> [UUID] {
        if let database { return dbSearch(id, matches: matches, in: database) }
        lock.lock()
        defer { lock.unlock() }
        guard let count = chunkedHeader(id)?.storedCount, count > 0 else { return [] }
        var found: [UUID] = []
        for number in 0...((count - 1) / chunkSize) {
            guard let chunk = try? readChunk(id, number) else { continue }
            for item in chunk where matches(item) { found.append(item.id) }
        }
        return found
    }

    /// Calls `body` with every item of the saved thread, oldest first, decoding one chunk at a time.
    package static func forEach(_ id: String, _ body: (ChatSession.Item) -> Void) {
        if let database { dbForEach(id, in: database, body); return }
        lock.lock()
        defer { lock.unlock() }
        guard let count = chunkedHeader(id)?.storedCount, count > 0 else { return }
        for number in 0...((count - 1) / chunkSize) {
            guard let chunk = try? readChunk(id, number) else { continue }
            chunk.forEach(body)
        }
    }

    /// `thread` with every item, for a scan that reads the whole text. A thread in the old format has them already.
    package static func hydrate(_ thread: ChatThread) -> ChatThread {
        if let database { return dbHydrate(thread, in: database) }
        guard let count = thread.storedCount else { return thread }
        lock.lock()
        defer { lock.unlock() }
        // A list holds a thread in the old format as a header with a count, so its file is split before the chunks are read.
        if count > 0, !FileManager.default.fileExists(atPath: chunkFile(thread.id, 0).path) { _ = chunkedHeader(thread.id) }
        var full = thread
        full.items = (try? read(thread.id, from: 0, to: count)) ?? []
        return full
    }

    /// The last item of a thread, or nil for an empty one.
    package static func lastItem(_ id: String) -> ChatSession.Item? {
        tail(id, limit: 1)?.items.last
    }

    /// Splits a format 1 file into chunks and rewrites its header. A thread already split is left as it is.
    private static func migrate(_ id: String) throws {
        guard let legacy = readHeaderFile(id), legacy.storedCount == nil else { return }
        var thread = legacy
        thread.windowStart = 0
        known[key(id)] = nil
        _ = try write(thread)
    }

    /// A thread that has a header and also an `<id>.json`: a build from before paging, started on the same data, wrote the file when
    /// sync gave it the thread, and it is a whole thread (`applySynced` builds it from the change log). When it is newer than the
    /// header it replaces the thread's items and header, split into chunks again, so what that build added is not hidden. Either way
    /// the file is moved into the thread's folder as `stray-<time>.json`, which the store never reads, so none is left for the next look and nothing is deleted. A file with fewer messages than the header never replaces it.
    static func absorb(single: URL, header: URL) {
        lock.lock()
        defer { lock.unlock() }
        guard let older = (try? Data(contentsOf: header)).flatMap(decode),
              let stray = (try? Data(contentsOf: single)).flatMap(decode), stray.storedCount == nil else {
            // Not a thread in the old format: leave it alone.
            return
        }
        // A file with fewer messages than the header could be missing some (the other build leaves out one it cannot decode), so the
        // header keeps its messages and only a file that has at least as many replaces it.
        // The file is kept in the thread's folder under a name the store never reads (chunks are numbers), whatever happens next.
        let backup = header.deletingLastPathComponent().appendingPathComponent("stray-\(Int(Date().timeIntervalSince1970 * 1000)).json")
        do { try FileManager.default.copyItem(at: single, to: backup) } catch {
            NSLog("ironpet: could not back up \(single.lastPathComponent), left in place: \(error)")
            return
        }
        NSLog("ironpet: \(single.lastPathComponent) beside \(header.deletingLastPathComponent().lastPathComponent) kept as \(backup.lastPathComponent)")
        if stray.updatedAt > older.updatedAt, stray.items.count >= (older.storedCount ?? older.items.count) {
            var whole = stray
            whole.windowStart = 0
            known[key(stray.id)] = nil
            if (try? write(whole)) == nil {
                // The file stays where it is and the next look copies it again, so this copy is not left to pile up.
                try? FileManager.default.removeItem(at: backup)
                return
            }
        } else {
            try? FileManager.default.removeItem(at: single)
            SyncFiles.shared?.moved(from: single, to: header)
        }
    }

    private static func readHeaderFile(_ id: String) -> ChatThread? {
        if FileManager.default.fileExists(atPath: legacyFile(id).path), FileManager.default.fileExists(atPath: file(id).path) {
            absorb(single: legacyFile(id), header: file(id))
        }
        decodeCount += 1
        let data = (try? Data(contentsOf: file(id))) ?? (try? Data(contentsOf: legacyFile(id)))
        guard let thread = data.flatMap(decode) else { return nil }
        if thread.storedCount == nil { itemDecodeCount += thread.items.count }
        return thread
    }

    private static func readChunk(_ id: String, _ number: Int) throws -> [ChatSession.Item] {
        let items = try decoder.decode([ChatSession.Item].self, from: Data(contentsOf: chunkFile(id, number)))
        itemDecodeCount += items.count
        var map = chunkOf[key(id)] ?? [:]
        for item in items { map[item.id] = number }
        chunkOf[key(id)] = map
        return items
    }

    private static func read(_ id: String, from lower: Int, to upper: Int) throws -> [ChatSession.Item] {
        guard lower < upper else { return [] }
        var items: [ChatSession.Item] = []
        for number in (lower / chunkSize)...((upper - 1) / chunkSize) {
            let chunk = try readChunk(id, number)
            let first = number * chunkSize
            let from = max(lower, first) - first, to = min(upper, first + chunk.count) - first
            if from < to { items += chunk[from..<to] }
        }
        return items
    }

    /// The position of an item. The chunk it was last seen in is read first. An item the hint misses is looked for from the newest chunk
    /// back, since a cursor names a recent item.
    private static func index(of item: UUID, in id: String, count: Int) -> Int? {
        guard count > 0 else { return nil }
        func find(_ number: Int) -> Int? {
            guard let chunk = try? readChunk(id, number), let at = chunk.firstIndex(where: { $0.id == item }) else { return nil }
            return number * chunkSize + at
        }
        let last = (count - 1) / chunkSize
        if let hinted = chunkOf[key(id)]?[item], hinted <= last, let found = find(hinted) { return found }
        for number in stride(from: last, through: 0, by: -1) { if let found = find(number) { return found } }
        return nil
    }
}
