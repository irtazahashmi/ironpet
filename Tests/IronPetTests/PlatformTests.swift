import XCTest
@testable import IronPet
@testable import IronPetCore
import IronPetKit
@testable import IronPetMacServer
@testable import IronPetRemoteNetwork

/// Records every service and account that is read or written, so a test can pin the strings stored items are found by.
final class RecordingSecretStore: SecretStore, @unchecked Sendable {
    struct Call: Equatable { let op: String; let service: String; let account: String }
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    private var log: [Call] = []

    var calls: [Call] { lock.withLock { log } }

    func get(service: String, account: String) throws -> Data? {
        lock.withLock { log.append(Call(op: "get", service: service, account: account)); return values["\(service)/\(account)"] }
    }
    func set(_ value: Data, service: String, account: String) throws {
        lock.withLock { log.append(Call(op: "set", service: service, account: account)); values["\(service)/\(account)"] = value }
    }
    func delete(service: String, account: String) throws {
        lock.withLock { log.append(Call(op: "delete", service: service, account: account)); values["\(service)/\(account)"] = nil }
    }
}

/// Holds one item the running build may not read without a dialog: it throws `interactionNeeded` without a prompt, and `denied` with one.
final class LockedSecretStoreAllowingPrompt: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var main = 0
    let item: Data
    init(item: Data) { self.item = item }
    var mainThreadReads: Int { lock.withLock { main } }
    func get(service: String, account: String) throws -> Data? { lock.withLock { if Thread.isMainThread { main += 1 } }; return item }
    func set(_ value: Data, service: String, account: String) throws {}
    func delete(service: String, account: String) throws {}
}

/// A secret store whose reads wait until the test signals, as a Keychain dialog does.
final class BlockingSecretStore: SecretStore, @unchecked Sendable {
    let release = DispatchSemaphore(value: 0)
    let entered = DispatchSemaphore(value: 0)
    private let item = Data(repeating: 5, count: 32)
    func get(service: String, account: String) throws -> Data? {
        entered.signal()
        release.wait()
        return item
    }
    func set(_ value: Data, service: String, account: String) throws {}
    func delete(service: String, account: String) throws {}
}

final class LockedSecretStore: SecretStore, @unchecked Sendable {
    struct Denied: Error {}
    private let lock = NSLock()
    private var log: [String] = []
    private(set) var item: Data
    let deniesWithPrompt: Bool
    init(item: Data, deniesWithPrompt: Bool = false) { self.item = item; self.deniesWithPrompt = deniesWithPrompt }

    var ops: [String] { lock.withLock { log } }

    func get(service: String, account: String) throws -> Data? { try get(service: service, account: account, allowingPrompt: true) }
    func get(service: String, account: String, allowingPrompt: Bool) throws -> Data? {
        lock.withLock { log.append("get") }
        if !allowingPrompt { throw SecretStoreError.interactionNeeded }
        if deniesWithPrompt { throw Denied() }
        return item
    }
    func set(_ value: Data, service: String, account: String) throws { lock.withLock { log.append("set"); item = value } }
    func delete(service: String, account: String) throws { lock.withLock { log.append("delete") } }
}

struct FakeAppInfo: AppInfo {
    var owners: [Int32: String]
    func owningBundleID(pid: Int32) throws -> String? { owners[pid] }
    func displayName(bundleID: String) throws -> String? { bundleID }
}

struct FixedClock: WallClock {
    var date: Date
    var zone: TimeZone
    var now: Date { date }
    var timeZone: TimeZone { zone }
}

@MainActor
final class PlatformTests: XCTestCase {
    /// The Mac platform over the real recorder and speaker, and a capture service on an in-memory database.
    static func macPlatform() -> Platform {
        let capture = CaptureService(store: CaptureStore(database: APITestSupport.memoryDatabase()), config: { Config().screenCapture })
        return Platform.mac(meetings: MeetingController(), speech: SpeechPlayer(), capture: capture)
    }

