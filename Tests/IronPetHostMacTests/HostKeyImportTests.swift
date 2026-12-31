import Foundation
import Security
import XCTest
import IronPetKit
@testable import IronPetHostKit
@testable import IronPetCore

/// Made-up service names and values only. The "Swift app" and the server each get a keychain file of their own.
final class HostKeyImportTests: XCTestCase {
    static let swiftService = "ironpet.test1289"
    static let serverService = "ai.ironpet.server.test1289"
    static let legacyService = "ironpet.test1289.voice"
    static let values: [String: String] = [
        "ironpet.api-keys/openai": "made-up-openai-value-7731",
        "ironpet.api-keys/anthropic": "made-up-anthropic-value-4412",
        "ironpet.composio/key": "made-up-composio-value-9085",
        "\(legacyService)/voice": "made-up-legacy-value-2260",
    ]

    private var swift: TestKeychain!
    private var server: TestKeychain!

    override func setUpWithError() throws {
        swift = try TestKeychain()
        server = try TestKeychain()
    }

    override func tearDown() {
        swift?.remove()
        server?.remove()
    }

    private func split(_ name: String) -> (String, String) {
        let parts = name.split(separator: "/", maxSplits: 1).map(String.init)
        return (parts[0], parts[1])
    }

    /// The Swift app's items: a combined item with three keys, and one legacy item.
    private func fillSwiftKeychain() throws {
        let combined = CombinedSecretStore(backing: swift.store(), service: Self.swiftService, account: "secrets")
        for name in Self.values.keys.sorted() where !name.hasPrefix(Self.legacyService) {
            let (service, account) = split(name)
            try combined.set(Data(Self.values[name]!.utf8), service: service, account: account)
        }
        try swift.store().set(Data(Self.values["\(Self.legacyService)/voice"]!.utf8), service: Self.legacyService, account: "voice")
    }

    private func makeImporter(source: any SecretStore, destination: CombinedSecretStore, done: Bool = false, marked: MarkBox = MarkBox()) -> HostKeyImport {
        HostKeyImport(source: source, sourceService: Self.swiftService, sourceAccount: "secrets", legacyServices: [Self.legacyService],
                      destination: destination, ownName: "\(Self.serverService)/secrets", resetDestination: {},
                      isDone: { done || marked.value }, markDone: { marked.value = true })
    }

    private func ownStore() -> CombinedSecretStore {
        CombinedSecretStore(backing: server.store(), service: Self.serverService, account: "secrets")
    }

    final class MarkBox: @unchecked Sendable { var value = false }

    // MARK: S1

    func testTheImportCopiesFourKeysAndLeavesTheSwiftItemsUnchanged() async throws {
        try fillSwiftKeychain()
        let services = [Self.swiftService, Self.legacyService]
        let before = try swift.snapshot(services: services)
        XCTAssertEqual(before.count, 2)
        XCTAssertTrue(before.allSatisfy { !$0.contains("access=none") })

        let own = ownStore()
        let marked = MarkBox()
        let importer = makeImporter(source: swift.store(interactive: true), destination: own, marked: marked)
        let report = await offMain { importer.run() }

        XCTAssertEqual(report.imported.sorted(), Self.values.keys.sorted())
        XCTAssertEqual(report.refused, [])
        XCTAssertEqual(report.legacyPrompts, 1)
        XCTAssertTrue(marked.value)
        for (name, value) in Self.values {
            let (service, account) = split(name)
            XCTAssertEqual(try own.get(service: service, account: account).map { String(decoding: $0, as: UTF8.self) }, value, name)
        }
        // A new store over the same keychain file reads the item the import wrote.
        let reopened = ownStore()
        XCTAssertEqual(try reopened.entries(allowingPrompt: false).count, 4)
        XCTAssertEqual(try swift.snapshot(services: services), before, "a Swift item changed")
    }

    // MARK: S2

