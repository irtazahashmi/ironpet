import CryptoKit
import Foundation
import IronPetKit

/// A typed message that has not reached the Mac yet, as it is written to disk. It holds the message text and nothing else the phone
/// knows: no token, no endpoint.
struct OutboxRecord: Codable, Equatable {
    var id: UUID
    var text: String
    /// When the user typed it. The transcript sorts and draws by it.
    var date: Date
    /// When it first started waiting. The age limit counts from here.
    var queuedAt: Date
    var replyItemID: String?
    var replySelection: String?
    /// Set when the message stopped waiting without being sent: the Mac refused it, or it waited past the age limit.
    var failure: String?
    /// A voice message. Its audio is in the file `audioName` until the text is known.
    var isVoice: Bool?
    /// The text was dictated. Missing in records saved by earlier builds, where a voice message counts as dictated.
    var voiceInput: Bool?
    var audioName: String?
    /// Text that was in the composer when a voice message was sent. Missing in records saved by earlier builds.
    var typedText: String?
    /// Photos and files that go with the message. Their bytes are in the store, under `name`.
    var files: [OutboxFileRef]?

    var reply: RemoteReplyRef? { replyItemID.map { RemoteReplyRef(itemID: $0, selectionText: replySelection) } }
}

/// One attachment of a waiting message. The bytes live in a separate file so the record stays small.
struct OutboxFileRef: Codable, Equatable {
    var name: String
    var fileName: String
    var contentType: String
    var isImage: Bool
}

/// Where the outbox lives between launches.
protocol OutboxStoring: AnyObject {
    func load() -> [OutboxRecord]
    func save(_ records: [OutboxRecord])
    /// Keeps the bytes of one attachment or recording of a waiting message.
    func writeFile(_ data: Data, name: String)
    func readFile(name: String) -> Data?
    /// Deletes every saved file whose name is not in `names`.
    func prune(keeping names: Set<String>)
}

/// One JSON file in the app's own Application Support folder. It is not in the shared app group and is left out of backups, so it
/// never reaches iCloud. A file that cannot be read counts as an empty outbox.
final class FileOutboxStore: OutboxStoring {
    private let url: URL
    /// The chat this file belongs to (see `forToken`). It is written next to the messages, so a launch can find the chat of a waiting message.
    private let scope: String?

    init(url: URL = FileOutboxStore.defaultURL, scope: String? = nil) {
        self.url = url
        self.scope = scope
    }

    static var defaultURL: URL { folder.appendingPathComponent("outbox.json") }

    private static var folder: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0] }

    /// The store for one pairing. The file name carries a hash of the device token, so messages typed for one Mac never go to
    /// another after a new pairing. Files of earlier pairings are deleted unless `pruning` is false, which a phone paired with several Macs needs:
    /// each Mac's chat opens its own file and must not delete the files of the others.
    ///
    /// `scope` names one chat of that Mac, a session or an agent, which gets its own file next to the Mac's own chat. Every file of the same
    /// token is kept, so pruning one chat's store leaves the others' waiting messages alone.
    static func forToken(_ token: String?, scope: String? = nil, pruning: Bool = true, in directory: URL? = nil) -> FileOutboxStore {
        let folder = directory ?? Self.folder
        let hash = tokenHash(token)
        let scopeHash = scope.map { "-" + SHA256.hash(data: Data($0.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined() } ?? ""
        let name = "outbox-" + hash + scopeHash + ".json"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let filesName = String(name.dropLast(".json".count)) + ".files"
        for old in names where pruning && old.hasPrefix("outbox") && !old.hasPrefix("outbox-" + hash) && old != name && old != filesName {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(old))
        }
        return FileOutboxStore(url: folder.appendingPathComponent(name), scope: scope)
    }

    /// The scopes (`session:<id>`, `agent:<id>`) of the chats of this token that have a message waiting, found by the files on disk. The
    /// Mac's own chat has no scope and is not listed. `folder` is for tests.
    static func waitingScopes(token: String?, in directory: URL? = nil) -> [String] {
        let folder = directory ?? Self.folder
        let prefix = "outbox-" + tokenHash(token) + "-"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasPrefix(prefix) && $0.hasSuffix(".scope") }.sorted().compactMap { name in
            let scope = try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
            let json = folder.appendingPathComponent(String(name.dropLast(".scope".count)) + ".json")
            guard let scope, !FileOutboxStore(url: json).load().isEmpty else { return nil }
            return scope
        }
    }

    /// Deletes the outbox files of every token that is not in `tokens`: the pairing is gone, so its waiting messages have nowhere to go.
    static func prune(keepingTokens tokens: [String], in directory: URL? = nil) {
        let folder = directory ?? Self.folder
        let keep = tokens.map { "outbox-" + tokenHash($0) }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix("outbox") {
            // `outbox-<token hash>` is followed by `.`, or by `-` for a chat's file.
            if keep.contains(where: { name.hasPrefix($0 + ".") || name.hasPrefix($0 + "-") }) { continue }
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    private static func tokenHash(_ token: String?) -> String {
        SHA256.hash(data: Data((token ?? "").utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    #if DEBUG
    /// Deletes every outbox file, of any pairing. UI tests call it at launch, because the mock Mac always hands out the same token, so
    /// a message left by one test would otherwise come back in the next.
    static func removeAll() {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix("outbox") {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }
    #endif

    /// The folder with the bytes of attachments and recordings, next to the JSON file.
    private var filesFolder: URL { url.deletingPathExtension().appendingPathExtension("files") }

    func writeFile(_ data: Data, name: String) {
        let folder = filesFolder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var excluded = folder
        try? excluded.setResourceValues(values)
        try? data.write(to: folder.appendingPathComponent(name), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func readFile(name: String) -> Data? { try? Data(contentsOf: filesFolder.appendingPathComponent(name)) }

    func prune(keeping names: Set<String>) {
        let present = (try? FileManager.default.contentsOfDirectory(atPath: filesFolder.path)) ?? []
        for file in present where !names.contains(file) { try? FileManager.default.removeItem(at: filesFolder.appendingPathComponent(file)) }
        if names.isEmpty { try? FileManager.default.removeItem(at: filesFolder) }
    }

    func load() -> [OutboxRecord] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? Self.decoder.decode([OutboxRecord].self, from: data)) ?? []
    }

    func save(_ records: [OutboxRecord]) {
        let folder = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let scopeFile = url.deletingPathExtension().appendingPathExtension("scope")
        if records.isEmpty {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: scopeFile)
            return
        }
        if let scope { try? scope.write(to: scopeFile, atomically: true, encoding: .utf8) }
        guard let data = try? Self.encoder.encode(records) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var excluded = url
        try? excluded.setResourceValues(values)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

/// Keeps the records in memory. Tests share one between two models to stand for a relaunch.
final class MemoryOutboxStore: OutboxStoring {
    private(set) var records: [OutboxRecord]
    private(set) var files: [String: Data] = [:]

    init(_ records: [OutboxRecord] = []) { self.records = records }

    func load() -> [OutboxRecord] { records }
    func save(_ records: [OutboxRecord]) { self.records = records }
    func writeFile(_ data: Data, name: String) { files[name] = data }
    func readFile(name: String) -> Data? { files[name] }
    func prune(keeping names: Set<String>) { files = files.filter { names.contains($0.key) } }
}
