import Foundation
import IronPetCore
import IronPetKit
#if os(macOS)
import Security

/// The one-time read of the Swift Mac app's saved keys into the server's own Keychain item.
///
/// It reads the Swift app's combined item (`ironpet`/`secrets`) and each old item of `legacyServices` that still exists, and adds the
/// values to the server's item. It only reads: it never updates, deletes or changes the access list of a Swift item. A value the
/// server's item already holds wins. Values stay in memory until the write, and no log line, error text or answer holds one.
///
/// Each read of a Swift item may show a Keychain dialog. `run()` blocks until the user answers each, so call it off the main thread.
final class HostKeyImport: KeyImporting, @unchecked Sendable { // `done` is touched only under `lock`.
    /// `source` reads the Swift app's items and may ask the user. `destination` is the server's own item, which never asks.
    /// `resetDestination` clears the server's own item when its signature changed and it can no longer be read, and then makes
    /// `destination` read again.
    init(source: any SecretStore, sourceService: String, sourceAccount: String, legacyServices: [String], destination: CombinedSecretStore,
         ownName: String, resetDestination: @escaping @Sendable () throws -> Void,
         isDone: @escaping @Sendable () -> Bool, markDone: @escaping @Sendable () -> Void) {
        self.source = source
        self.sourceService = sourceService
        self.sourceAccount = sourceAccount
        self.legacyServices = legacyServices
        self.destination = destination
        self.ownName = ownName
        self.resetDestination = resetDestination
        self.isDone = isDone
        self.markDone = markDone
    }

    private let source: any SecretStore
    private let sourceService: String
    private let sourceAccount: String
    private let legacyServices: [String]
    private let destination: CombinedSecretStore
    private let ownName: String
    private let resetDestination: @Sendable () throws -> Void
    private let isDone: @Sendable () -> Bool
    private let markDone: @Sendable () -> Void
    private let lock = NSLock()

    private var sourceName: String { "\(sourceService)/\(sourceAccount)" }

    /// Whether the server's own item can be read without a dialog. False when its signature changed.
    private func ownItemReadable() -> Bool {
        do { _ = try destination.entries(allowingPrompt: false); return true } catch { return false }
    }

    /// True only when the server's own item asks for the user, which a change of signature does. Any other failure (a locked keychain
    /// file, a damaged payload) is not a reason to delete the item.
    private func ownItemNeedsUser() -> Bool {
        do { _ = try destination.entries(allowingPrompt: false); return false } catch SecretStoreError.interactionNeeded { return true } catch { return false }
    }

    /// The legacy items still in the Swift app that the server's item does not hold. Listing reads attributes only, so it shows no dialog.
    private func legacyItems(skipping owned: Set<String>) -> [(service: String, account: String)] {
        var items: [(String, String)] = []
        for service in legacyServices {
            for account in (try? source.accounts(service: service)) ?? [] where !owned.contains("\(service)/\(account)") {
                items.append((service, account))
            }
        }
        return items
    }

    func expectedPrompts() -> Int {
        let readable = ownItemReadable()
        if isDone(), readable { return 0 }
        let owned = readable ? Set(((try? destination.entries(allowingPrompt: false)) ?? []).map(\.name)) : []
        let combined = ((try? source.accounts(service: sourceService)) ?? []).contains(sourceAccount) ? 1 : 0
        return combined + legacyItems(skipping: owned).count
    }

    func run() -> KeyImportReport {
        lock.lock()
        defer { lock.unlock() }
        var report = KeyImportReport()
        var owned = Set<String>()
        if ownItemReadable() {
            // Done once: the server does not read the Swift items again while its own item reads.
            if isDone() { return report }
            owned = Set(((try? destination.entries(allowingPrompt: false)) ?? []).map(\.name))
        } else {
            // The server's own item asks for the user, which a change of signature does. Its content cannot be read, so it starts again.
            // Any other failure leaves the item alone.
            guard ownItemNeedsUser() else {
                report.refused = [ownName]
                return report
            }
            do { try resetDestination() } catch {
                report.refused = [ownName]
                return report
            }
        }

        var found: [CombinedSecretStore.Entry] = []
        var superseded = Set<String>()
        let combined = CombinedSecretStore(backing: source, service: sourceService, account: sourceAccount)
        do {
            found = try combined.entries(allowingPrompt: true)
            superseded = try combined.supersededNames(allowingPrompt: true)
        } catch {
            report.refused.append(sourceName)
        }
        let fromCombined = Set(found.map(\.name))
        for item in legacyItems(skipping: owned.union(fromCombined).union(superseded)) {
            let name = "\(item.service)/\(item.account)"
            report.legacyPrompts += 1
            do {
                if let value = try source.get(service: item.service, account: item.account, allowingPrompt: true) {
                    found.append(.init(service: item.service, account: item.account, value: value))
                }
            } catch {
                report.refused.append(name)
            }
        }

        do {
            report.imported = try destination.merge(found).added
        } catch {
            report.refused += found.map(\.name)
            return report
        }
        if report.refused.isEmpty { markDone() }
        return report
    }
}