    func testAValueTheServerAlreadyHoldsWinsOverTheImportedOne() throws {
        let source = InMemorySecretStore()
        let swiftCombined = CombinedSecretStore(backing: source, service: Self.swiftService, account: "secrets")
        try swiftCombined.set(Data("old-swift-value".utf8), service: "ironpet.api-keys", account: "openai")
        try swiftCombined.set(Data("swift-only-value".utf8), service: "ironpet.api-keys", account: "anthropic")
        let own = CombinedSecretStore(backing: InMemorySecretStore(), service: Self.serverService, account: "secrets")
        try own.set(Data("entered-in-the-new-app".utf8), service: "ironpet.api-keys", account: "openai")

        let result = try own.merge(try swiftCombined.entries(allowingPrompt: false))
        XCTAssertEqual(result.added, ["ironpet.api-keys/anthropic"])
        XCTAssertEqual(result.kept, ["ironpet.api-keys/openai"])
        XCTAssertEqual(try own.get(service: "ironpet.api-keys", account: "openai"), Data("entered-in-the-new-app".utf8))
        XCTAssertEqual(try own.get(service: "ironpet.api-keys", account: "anthropic"), Data("swift-only-value".utf8))
    }

    func testTheImportReportsOnlyWhatItAdded() async throws {
        let source = InMemorySecretStore()
        let swiftCombined = CombinedSecretStore(backing: source, service: Self.swiftService, account: "secrets")
        try swiftCombined.set(Data("a".utf8), service: "ironpet.api-keys", account: "openai")
        try swiftCombined.set(Data("b".utf8), service: "ironpet.api-keys", account: "anthropic")
        let own = CombinedSecretStore(backing: InMemorySecretStore(), service: Self.serverService, account: "secrets")
        try own.set(Data("mine".utf8), service: "ironpet.api-keys", account: "openai")
        let report = await offMain { self.makeImporter(source: source, destination: own).run() }
        XCTAssertEqual(report.imported, ["ironpet.api-keys/anthropic"])
        XCTAssertEqual(try own.get(service: "ironpet.api-keys", account: "openai"), Data("mine".utf8))
    }

    /// The voice store key of the Swift app is what opens the voiceprints in the data the server takes over, so the import carries it,
    /// from the combined item and from an old item of its own.
    func testTheImportCarriesTheVoiceprintKeyFromTheCombinedItemAndFromAnOldItem() async throws {
        XCTAssertTrue(CombinedSecretStore.legacyServices.contains(VoiceStoreKey.service), "the importer lists the voiceprint service")
        let key = Data(repeating: 42, count: 32)
        for inCombined in [true, false] {
            let source = InMemorySecretStore()
            if inCombined {
                let swiftCombined = CombinedSecretStore(backing: source, service: Self.swiftService, account: "secrets")
                try swiftCombined.set(key, service: VoiceStoreKey.service, account: VoiceStoreKey.account)
            } else {
                try source.set(key, service: VoiceStoreKey.service, account: VoiceStoreKey.account)
            }
            let own = CombinedSecretStore(backing: InMemorySecretStore(), service: Self.serverService, account: "secrets")
            let importer = HostKeyImport(source: source, sourceService: Self.swiftService, sourceAccount: "secrets",
                                         legacyServices: CombinedSecretStore.legacyServices,
                                         destination: own, ownName: "own", resetDestination: {}, isDone: { false }, markDone: {})
            let report = await offMain { importer.run() }
            XCTAssertEqual(report.imported, ["\(VoiceStoreKey.service)/\(VoiceStoreKey.account)"], inCombined ? "combined item" : "old item")
            XCTAssertEqual(try own.get(service: VoiceStoreKey.service, account: VoiceStoreKey.account), key)
        }
    }

