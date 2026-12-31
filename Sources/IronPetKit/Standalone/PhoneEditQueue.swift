import Foundation

/// One edit the user made on the phone that the server has not taken yet. It holds what the server's API needs and nothing the phone
/// knows beyond that: no token, no endpoint.
public struct PhoneEdit: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case addTask, changeTask, doneTask, removeTask, reopenTask
        case addNote, editNote, pinNote, forgetNote, forgetPage
        case dismissAlert
    }

    /// The entry's own id. A relaunch keeps it, so an entry is sent once.
    public var id: String
    public var kind: Kind
    /// The record the edit is about: the task, the note's ref, the page or the alert. For an add, the id the phone made, which the
    /// server keeps as the record's id.
    public var target: String
    public var title: String?
    public var notes: String?
    public var due: String?
    /// True when the edit set or cleared the due date. `due` is then the new date, nil for cleared.
    public var dueChanged: Bool?
    public var labels: [String]?
    /// The text of a note.
    public var text: String?
    /// The page a note is added to.
    public var page: String?
    public var pinned: Bool?

    public init(kind: Kind, target: String, id: String = UUID().uuidString.lowercased()) {
        self.kind = kind
        self.target = target
        self.id = id
    }
}

/// The edits waiting for the server, in the order the user made them. One JSON list in a file of the app's own storage, written
/// atomically, so a relaunch finds every edit that was not sent. The file belongs to one pairing: a list written for another
/// pairing counts as empty, so a phone paired with a new server starts with an empty queue.
public final class PhoneEditQueue: @unchecked Sendable { // @unchecked Sendable: every read and write of `edits` and the file holds `lock`.
    private struct Stored: Codable {
        var pairing: String
        var edits: [PhoneEdit]
    }

    private let url: URL
    private var pairing: String
    private let lock = NSLock()
    private var edits: [PhoneEdit]
    private var observers: [@Sendable () -> Void] = []

    /// `pairing` names what the list is for, such as the token's hash. `url` is the file.
    public init(url: URL, pairing: String) {
        self.url = url
        self.pairing = pairing
        edits = Self.load(url, pairing: pairing)
    }

    private static func load(_ url: URL, pairing: String) -> [PhoneEdit] {
        guard let data = try? Data(contentsOf: url), let stored = try? JSONDecoder().decode(Stored.self, from: data), stored.pairing == pairing else { return [] }
        return stored.edits
    }

    /// What names a pairing: its device id and a hash of its token, so a phone paired again with the same server starts empty too.
    public static func key(deviceID: String, token: String) -> String { "\(deviceID)-\(String(InboxReopen.fnv1a(token), radix: 16))" }

    /// Follows the pairing the phone has now. A new pairing reads the file for itself: a list written for another pairing is empty here.
    public func use(pairing: String) {
        lock.lock()
        defer { lock.unlock() }
        guard pairing != self.pairing else { return }
        self.pairing = pairing
        edits = Self.load(url, pairing: pairing)
    }

    /// `phone-edits.json` in `directory`.
    public static func fileURL(in directory: URL) -> URL { directory.appendingPathComponent("phone-edits.json") }

    public var pending: [PhoneEdit] { lock.lock(); defer { lock.unlock() }; return edits }
    public var count: Int { lock.lock(); defer { lock.unlock() }; return edits.count }

    /// Calls `observer` after each change of the list, on the thread that made it.
    public func observe(_ observer: @escaping @Sendable () -> Void) { lock.lock(); observers.append(observer); lock.unlock() }

    public func append(_ edit: PhoneEdit) {
        change { $0.append(edit) }
    }

    /// Takes an entry off the list once it was sent, or dropped.
    public func remove(id: String) {
        change { $0.removeAll { $0.id == id } }
    }

    /// Changes the entry with this id, as when an edit follows an add that is still waiting.
    public func replace(id: String, _ edit: (inout PhoneEdit) -> Void) {
        change { edits in
            guard let index = edits.firstIndex(where: { $0.id == id }) else { return }
            edit(&edits[index])
        }
    }

    /// Changes the first entry that matches, in one step under the lock. False when none is waiting, as when it was sent meanwhile.
    public func replaceFirst(where match: (PhoneEdit) -> Bool, _ edit: (inout PhoneEdit) -> Void) -> Bool {
        var found = false
        change { edits in
            guard let index = edits.firstIndex(where: match) else { return }
            edit(&edits[index])
            found = true
        }
        return found
    }

    /// Takes off the first entry that matches, in one step under the lock. False when none is waiting.
    public func removeFirst(where match: (PhoneEdit) -> Bool) -> Bool {
        var found = false
        change { edits in
            guard let index = edits.firstIndex(where: match) else { return }
            edits.remove(at: index)
            found = true
        }
        return found
    }

    private func change(_ body: (inout [PhoneEdit]) -> Void) {
        lock.lock()
        body(&edits)
        save()
        let seen = observers
        lock.unlock()
        for observer in seen { observer() }
    }

    private func save() {
        if edits.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(Stored(pairing: pairing, edits: edits)) else { return }
        try? data.write(to: url, options: .atomic)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var file = url
        try? file.setResourceValues(values)
    }
}