/// The server's secrets on a Mac: its own Keychain item, and the importer that fills it once from the Swift app's items.
struct HostMacSecrets: @unchecked Sendable {
    /// The server's own item, or a file store for a run on an isolated data folder.
    let store: any SecretStore
    /// Nil on an isolated run, which has no Swift app to take keys from.
    let importer: HostKeyImport?

    static let serverService = "ai.ironpet.server"
    static let serverAccount = "secrets"

    /// One instance per process, so the importer fills the same store the server reads.
    static let shared = make(environment: ProcessInfo.processInfo.environment, folder: Paths.root, isolated: Paths.isIsolated)

    /// The service names a test may change. A release build ignores them.
    private static func serviceNames(_ environment: [String: String]) -> (server: String, swift: String) {
        #if DEBUG
        return (environment["IRONPET_SERVER_SERVICE"] ?? serverService, environment["IRONPET_SWIFT_SERVICE"] ?? CombinedSecretStore.service)
        #else
        return (serverService, CombinedSecretStore.service)
        #endif
    }

    /// A run on an isolated data folder (`IRONPET_ROOT`: tests, end-to-end runs) never touches the login keychain. It keeps its secrets
    /// in files in that folder, unless a test names a keychain file with `IRONPET_SERVER_KEYCHAIN`.
    static func make(environment: [String: String], folder: URL, isolated: Bool) -> HostMacSecrets {
        if isolated, environment["IRONPET_SERVER_KEYCHAIN"] == nil {
            return HostMacSecrets(store: FileSecretStore(folder: folder.appendingPathComponent("secrets", isDirectory: true)), importer: nil)
        }
        let names = serviceNames(environment)
        let ownKeychain = environment["IRONPET_SERVER_KEYCHAIN"].flatMap { HostKeychainSecretStore.open(path: $0) } ?? HostKeychainSecretStore()
        let swiftKeychain = environment["IRONPET_SWIFT_KEYCHAIN"].flatMap { HostKeychainSecretStore.open(path: $0, interactive: true) }
            ?? HostKeychainSecretStore(interactive: true)
        let store = CombinedSecretStore(backing: ownKeychain, service: names.server, account: serverAccount)
        // The old services of the Swift app. A test that renames the Swift service renames them the same way.
        let legacy = CombinedSecretStore.legacyServices.map { names.swift == CombinedSecretStore.service ? $0 : $0.replacingOccurrences(of: CombinedSecretStore.service, with: names.swift) }
        let marker = KeysImportedMarker(file: folder.appendingPathComponent("server-opened.json"))
        let importer = HostKeyImport(
            source: swiftKeychain, sourceService: names.swift, sourceAccount: CombinedSecretStore.account, legacyServices: legacy,
            destination: store, ownName: "\(names.server)/\(serverAccount)",
            resetDestination: {
                try ownKeychain.delete(service: names.server, account: serverAccount)
                store.unlock()
                _ = try store.entries(allowingPrompt: false)
            },
            isDone: { marker.isDone }, markDone: { marker.mark() })
        return HostMacSecrets(store: store, importer: importer)
    }
}

/// `keys_imported: <date>` in `server-opened.json`, which the take-over of an existing folder writes. When the file is not there yet,
/// the mark is kept for this run only, so the file is never created here: its absence tells the server the folder is not opened yet.
final class KeysImportedMarker: @unchecked Sendable { // `memory` is touched only under `lock`.
    init(file: URL) { self.file = file }

    private let file: URL
    private let lock = NSLock()
    private var memory = false

    var isDone: Bool {
        lock.withLock {
            if memory { return true }
            guard let data = try? Data(contentsOf: file), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            return object["keys_imported"] != nil
        }
    }

    func mark(now: Date = Date()) {
        lock.withLock {
            memory = true
            guard let data = try? Data(contentsOf: file), var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
            object["keys_imported"] = ISO8601DateFormatter().string(from: now)
            guard let out = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
            try? out.write(to: file, options: .atomic)
        }
    }
}
#endif