    func testMacPlatformReportsEveryCapabilityAsSupported() {
        let capabilities = Self.macPlatform().capabilities
        XCTAssertEqual(capabilities.map(\.name), ["SecretStore", "ProcessSpawner", "LogSink", "AppInfo", "WallClock", "MeetingRecorder",
                                                  "CaptureControl", "SpeechOutput", "PetAssets", "FileIntake", "PresenceSource", "URLOpener",
                                                  "AudioTranscoder", "PermissionProbe"])
        XCTAssertTrue(capabilities.allSatisfy(\.supported))
    }

    func testUnsupportedPlatformReportsEveryCapabilityAsUnsupported() {
        XCTAssertTrue(Platform.unsupported.capabilities.allSatisfy { !$0.supported })
    }

    func testCapabilitiesReportOnlyTheUnsupportedAdapter() {
        var platform = Self.macPlatform()
        platform.secrets = UnsupportedSecretStore()
        XCTAssertEqual(platform.capabilities.filter { !$0.supported }.map(\.name), ["SecretStore"])
    }

    func testAFakePlatformCanBeBuiltFromFakes() throws {
        let platform = Platform(secrets: InMemorySecretStore(), processes: POSIXProcessSpawner(), log: StderrLogSink(),
                                appInfo: FakeAppInfo(owners: [1: "x"]), clock: FixedClock(date: Date(timeIntervalSince1970: 5), zone: TimeZone(identifier: "UTC")!),
                                meetings: FakeMeetingRecorder(), capture: FakeCaptureControl(), speech: FakeSpeechOutput(), pets: FakePetAssets(),
                                files: FakeFileIntake(), presence: FakePresenceSource(), opener: FakeURLOpener(), audio: FakeAudioTranscoder(),
                                permissions: FakePermissionProbe())
        XCTAssertEqual(try platform.clock.now, Date(timeIntervalSince1970: 5))
        XCTAssertTrue(platform.capabilities.allSatisfy(\.supported))
    }