    /// A key the server made before the import wins, so the voices sealed under the Swift app's key stay unreadable until the user
    /// enters that key in Settings, Meetings.
    func testAKeyTheServerAlreadyMadeIsNotReplacedByTheImportedVoiceprintKey() throws {
        let source = InMemorySecretStore()
        let swiftCombined = CombinedSecretStore(backing: source, service: Self.swiftService, account: "secrets")
        try swiftCombined.set(Data(repeating: 1, count: 32), service: VoiceStoreKey.service, account: VoiceStoreKey.account)
        let own = CombinedSecretStore(backing: InMemorySecretStore(), service: Self.serverService, account: "secrets")
        try own.set(Data(repeating: 2, count: 32), service: VoiceStoreKey.service, account: VoiceStoreKey.account)
        let result = try own.merge(try swiftCombined.entries(allowingPrompt: false))
        XCTAssertEqual(result.kept, ["\(VoiceStoreKey.service)/\(VoiceStoreKey.account)"])
        XCTAssertEqual(try own.get(service: VoiceStoreKey.service, account: VoiceStoreKey.account), Data(repeating: 2, count: 32))
    }

    func testAStaleLegacyItemOfAKeyTheAppDeletedIsNotImported() async throws {
        let source = InMemorySecretStore()
        let swiftCombined = CombinedSecretStore(backing: source, legacy: source, service: Self.swiftService, account: "secrets")
        try source.set(Data("stale".utf8), service: "ironpet.voice", account: "voice")
        // The app saw the old item, then deleted the key: the combined item lists it as superseded and the old item is stale.
        try swiftCombined.delete(service: "ironpet.voice", account: "voice")
        let own = CombinedSecretStore(backing: InMemorySecretStore(), service: Self.serverService, account: "secrets")
        let importer = HostKeyImport(source: source, sourceService: Self.swiftService, sourceAccount: "secrets", legacyServices: ["ironpet.voice"],
                                     destination: own, ownName: "own", resetDestination: {}, isDone: { false }, markDone: {})
        let report = await offMain { importer.run() }
        XCTAssertEqual(report.imported, [])
        XCTAssertEqual(report.legacyPrompts, 0)
    }

    // MARK: S6

    func testOneLegacyItemMeansTwoExpectedPrompts() throws {
        let source = InMemorySecretStore()
        let swiftCombined = CombinedSecretStore(backing: source, service: Self.swiftService, account: "secrets")
        try swiftCombined.set(Data("a".utf8), service: "ironpet.api-keys", account: "openai")
        try source.set(Data("legacy".utf8), service: Self.legacyService, account: "voice")
        let own = CombinedSecretStore(backing: InMemorySecretStore(), service: Self.serverService, account: "secrets")
        XCTAssertEqual(makeImporter(source: source, destination: own).expectedPrompts(), 2)
        // Without a legacy item, one. Once done and readable, none.
        let plain = InMemorySecretStore()
        try CombinedSecretStore(backing: plain, service: Self.swiftService, account: "secrets").set(Data("a".utf8), service: "x", account: "y")
        XCTAssertEqual(makeImporter(source: plain, destination: own).expectedPrompts(), 1)
        XCTAssertEqual(makeImporter(source: source, destination: own, done: true).expectedPrompts(), 0)
        XCTAssertEqual(makeImporter(source: InMemorySecretStore(), destination: own).expectedPrompts(), 0)
    }

    // MARK: Once

    func testAfterTheImportTheSwiftItemsAreNotReadAgain() async throws {
        let source = CountingStore(InMemorySecretStore())
        try CombinedSecretStore(backing: source.inner, service: Self.swiftService, account: "secrets").set(Data("a".utf8), service: "s", account: "k")
        let own = CombinedSecretStore(backing: InMemorySecretStore(), service: Self.serverService, account: "secrets")
        let importer = makeImporter(source: source, destination: own)
        let first = await offMain { importer.run() }
        XCTAssertEqual(first.imported, ["s/k"])
        let reads = source.reads
        XCTAssertGreaterThan(reads, 0)
        let second = await offMain { importer.run() }
        XCTAssertEqual(second, KeyImportReport())
        XCTAssertEqual(source.reads, reads)
    }

