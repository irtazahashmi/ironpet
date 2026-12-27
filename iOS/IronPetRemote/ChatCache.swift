import CryptoKit
import Foundation
import IronPetKit

/// What the phone keeps of the chat between launches: the newest page the Mac answered, the ETag it answered with, and whether older
/// messages exist. The ETag belongs to exactly this page, so a `304` for it means the saved page is still the Mac's chat.
struct SavedChat: Codable, Equatable {
    var etag: String?
    var snapshot: RemoteChatSnapshot
    var hasOlderHistory: Bool
}

protocol ChatCaching: AnyObject {
    func load() -> SavedChat?
    func save(_ chat: SavedChat)
}

/// One JSON file per pairing in the app's own Application Support folder: not in backups, file-protected, like the outbox.
final class FileChatCache: ChatCaching {
    private let url: URL

    init(url: URL) { self.url = url }

    private static var folder: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0] }

    /// The cache for one pairing and one agent. The file name carries a hash of the device token, so a chat saved for one Mac is never shown
    /// for another, and agent 1 keeps the name it always had. Files of earlier pairings are deleted, and those of this pairing's other agents stay.
    /// With `pruning` false no file is deleted, for a phone paired with several Macs.
    static func forToken(_ token: String?, agentId: String? = nil, pruning: Bool = true) -> FileChatCache {
        let tokenPart = hash(token)
        let name = prefix + tokenPart + (agentId.map { "-" + hash($0) } ?? "") + ".json"
        // Every pairing asked for since launch is claimed. A delete that runs later skips a claimed pairing, so a delete queued for an
        // earlier call never removes a file that a later call, save or load needs.
        claim(tokenPart)
        // The listing is fast. Deleting 200 old files took 16 ms on the main thread, so the deletes run on a serial background queue.
        let stale = pruning ? files().filter { $0.hasPrefix(prefix) && !$0.hasPrefix(prefix + tokenPart) } : []
        if !stale.isEmpty {
            let folder = folder
            pruneQueue.async {
                for old in stale where !isClaimed(old) { try? FileManager.default.removeItem(at: folder.appendingPathComponent(old)) }
            }
        }
        return FileChatCache(url: folder.appendingPathComponent(name))
    }

    /// Deletes every saved chat. Called when the Mac forgets the device or the token stops working.
    static func clearAll() {
        for old in files() { try? FileManager.default.removeItem(at: folder.appendingPathComponent(old)) }
    }

    private static let prefix = "chat-"

    /// Runs the deletes of files left by earlier pairings, one job at a time. Tests wait on it.
    static let pruneQueue = DispatchQueue(label: "ironpet.chatcache.prune", qos: .utility)
    private static let claimLock = NSLock()
    private static var claimed: Set<String> = []

    private static func claim(_ tokenPart: String) { claimLock.lock(); claimed.insert(tokenPart); claimLock.unlock() }

    private static func isClaimed(_ fileName: String) -> Bool {
        claimLock.lock(); defer { claimLock.unlock() }
        return claimed.contains { fileName.hasPrefix(prefix + $0) }
    }

    /// For tests: forget which pairings were asked for.
    static func resetClaims() { claimLock.lock(); claimed = []; claimLock.unlock() }

    private static func hash(_ text: String?) -> String {
        SHA256.hash(data: Data((text ?? "").utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    private static func files() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.filter { $0.hasPrefix(prefix) } ?? []
    }

    func load() -> SavedChat? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? Self.decoder.decode(SavedChat.self, from: data)
    }

    func save(_ chat: SavedChat) {
        guard let data = try? Self.encoder.encode(chat) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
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

/// Keeps the saved chat in memory. Tests use it to stand for a relaunch.
final class MemoryChatCache: ChatCaching {
    private(set) var saved: SavedChat?
    init(_ saved: SavedChat? = nil) { self.saved = saved }
    func load() -> SavedChat? { saved }
    func save(_ chat: SavedChat) { saved = chat }
}
