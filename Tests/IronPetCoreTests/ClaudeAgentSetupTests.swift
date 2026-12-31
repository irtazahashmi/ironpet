#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import XCTest
@testable import IronPetCore

private struct StubSetupFetcher: ReleaseFetcher {
    var routes: [String: Data] = [:]
    var failure: Error?

    func data(from url: URL) async throws -> Data {
        if let failure { throw failure }
        if let exact = routes[url.path] { return exact }
        if let byName = routes[url.lastPathComponent] { return byName }
        throw ClaudeAgentError.server("HTTP 404")
    }

    func file(from url: URL, progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> URL {
        let data = try await self.data(from: url)
        progress(Int64(data.count), Int64(data.count))
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("claude-setup-stub-\(UUID().uuidString)")
        try data.write(to: out)
        return out
    }
}

final class ClaudeAgentSetupTests: XCTestCase {
    private var dir: URL!
    private let spawner = POSIXProcessSpawner()

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("claude-setup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        ClaudeAgent.directoryOverride = dir.appendingPathComponent("agent")
    }

    override func tearDown() {
        ClaudeAgent.directoryOverride = nil
        try? FileManager.default.removeItem(at: dir)
    }

    private func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func makeFetcher(version: String = "2.1.332", binary: Data, platform: String = "darwin-arm64") -> StubSetupFetcher {
        let manifest: [String: Any] = [
            "version": version,
            "platforms": [
                platform: [
                    "binary": "claude",
                    "checksum": sha(binary),
                    "size": 384_000_000,
                ]
            ]
        ]
        let manifestData = try! JSONSerialization.data(withJSONObject: manifest)
        return StubSetupFetcher(routes: [
            "/releases/stable": Data(version.utf8),
            "/releases/\(version)/manifest.json": manifestData,
            "/releases/\(version)/\(platform)/claude": binary,
        ])
    }

    @MainActor
    func testLoadOfferComputesTotalBytesWithAndWithoutRuntime() async {
        let binary = Data("#!/bin/sh\necho ok\n".utf8)
        let fetcher = makeFetcher(binary: binary)
        let base = URL(string: "https://example.test/releases")!

        let withBun = ClaudeAgentSetup(
            fetcher: fetcher,
            releaseBaseURL: base,
            platform: "darwin-arm64",
            runtimeNeeded: { _ in true },
            executableLookup: { nil },
            userExecutableLookup: { nil }
        )
        withBun.spawner = spawner
        await withBun.loadOffer()
        XCTAssertEqual(withBun.offer?.totalBytes, 384_000_000 + ClaudeAgent.runtimeSizeBytes)
        XCTAssertEqual(withBun.offer?.needsRuntime, true)

        let noBun = ClaudeAgentSetup(
            fetcher: fetcher,
            releaseBaseURL: base,
            platform: "darwin-arm64",
            runtimeNeeded: { _ in false },
            executableLookup: { nil },
            userExecutableLookup: { nil }
        )
        noBun.spawner = spawner
        await noBun.loadOffer()
        XCTAssertEqual(noBun.offer?.totalBytes, 384_000_000)
        XCTAssertEqual(noBun.offer?.needsRuntime, false)
    }

    @MainActor
    func testInstallDownloadsClaudeAndChecksAuth() async {
        let binary = Data("#!/bin/sh\necho ok\n".utf8)
        let fetcher = makeFetcher(binary: binary)
        let base = URL(string: "https://example.test/releases")!

        let setup = ClaudeAgentSetup(
            fetcher: fetcher,
            releaseBaseURL: base,
            platform: "darwin-arm64",
            runtimeNeeded: { _ in false },
            executableLookup: { ClaudeAgent.isInstalled ? ClaudeAgent.executable : nil },
            userExecutableLookup: { nil },
            authStatusCheck: { _, _ in .signedOut }
        )
        setup.spawner = spawner

        let ok = await setup.install()
        XCTAssertTrue(ok)
        XCTAssertEqual(setup.state, .ready("2.1.332"))
        XCTAssertEqual(setup.authState, .signedOut)
        XCTAssertEqual(setup.source, .managed("2.1.332"))
    }