    func testEveryUnsupportedAdapterNamesItsCapability() async throws {
        let platform = PlatformName.current
        func expect(_ capability: String, file: StaticString = #filePath, line: UInt = #line, _ body: () throws -> Void) {
            XCTAssertThrowsError(try body(), file: file, line: line) {
                XCTAssertEqual($0 as? CapabilityError, .unsupported(capability: capability, platform: platform), file: file, line: line)
            }
        }
        let secrets = UnsupportedSecretStore()
        expect("SecretStore") { _ = try secrets.get(service: "s", account: "a") }
        expect("SecretStore") { try secrets.set(Data(), service: "s", account: "a") }
        expect("SecretStore") { try secrets.delete(service: "s", account: "a") }
        let processes = UnsupportedProcessSpawner()
        expect("ProcessSpawner") { _ = try processes.spawn(ProcessSpec(executable: "/bin/sh")) }
        expect("ProcessSpawner") { _ = try processes.shell(command: "true", environment: nil) }
        let appInfo = UnsupportedAppInfo()
        expect("AppInfo") { _ = try appInfo.owningBundleID(pid: 1) }
        expect("AppInfo") { _ = try appInfo.displayName(bundleID: "x") }
        let clock = UnsupportedClock()
        expect("WallClock") { _ = try clock.now }
        expect("WallClock") { _ = try clock.timeZone }
        XCTAssertFalse(UnsupportedLogSink().isSupported)
        let presence = UnsupportedPresenceSource()
        expect("PresenceSource") { _ = try presence.idleSeconds() }
        XCTAssertEqual(presence.idleOrZero(), 0, "an unsupported source reports a user who is at the keyboard")
        XCTAssertFalse(presence.isScreenLocked())
        XCTAssertFalse(presence.wokeSince(.distantPast))
        XCTAssertTrue(presence.micCalls().isEmpty)
        let opener = UnsupportedURLOpener()
        expect("URLOpener") { try opener.open(URL(string: "https://example.com")!) }
        let audio = UnsupportedAudioTranscoder()
        expect("AudioTranscoder") { _ = try audio.wav(from: URL(fileURLWithPath: "/x.wav"), maxSeconds: 1) }
        let mic = UnsupportedConversationMic()
        do {
            try await mic.start()
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? CapabilityError, .unsupported(capability: "ConversationListening", platform: platform))
        }
        do {
            _ = try await UnsupportedDiarizer().diarize(wav: URL(fileURLWithPath: "/x.wav"))
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? CapabilityError, .unsupported(capability: "SpeakerDiarizing", platform: platform))
        }
        XCTAssertEqual(CapabilityError.unsupported(capability: "SecretStore", platform: "Linux").localizedDescription, "SecretStore is not available on Linux")
    }

    // MARK: Items stored before the adapters existed must still be found

    func testVoiceKeyUsesTheSameServiceAndAccountAsBefore() {
        let store = RecordingSecretStore()
        let key = VoiceKey(store: store)
        XCTAssertTrue(key.save("  abc "))
        XCTAssertEqual(key.load(), "abc")
        key.delete()
        XCTAssertEqual(Set(store.calls.map { "\($0.service)/\($0.account)" }), ["ironpet.voice/api-key"])
        XCTAssertEqual(store.calls.map(\.op), ["set", "get", "delete"], "save replaces in place, never deleting first")
    }

    func testTelegramTokenUsesTheSameServiceAndAccountAsBefore() {
        let store = RecordingSecretStore()
        let token = TelegramToken(secrets: store)
        XCTAssertTrue(token.save("123:abc"))
        XCTAssertEqual(token.load(), "123:abc")
        XCTAssertTrue(token.save(""))
        XCTAssertNil(token.load())
        XCTAssertEqual(Set(store.calls.map { "\($0.service)/\($0.account)" }), ["ironpet.telegram/bot-token"])
    }

    func testVoiceStoreKeyIsCreatedOnceUnderTheSameServiceAndAccount() throws {
        let store = RecordingSecretStore()
        let first = try XCTUnwrap(VoiceStoreKey(store: store).load())
        let second = try XCTUnwrap(VoiceStoreKey(store: store).load())
        XCTAssertEqual(first.withUnsafeBytes { Data($0) }, second.withUnsafeBytes { Data($0) })
        XCTAssertEqual(Set(store.calls.map { "\($0.service)/\($0.account)" }), ["ironpet.voiceprints/store-key"])
        XCTAssertEqual(store.calls.map(\.op), ["get", "set", "get"])
    }

    /// S2: a key that cannot be read is never answered with a new one, which would replace the item and orphan the stored voices.
    func testVoiceStoreKeyNeverReplacesAnItemItCannotRead() {
        let original = Data(repeating: 7, count: 32)
        for store in [LockedSecretStore(item: original), LockedSecretStore(item: original, deniesWithPrompt: true)] {
            let reader = VoiceStoreKey(store: store)
            if case .locked = reader.read(allowingPrompt: false) {} else { XCTFail("a no-prompt read of a locked item must be .locked") }
            if store.deniesWithPrompt {
                if case .locked = reader.read(allowingPrompt: true) {} else { XCTFail("a denied read must be .locked") }
                XCTAssertNil(reader.load())
            }
            XCTAssertEqual(store.item, original)
            XCTAssertFalse(store.ops.contains("set"), "\(store.ops)")
        }
    }

    /// S1 and S2: the provider answers nil on the main thread without reading, and loads the key on a background queue.
    @MainActor
    func testVoiceKeyProviderNeverReadsOnTheMainThread() async throws {
        let allowing = LockedSecretStoreAllowingPrompt(item: Data(repeating: 9, count: 32))
        let second = VoiceKeyProvider(key: VoiceStoreKey(store: allowing))
        let loadedSecond = expectation(description: "second loaded")
        second.didLoad = { loadedSecond.fulfill() }
        XCTAssertNil(second.current())
        await fulfillment(of: [loadedSecond], timeout: 5)
        XCTAssertEqual(allowing.mainThreadReads, 0)
        XCTAssertNotNil(second.current())
        XCTAssertFalse(second.isLocked)
    }

    /// `VoiceStore` calls the key closure with its non-recursive lock held, and the catch-up reads the store again.
    func testVoiceKeyProviderCallbackRunsOutsideTheCallersLock() {
        let provider = VoiceKeyProvider(key: VoiceStoreKey(store: LockedSecretStoreAllowingPrompt(item: Data(repeating: 9, count: 32))), isMainThread: { false })
        let outer = NSLock()
        let ran = expectation(description: "didLoad ran")
        provider.didLoad = { outer.lock(); outer.unlock(); ran.fulfill() }
        outer.lock()
        XCTAssertNotNil(provider.current())
        outer.unlock()
        wait(for: [ran], timeout: 5)
    }

    /// S1: a read that blocks on a dialog never stalls the main thread. Launch wiring returns, the voice list answers at once and reads
    /// as locked, and it unlocks when the dialog is answered.
    @MainActor
    func testABlockedKeychainReadNeverStallsTheMainThread() async throws {
        let secrets = BlockingSecretStore()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("voices-\(UUID().uuidString).enc")
        try Data("x".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let started = Date()
        let provider = VoiceKeyProvider(key: VoiceStoreKey(store: secrets))
        let store = VoiceStore(url: file, key: { provider.current() })
        store.keyReady = { provider.isLoaded }
        let loaded = expectation(description: "key loaded")
        provider.didLoad = { loaded.fulfill() }
        provider.warm(allowingPrompt: false)
        XCTAssertEqual(secrets.entered.wait(timeout: .now() + 5), .success, "the load starts on a background queue")
        XCTAssertEqual(store.voices(), [])
        XCTAssertNil(store.sealingKey())
        XCTAssertTrue(store.isLocked)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "the main thread waited on the blocked read")
        secrets.release.signal()
        secrets.release.signal()
        await fulfillment(of: [loaded], timeout: 5)
        XCTAssertFalse(store.isLocked)
    }

    /// The Settings notice: locked only while a voice file exists and its key is not loaded.
    func testVoicesAreLockedOnlyWhileAFileWaitsForItsKey() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("voices-\(UUID().uuidString).enc")
        defer { try? FileManager.default.removeItem(at: file) }
        var ready = false
        let store = VoiceStore(url: file, key: { nil })
        store.keyReady = { ready }
        XCTAssertFalse(store.isLocked, "no file, nothing to unlock")
        try Data("x".utf8).write(to: file)
        XCTAssertTrue(store.isLocked)
        ready = true
        XCTAssertFalse(store.isLocked)
    }

    func testVoiceKeyProviderReportsLockedWhenTheKeychainWouldAsk() {
        let store = LockedSecretStore(item: Data(repeating: 9, count: 32))
        let provider = VoiceKeyProvider(key: VoiceStoreKey(store: store), isMainThread: { false })
        provider.warm(allowingPrompt: false)
        let deadline = Date().addingTimeInterval(5)
        while !provider.isLocked, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertTrue(provider.isLocked)
        XCTAssertFalse(store.ops.contains("set"))
    }

    func testVoiceStoreKeyIsNilWhenTheStoreCannotKeepIt() {
        XCTAssertNil(VoiceStoreKey(store: UnsupportedSecretStore()).load())
        XCTAssertNil(VoiceKey(store: UnsupportedSecretStore()).load())
    }

    @MainActor
    func testSessionStoreAsksAppInfoWhichAppOwnsTheAgent() {
        let store = SessionStore()
        store.appInfo = FakeAppInfo(owners: [4242: "com.example.terminal"])
        var origin = SessionOrigin()
        origin.pid = 4242
        store.apply(HookEvent(source: .claude, name: "UserPromptSubmit", payload: ["session_id": "s1", "prompt": "hi"], origin: origin))
        XCTAssertEqual(store.sessions["claude:s1"]?.origin.ownerBundleID, "com.example.terminal")
        origin.pid = 1
        store.apply(HookEvent(source: .claude, name: "UserPromptSubmit", payload: ["session_id": "s2", "prompt": "hi"], origin: origin))
        XCTAssertNil(store.sessions["claude:s2"]?.origin.ownerBundleID)
    }

    @MainActor
    func testSessionStoreWithoutAppInfoLeavesTheOwnerEmpty() {
        let store = SessionStore()
        var origin = SessionOrigin()
        origin.pid = getpid()
        store.apply(HookEvent(source: .claude, name: "UserPromptSubmit", payload: ["session_id": "s1", "prompt": "hi"], origin: origin))
        XCTAssertNil(store.sessions["claude:s1"]?.origin.ownerBundleID)
    }
}