    func testAnItemThatTheUserRefusesIsListedAndTheImportIsNotMarkedDone() async throws {
        let source = DenyingStore(InMemorySecretStore(), denying: [Self.legacyService])
        try CombinedSecretStore(backing: source.inner, service: Self.swiftService, account: "secrets").set(Data("a".utf8), service: "s", account: "k")
        try source.inner.set(Data("legacy".utf8), service: Self.legacyService, account: "voice")
        let own = CombinedSecretStore(backing: InMemorySecretStore(), service: Self.serverService, account: "secrets")
        let marked = MarkBox()
        let report = await offMain { self.makeImporter(source: source, destination: own, marked: marked).run() }
        XCTAssertEqual(report.imported, ["s/k"])
        XCTAssertEqual(report.refused, ["\(Self.legacyService)/voice"])
        XCTAssertEqual(report.legacyPrompts, 1)
        XCTAssertFalse(marked.value)
    }

    func testAnOwnItemThatAsksForTheUserIsClearedAndFilledAgain() async throws {
        let source = InMemorySecretStore()
        try CombinedSecretStore(backing: source, service: Self.swiftService, account: "secrets").set(Data("a".utf8), service: "s", account: "k")
        let broken = BrokenOnceStore()
        let own = CombinedSecretStore(backing: broken, service: Self.serverService, account: "secrets")
        let importer = HostKeyImport(source: source, sourceService: Self.swiftService, sourceAccount: "secrets", legacyServices: [], destination: own,
                                     ownName: "own", resetDestination: { broken.repair(); own.unlock() }, isDone: { true }, markDone: {})
        let report = await offMain { importer.run() }
        XCTAssertEqual(report.imported, ["s/k"])
        XCTAssertEqual(try own.get(service: "s", account: "k"), Data("a".utf8))
    }

    func testAnOwnItemThatFailsForAnotherReasonIsNotDeleted() async throws {
        let source = InMemorySecretStore()
        let failing = HostKeychainSecretStore(keychain: server.keychain, copyMatching: { _, _ in errSecNotAvailable })
        let own = CombinedSecretStore(backing: failing, service: Self.serverService, account: "secrets")
        let reset = MarkBox()
        let importer = HostKeyImport(source: source, sourceService: Self.swiftService, sourceAccount: "secrets", legacyServices: [], destination: own,
                                     ownName: "own", resetDestination: { reset.value = true }, isDone: { false }, markDone: {})
        let report = await offMain { importer.run() }
        XCTAssertFalse(reset.value)
        XCTAssertEqual(report.refused, ["own"])
    }

    // MARK: S3