    /// Records every URL the setup asks for. Every zip is rejected by its checksum, which is after both downloads.
    private final class RecordingFetcher: ReleaseFetcher, @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [URL] = []
        var requested: [URL] { lock.lock(); defer { lock.unlock() }; return urls }
        func data(from url: URL) async throws -> Data {
            lock.lock(); urls.append(url); lock.unlock()
            return Data(url.lastPathComponent == "SHASUMS256.txt" ? "\(String(repeating: "0", count: 64))  \(DownloadedRuntime.assetName)\n".utf8 : "zip".utf8)
        }
        func file(from url: URL, progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> URL {
            let data = try await self.data(from: url)
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("claude-setup-rec-\(UUID().uuidString)")
            try data.write(to: out)
            return out
        }
    }

    @MainActor
    func testTheRuntimeComesFromTheUrlsDownloadedRuntimeNamesForThePlatform() async {
        let fetcher = RecordingFetcher()
        let setup = ClaudeAgentSetup(
            fetcher: fetcher,
            runtimeNeeded: { _ in true },
            runtimeDirectory: dir.appendingPathComponent("runtime"),
            executableLookup: { URL(fileURLWithPath: "/usr/bin/true") },
            userExecutableLookup: { URL(fileURLWithPath: "/usr/bin/true") }
        )
        setup.spawner = spawner
        let ok = await setup.install()
        XCTAssertFalse(ok, "the zip's checksum does not match")
        XCTAssertEqual(Set(fetcher.requested), [DownloadedRuntime.releaseURL("SHASUMS256.txt"), DownloadedRuntime.releaseURL(DownloadedRuntime.assetName)])
        #if os(Windows)
        XCTAssertEqual(DownloadedRuntime.assetName, "node-v24.22.1-win-x64.zip")
        XCTAssertEqual(DownloadedRuntime.releaseURL("x").host, "nodejs.org")
        #else
        XCTAssertEqual(DownloadedRuntime.releaseURL("x").host, "github.com")
        #endif
    }

    @MainActor
    func testSignInAndSignOutTransitions() async {
        let fakeExe = dir.appendingPathComponent("claude")
        let setup = ClaudeAgentSetup(
            executableLookup: { fakeExe },
            userExecutableLookup: { fakeExe },
            authStatusCheck: { _, _ in .signedOut },
            authSignIn: { _, _ in .subscription(label: "Claude Pro", email: "user@example.com") },
            authSignOut: { _, _ in }
        )
        setup.spawner = spawner

        await setup.refreshAuth()
        XCTAssertEqual(setup.authState, .signedOut)

        let signedIn = await setup.signIn()
        XCTAssertTrue(signedIn)
        XCTAssertEqual(setup.authState, .signedIn(.subscription(label: "Claude Pro", email: "user@example.com")))

        await setup.signOut()
        XCTAssertEqual(setup.authState, .signedOut)
    }

    @MainActor
    func testFailedSignInReportsErrorAndCanRetry() async {
        let fakeExe = dir.appendingPathComponent("claude")
        var attempts = 0
        let setup = ClaudeAgentSetup(
            executableLookup: { fakeExe },
            userExecutableLookup: { fakeExe },
            authSignIn: { _, _ in
                attempts += 1
                if attempts == 1 { throw ClaudeAgentError.signInFailed("browser closed") }
                return .subscription(label: "Claude Max", email: nil)
            }
        )
        setup.spawner = spawner

        let first = await setup.signIn()
        XCTAssertFalse(first)
        if case .failed(let message) = setup.authState {
            XCTAssertTrue(message.contains("browser closed"))
        } else {
            XCTFail("expected failed authState, got \(setup.authState)")
        }

        let second = await setup.signIn()
        XCTAssertTrue(second)
        XCTAssertTrue(setup.authState.isSignedIn)
    }

    @MainActor
    func testUpdateIfDueUpgradesManagedCopyQuietly() async throws {
        let v1 = Data("#!/bin/sh\necho v1\n".utf8)
        let rel1 = ClaudeAgentRelease(version: "2.1.1", platform: "darwin-arm64", binaryURL: URL(string: "https://example.test/claude")!, checksum: sha(v1), size: Int64(v1.count))
        try await ClaudeAgent.install(release: rel1, spawner: spawner, fetcher: StubSetupFetcher(routes: ["claude": v1]))

        let v2 = Data("#!/bin/sh\necho v2\n".utf8)
        let setup = ClaudeAgentSetup(
            fetcher: makeFetcher(version: "2.1.2", binary: v2),
            releaseBaseURL: URL(string: "https://example.test/releases")!,
            platform: "darwin-arm64",
            runtimeNeeded: { _ in false },
            executableLookup: { ClaudeAgent.isInstalled ? ClaudeAgent.executable : nil },
            userExecutableLookup: { nil }
        )
        setup.spawner = spawner

        await setup.updateIfDue(now: Date(timeIntervalSince1970: 200_000))
        XCTAssertEqual(ClaudeAgent.installedVersion, "2.1.2")
        XCTAssertEqual(setup.state, .ready("2.1.2"))
    }