/// Until the import allow-list test of PR 8 exists, these scans keep the files that moved off a platform API from reaching for it again.
final class AdapterBoundaryTests: XCTestCase {
    private static let roots: [URL] = {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return ["Sources/IronPet", "Sources/IronPetCore"].map { repo.appendingPathComponent($0) }
    }()

    private static func files() -> [(path: String, code: String)] {
        roots.flatMap { root -> [(path: String, code: String)] in
            guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }
            return walker.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }.compactMap { url in
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
                let code = text.split(separator: "\n", omittingEmptySubsequences: false)
                    .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
                return (String(url.path.dropFirst(root.path.count + 1)), code)
            }
        }
    }

    /// Files that may name a platform API: the Mac adapters, and the TLS identity and listener code that stays Mac code.
    private func offenders(_ pattern: String, allowed: (String) -> Bool) -> [String] {
        Self.files().filter { !allowed($0.path) && $0.code.range(of: pattern, options: .regularExpression) != nil }.map(\.path).sorted()
    }

    private func isMacAdapter(_ path: String) -> Bool { path.hasPrefix("Platform/Mac/") }

    func testSecItemCallsStayInTheKeychainAdapter() {
        // RemoteTLSKeychain builds the TLS identity (SecItemImport, SecItemAdd for the certificate). That is Mac code, not secret storage.
        XCTAssertEqual(offenders(#"\bSecItem\w*\("#) { isMacAdapter($0) || $0 == "Remote/RemoteTLSKeychain.swift" }, [])
    }

    func testSecretConsumersDoNotImportSecurityOrDarwin() {
        let moved = ["Voice/VoiceKey.swift", "Telegram/TelegramAPI.swift", "Meeting/VoiceStore.swift", "Sessions/SessionStore.swift"]
        for file in Self.files() where moved.contains(file.path) {
            XCTAssertNil(file.code.range(of: #"^import (Security|Darwin)\b"#, options: [.regularExpression]), "\(file.path) imports a platform module")
        }
    }

    func testProcessInfoLookupsStayInTheMacAdapter() {
        // RemoteNetwork lists the Mac's network interfaces with sysctl-family calls and stays Mac code.
        XCTAssertEqual(offenders(#"\b(proc_pidpath|sysctl)\("#) { isMacAdapter($0) || $0 == "Remote/RemoteNetwork.swift" }, [])
    }

    func testPosixSpawnStaysInTheSpawner() {
        XCTAssertEqual(offenders(#"\bposix_spawn\w*"#) { $0 == "Platform/POSIXProcessSpawner.swift" }, [])
    }

    func testSpawnSitesUseTheSpawnerNotProcess() {
        let sites = ["Chat/ACP/ACPAgent.swift", "Chat/ACP/ACPBackend.swift", "Chat/ACP/ACPClient.swift", "Chat/ACP/ACPRuntime.swift",
                     "Chat/ACP/TerminalLauncher.swift", "Automations/PollEngine.swift", "Automations/StreamProcess.swift"]
        for file in Self.files() where sites.contains(file.path) {
            XCTAssertNil(file.code.range(of: #"\bProcess\(\)"#, options: .regularExpression), "\(file.path) starts a Process itself")
        }
    }

    func testCorePlatformFilesImportNoMacModule() {
        for file in Self.files() where file.path.hasPrefix("Platform/") && !isMacAdapter(file.path) {
            XCTAssertNil(file.code.range(of: #"^import (AppKit|SwiftUI|Combine|Security|os)\b"#, options: .regularExpression),
                         "\(file.path) imports a Mac-only module")
        }
    }

    func testNoAdapterIsLookedUpGlobally() {
        XCTAssertEqual(offenders(#"\b(Platform|KeychainSecretStore|POSIXProcessSpawner|MacAppInfo|OSLogLog)\.shared\b"#) { _ in false }, [])
        XCTAssertEqual(offenders(#"static (let|var) (shared|current|default)\w*\s*(:\s*(any )?(SecretStore|ProcessSpawner|AppInfo|LogSink|WallClock|Platform))"#) { _ in false }, [])
    }
}

/// Scenario S3 of the Keychain launch brief: wiring the secret consumers at launch reads no secret. Each one reads when it is used.
@MainActor
final class LaunchSecretReadTests: XCTestCase {
    func testWiringTheSecretConsumersReadsNothing() {
        let secrets = RecordingSecretStore()
        let voiceKey = VoiceKey(store: secrets)
        let previousKeys = BuiltinAgent.keys
        defer { BuiltinAgent.keys = previousKeys }
        BuiltinAgent.keys = BuiltinAgentKeys(store: secrets)
        _ = MeetingKeyCache(voiceKey: voiceKey)
        _ = VoiceStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("launch-\(UUID().uuidString)"),
                       key: { VoiceStoreKey(store: secrets).load() })
        _ = ComposioAPI(store: ComposioCredentialStore(store: secrets), transport: { _ in (Data(), 404) })
        let bridge = TelegramBridge(client: TelegramAPI(token: { TelegramToken(secrets: secrets).load() }), host: ChatAPI(session: ChatSession(restore: false)),
                                    tokens: TelegramToken(secrets: secrets),
                                    storage: .init(users: { [] }, add: { _ in }, remove: { _ in }, offset: { 0 }, setOffset: { _ in }))
        _ = bridge
        XCTAssertEqual(secrets.calls, [])
    }

    /// The launch code may name a secret reader only inside a closure that runs later. These two lines are the closures.
    func testAppDelegateReadsSecretsOnlyInsideClosures() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/IronPet/App/AppDelegate.swift"), encoding: .utf8)
        let reads = source.split(separator: "\n").filter {
            $0.range(of: #"(voiceKey|telegramTokens|keys)\.(load|isSet|read|maskedKey)\b|VoiceStoreKey\("#, options: .regularExpression) != nil
        }
        XCTAssertEqual(reads.count, 2, "\(reads)")
        XCTAssertTrue(reads.allSatisfy { $0.contains("{") || $0.contains("VoiceKeyProvider(") }, "a secret read outside a closure: \(reads)")
    }

    /// `settingsModel` builds the Telegram bridge, which reads `api.chat`. `api` is nil until `setUpAutomations()` runs, so touching either earlier traps at launch.
    func testLaunchTouchesSettingsModelOnlyAfterTheAPIExists() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/IronPet/App/AppDelegate.swift"), encoding: .utf8)
        let launch = try XCTUnwrap(source.range(of: "func applicationDidFinishLaunching"))
        let call = try XCTUnwrap(source.range(of: "\n        setUpAutomations()\n", range: launch.upperBound..<source.endIndex))
        let setUp = try XCTUnwrap(source.range(of: "func setUpAutomations()", range: call.upperBound..<source.endIndex))
        let assign = try XCTUnwrap(source.range(of: "api = IronPetAPI(", range: setUp.upperBound..<source.endIndex))
        // The launch code before the call, then the start of `setUpAutomations()` up to the assignment.
        let early = (source[launch.upperBound..<call.lowerBound] + "\n" + source[setUp.upperBound..<assign.lowerBound]).split(separator: "\n").filter {
            !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//")
                && ($0.contains("settingsModel") || ($0.contains("telegram") && !$0.contains("self.telegram.refreshToken()")))
        }
        XCTAssertEqual(early.map(String.init), [], "used before the API exists")
    }
}

final class LogSinkTests: XCTestCase {
    final class Capture: LogSink, @unchecked Sendable {
        var lines: [String] = []
        func note(category: String, _ message: String) { lines.append("\(category): \(message)") }
    }

    func testALogWithASinkWritesThroughIt() {
        let capture = Capture()
        let log = Log(subsystem: "com.ironpet", category: "chat", sink: capture)
        log.notice("one")
        log.info("two")
        XCTAssertEqual(capture.lines, ["chat: one", "chat: two"])
    }
}