    func testAnOwnItemThatAsksForTheUserThrowsInteractionNeededAtOnce() throws {
        let asking = HostKeychainSecretStore(keychain: server.keychain, copyMatching: { _, _ in errSecAuthFailed })
        let own = CombinedSecretStore(backing: asking, service: Self.serverService, account: "secrets")
        let started = Date()
        XCTAssertThrowsError(try own.get(service: "a", account: "b")) { XCTAssertEqual($0 as? SecretStoreError, .interactionNeeded) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }

    func testARealItemThatTrustsNoApplicationThrowsInteractionNeededWithinASecond() async throws {
        try server.addItemTrustingNobody(service: Self.serverService, account: "secrets", value: Data("{}".utf8))
        let own = ownStore()
        let outcome = await offMain { () -> String in
            let started = Date()
            do {
                _ = try own.get(service: "a", account: "b")
                return "read"
            } catch {
                return "\(error) in \(Date().timeIntervalSince(started) < 1 ? "time" : "too long")"
            }
        }
        XCTAssertEqual(outcome, "interactionNeeded in time")
        XCTAssertEqual(own.access, .needsUnlock)
    }

    // MARK: S4

    func testNoValueAppearsInAnyOutputOrErrorText() async throws {
        try fillSwiftKeychain()
        let capture = try OutputCapture()
        let own = ownStore()
        let importer = makeImporter(source: swift.store(interactive: true), destination: own)
        let report = await offMain { importer.run() }
        var texts = [String(describing: report), String(data: try JSONSerialization.data(withJSONObject: report.json), encoding: .utf8) ?? ""]
        let errors: [Error] = [SecretStoreError.interactionNeeded, SecretStoreError.denied, HostKeychainSecretStore.Failure(status: errSecAuthFailed)]
        for error in errors {
            texts.append("\(error)")
            texts.append(error.localizedDescription)
        }
        let asking = CombinedSecretStore(backing: HostKeychainSecretStore(keychain: server.keychain, copyMatching: { _, _ in errSecAuthFailed }), service: Self.serverService, account: "secrets")
        do { _ = try asking.get(service: "a", account: "b") } catch { texts.append("\(error)"); texts.append(error.localizedDescription) }
        let output = capture.finish()
        let everything = (texts + [output]).joined(separator: "\n")
        for value in Self.values.values { XCTAssertFalse(everything.contains(value), "a value reached an output or error text") }
        XCTAssertFalse(report.imported.isEmpty)
    }
}

// MARK: Doubles

/// Counts the reads that carry a value.
final class CountingStore: SecretStore, @unchecked Sendable {
    let inner: InMemorySecretStore
    private let lock = NSLock()
    private var count = 0
    var reads: Int { lock.withLock { count } }
    init(_ inner: InMemorySecretStore) { self.inner = inner }
    func get(service: String, account: String) throws -> Data? { lock.withLock { count += 1 }; return try inner.get(service: service, account: account) }
    func set(_ value: Data, service: String, account: String) throws { try inner.set(value, service: service, account: account) }
    func delete(service: String, account: String) throws { try inner.delete(service: service, account: account) }
    func accounts(service: String) throws -> [String] { try inner.accounts(service: service) }
}

/// Answers `denied` for the services it was told to, as a refused Keychain dialog does.
final class DenyingStore: SecretStore, @unchecked Sendable {
    let inner: InMemorySecretStore
    let denying: Set<String>
    init(_ inner: InMemorySecretStore, denying: [String]) { self.inner = inner; self.denying = Set(denying) }
    func get(service: String, account: String) throws -> Data? {
        if denying.contains(service) { throw SecretStoreError.denied }
        return try inner.get(service: service, account: account)
    }
    func set(_ value: Data, service: String, account: String) throws { try inner.set(value, service: service, account: account) }
    func delete(service: String, account: String) throws { try inner.delete(service: service, account: account) }
    func accounts(service: String) throws -> [String] { try inner.accounts(service: service) }
}

/// An item that asks for the user until `repair()`, as the server's own item does after a change of signature.
final class BrokenOnceStore: SecretStore, @unchecked Sendable {
    private let inner = InMemorySecretStore()
    private let lock = NSLock()
    private var broken = true
    func repair() { lock.withLock { broken = false } }
    func get(service: String, account: String) throws -> Data? {
        if lock.withLock({ broken }) { throw SecretStoreError.interactionNeeded }
        return try inner.get(service: service, account: account)
    }
    func set(_ value: Data, service: String, account: String) throws {
        if lock.withLock({ broken }) { throw SecretStoreError.interactionNeeded }
        try inner.set(value, service: service, account: account)
    }
    func delete(service: String, account: String) throws { try inner.delete(service: service, account: account) }
}

/// Redirects standard output and error to a file while it lives.
final class OutputCapture {
    private let file: URL
    private let savedOut: Int32, savedErr: Int32
    init() throws {
        file = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-output-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        fflush(stdout); fflush(stderr)
        savedOut = dup(1); savedErr = dup(2)
        let descriptor = open(file.path, O_WRONLY | O_APPEND)
        dup2(descriptor, 1); dup2(descriptor, 2)
        close(descriptor)
    }
    func finish() -> String {
        fflush(stdout); fflush(stderr)
        dup2(savedOut, 1); dup2(savedErr, 2)
        close(savedOut); close(savedErr)
        defer { try? FileManager.default.removeItem(at: file) }
        return (try? String(contentsOf: file, encoding: .utf8)) ?? ""
    }
}