    @MainActor
    func testCancelSignInFollowedByImmediateRestartDoesNotLetCancelledAttemptClobberNewSignIn() async {
        let fakeExe = dir.appendingPathComponent("claude")
        let gate = SignInRaceGate()
        let setup = ClaudeAgentSetup(
            executableLookup: { fakeExe },
            userExecutableLookup: { fakeExe },
            authSignIn: { _, _ in
                let attempt = gate.nextAttempt()
                if attempt == 1 {
                    // Wait until the test releases attempt 1 after attempt 2 has already started.
                    await gate.waitForFirstRelease()
                    throw ClaudeAgentError.signInCancelled
                }
                return await gate.waitForSecondResult()
            }
        )
        setup.spawner = spawner

        // Start attempt 1 and wait until it is inside authSignIn.
        let firstTask = Task { await setup.signIn() }
        await gate.waitUntilFirstEntered()
        XCTAssertEqual(setup.authState, .signingIn)

        // Cancel attempt 1, then immediately start attempt 2 while attempt 1 has not unwound yet.
        setup.cancelSignIn()
        XCTAssertEqual(setup.authState, .signedOut)

        let secondTask = Task { await setup.signIn() }
        await gate.waitUntilSecondEntered()
        XCTAssertEqual(setup.authState, .signingIn)

        // Let attempt 1 unwind with .signInCancelled: it must NOT overwrite attempt 2's .signingIn state!
        gate.releaseFirst()
        let firstResult = await firstTask.value
        XCTAssertFalse(firstResult)
        XCTAssertEqual(setup.authState, .signingIn)

        // Now let attempt 2 succeed.
        gate.finishSecond(with: .subscription(label: "Claude Max", email: "alex@example.com"))
        let secondResult = await secondTask.value
        XCTAssertTrue(secondResult)
        XCTAssertEqual(setup.authState, .signedIn(.subscription(label: "Claude Max", email: "alex@example.com")))
    }

    // MARK: Cancel

    /// A release server whose download waits until it is cancelled or released, with a partial file in `scratch` meanwhile.
    private final class HeldFetcher: ReleaseFetcher, @unchecked Sendable {
        let inner: StubSetupFetcher
        let scratch: URL
        private let lock = NSLock()
        private var released = false
        init(inner: StubSetupFetcher, scratch: URL) { self.inner = inner; self.scratch = scratch }
        func release() { lock.lock(); released = true; lock.unlock() }
        private var isReleased: Bool { lock.lock(); defer { lock.unlock() }; return released }
        func data(from url: URL) async throws -> Data { try await inner.data(from: url) }
        func file(from url: URL, progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> URL {
            let partial = scratch.appendingPathComponent("partial-\(UUID().uuidString)")
            try Data("partial".utf8).write(to: partial)
            progress(10, 100)
            while !isReleased {
                do { try await Task.sleep(nanoseconds: 5_000_000) } catch {
                    try? FileManager.default.removeItem(at: partial)
                    throw error
                }
            }
            try? FileManager.default.removeItem(at: partial)
            return try await inner.file(from: url, progress: progress)
        }
    }

    @MainActor
    private func heldSetup(binary: Data, scratch: URL) -> (ClaudeAgentSetup, HeldFetcher) {
        let fetcher = HeldFetcher(inner: makeFetcher(binary: binary), scratch: scratch)
        let setup = ClaudeAgentSetup(
            fetcher: fetcher, releaseBaseURL: URL(string: "https://example.test/releases")!, platform: "darwin-arm64",
            runtimeNeeded: { _ in false }, executableLookup: { ClaudeAgent.isInstalled ? ClaudeAgent.executable : nil },
            userExecutableLookup: { nil }, authStatusCheck: { _, _ in .signedOut })
        setup.spawner = spawner
        return (setup, fetcher)
    }

