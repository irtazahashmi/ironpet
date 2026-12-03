import Foundation

/// A small JSON file in the app's own storage, kept out of backups. The standalone phone keeps its inbox and memory in two of them.
// @unchecked Sendable: every read and write of the file holds `lock`.
public final class JSONFileStore<Value: Codable & Sendable>: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private let empty: Value

    public init(url: URL, empty: Value) { self.url = url; self.empty = empty }

    public func load() -> Value {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: url) else { return empty }
        return (try? JSONDecoder().decode(Value.self, from: data)) ?? empty
    }

    public func save(_ value: Value) {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var excluded = url
        try? excluded.setResourceValues(values)
    }
}

/// One inbox item on a phone that has no Mac.
public struct LocalInboxRecord: Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var notes: String
    public var due: String?
    public var done: Bool

    public init(id: String, title: String, notes: String = "", due: String? = nil, done: Bool = false) {
        self.id = id; self.title = title; self.notes = notes; self.due = due; self.done = done
    }
}

/// The inbox of a standalone phone. It is the `InboxRemote` the agent's inbox sends to, so an item the agent adds lands here at once and
/// the same tools work with and without a Mac.
public final class LocalInboxRemote: InboxRemote, @unchecked Sendable {
    private let store: JSONFileStore<[LocalInboxRecord]>
    private let lock = NSLock()

    public init(store: JSONFileStore<[LocalInboxRecord]>) { self.store = store }

    public func items() async throws -> [InboxEntry] {
        lock.lock(); defer { lock.unlock() }
        return store.load().filter { !$0.done }.map { InboxEntry(id: $0.id, title: $0.title, due: $0.due, notes: $0.notes) }
    }

    /// An id already stored is ignored, as the Mac does.
    public func deliver(_ item: QueuedInboxItem) async throws {
        lock.lock(); defer { lock.unlock() }
        var records = store.load()
        guard !records.contains(where: { $0.id == item.id }) else { return }
        records.append(LocalInboxRecord(id: item.id, title: item.title, notes: item.notes, due: item.due))
        store.save(records)
    }

    public func markDone(id: String) async throws {
        try change(id) { $0.done = true }
    }

    public func remove(id: String, note: String?) async throws {
        lock.lock(); defer { lock.unlock() }
        var records = store.load()
        guard records.contains(where: { $0.id == id }) else { throw AgentError("There is no inbox item with that id.") }
        records.removeAll { $0.id == id }
        store.save(records)
    }

    private func change(_ id: String, _ edit: (inout LocalInboxRecord) -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        var records = store.load()
        guard let index = records.firstIndex(where: { $0.id == id }) else { throw AgentError("There is no inbox item with that id.") }
        edit(&records[index])
        store.save(records)
    }
}

/// One page of the standalone phone's memory.
public struct LocalMemoryPage: Codable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var body: String

    public init(id: String, title: String, body: String) { self.id = id; self.title = title; self.body = body }
}

/// The memory of a standalone phone: pages the agent writes and reads on the phone. It stays when the phone later connects to a Mac.
public final class LocalMemory: PhoneMemoryHost, @unchecked Sendable {
    private let store: JSONFileStore<[LocalMemoryPage]>
    private let lock = NSLock()

    public init(store: JSONFileStore<[LocalMemoryPage]>) { self.store = store }

    public func search(_ query: String) async throws -> String {
        lock.lock(); defer { lock.unlock() }
        let words = query.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        let scored = store.load().compactMap { page -> (LocalMemoryPage, Int)? in
            let text = (page.title + " " + page.body).lowercased()
            let hits = words.filter { text.contains($0) }.count
            return hits == 0 ? nil : (page, hits)
        }.sorted { $0.1 > $1.1 }.prefix(8)
        guard !scored.isEmpty else { return "Nothing in memory matches." }
        return scored.map { "\($0.0.id): \($0.0.title)" }.joined(separator: "\n")
    }

    public func page(_ id: String) async throws -> String {
        lock.lock(); defer { lock.unlock() }
        guard let page = store.load().first(where: { $0.id == id }) else { throw AgentError("There is no memory page with that id.") }
        return "# \(page.title)\n\n\(page.body)"
    }

    /// Saves a page. An existing title is replaced, so the agent updates a page instead of adding a second copy.
    public func write(title: String, body: String) -> String {
        lock.lock(); defer { lock.unlock() }
        var pages = store.load()
        if let index = pages.firstIndex(where: { $0.title.caseInsensitiveCompare(title) == .orderedSame }) {
            pages[index].body = body
            store.save(pages)
            return pages[index].id
        }
        let page = LocalMemoryPage(id: "page-" + UUID().uuidString.lowercased().prefix(8), title: title, body: body)
        pages.append(page)
        store.save(pages)
        return page.id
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
        return "Saved as \(memory.write(title: title, body: body))."
    }
}