    @MainActor
    func testCancelInstallStopsTheDownloadLeavesNothingAndAllowsANewOne() async throws {
        let scratch = dir.appendingPathComponent("scratch")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let (setup, fetcher) = heldSetup(binary: Data("#!/bin/sh\necho ok\n".utf8), scratch: scratch)
        let first = Task { await setup.install() }
        for _ in 0..<400 where !setup.isInstalling || (try? FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty) != false {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(setup.isInstalling)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratch.path).count, 1, "the partial file exists while it downloads")
        setup.cancelInstall()
        XCTAssertEqual(setup.state, .notInstalled)
        let installed = await first.value
        XCTAssertFalse(installed)
        XCTAssertEqual(setup.state, .notInstalled, "the stopped download does not report a failure afterwards")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: scratch.path), [], "no partial file is left")
        XCTAssertFalse(ClaudeAgent.isInstalled)
        // A new download works.
        fetcher.release()
        let again = await setup.install()
        XCTAssertTrue(again)
        XCTAssertEqual(setup.state, .ready("2.1.332"))
    }

    @MainActor
    func testCancelInstallDoesNothingWhenNothingDownloads() async {
        let (setup, _) = heldSetup(binary: Data("x".utf8), scratch: dir)
        setup.cancelInstall()
        XCTAssertEqual(setup.state, .notInstalled)
        setup.loadPreview(.ready("2.0.0"))
        setup.cancelInstall()
        XCTAssertEqual(setup.state, .ready("2.0.0"))
    }

    @MainActor
    func testRefreshPopulatesUserInstalledSourceAndNeedsCLIInstallOffMainThread() async {
        let fakeExe = dir.appendingPathComponent("claude")
        let setup = ClaudeAgentSetup(
            executableLookup: { fakeExe },
            userExecutableLookup: { fakeExe }
        )
        // Before refresh(), init() did not touch userExecutableLookup.
        XCTAssertEqual(setup.source, .notInstalled)
        XCTAssertTrue(setup.needsCLIInstall)

        await setup.refresh()
        XCTAssertEqual(setup.source, .userInstalled(fakeExe.path))
        XCTAssertFalse(setup.needsCLIInstall)
        XCTAssertTrue(setup.isReady)
    }
}

private final class SignInRaceGate: @unchecked Sendable { // Synchronized by `lock`.
    private let lock = NSLock()
    private var attempts = 0
    private var firstEntered = false
    private var secondEntered = false
    private var firstEnteredCont: CheckedContinuation<Void, Never>?
    private var secondEnteredCont: CheckedContinuation<Void, Never>?
    private var firstReleaseCont: CheckedContinuation<Void, Never>?
    private var firstReleased = false
    private var secondResultCont: CheckedContinuation<ClaudeAuthStatus, Never>?
    private var secondResult: ClaudeAuthStatus?

    func nextAttempt() -> Int {
        lock.withLock {
            attempts += 1
            return attempts
        }
    }

    func waitForFirstRelease() async {
        await withCheckedContinuation { cont in
            let alreadyReleased: Bool = lock.withLock {
                firstEntered = true
                firstEnteredCont?.resume()
                firstEnteredCont = nil
                if firstReleased { return true }
                firstReleaseCont = cont
                return false
            }
            if alreadyReleased { cont.resume() }
        }
    }

    func waitUntilFirstEntered() async {
        await withCheckedContinuation { cont in
            let done: Bool = lock.withLock {
                if firstEntered { return true }
                firstEnteredCont = cont
                return false
            }
            if done { cont.resume() }
        }
    }

    func releaseFirst() {
        let cont: CheckedContinuation<Void, Never>? = lock.withLock {
            firstReleased = true
            let c = firstReleaseCont
            firstReleaseCont = nil
            return c
        }
        cont?.resume()
    }

    func waitForSecondResult() async -> ClaudeAuthStatus {
        await withCheckedContinuation { cont in
            let result: ClaudeAuthStatus? = lock.withLock {
                secondEntered = true
                secondEnteredCont?.resume()
                secondEnteredCont = nil
                if let r = secondResult { return r }
                secondResultCont = cont
                return nil
            }
            if let result { cont.resume(returning: result) }
        }
    }

    func waitUntilSecondEntered() async {
        await withCheckedContinuation { cont in
            let done: Bool = lock.withLock {
                if secondEntered { return true }
                secondEnteredCont = cont
                return false
            }
            if done { cont.resume() }
        }
    }

    func finishSecond(with status: ClaudeAuthStatus) {
        let cont: CheckedContinuation<ClaudeAuthStatus, Never>? = lock.withLock {
            secondResult = status
            let c = secondResultCont
            secondResultCont = nil
            return c
        }
        cont?.resume(returning: status)
    }
}
