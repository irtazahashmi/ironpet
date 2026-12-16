#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import XCTest
@testable import IronPetCore

private struct StubClaudeFetcher: ReleaseFetcher {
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
        progress(Int64(data.count) / 2, Int64(data.count))
        progress(Int64(data.count), Int64(data.count))
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("claude-stub-\(UUID().uuidString)")
        try data.write(to: out)
        return out
    }
}

private final class ProgressRecorder: @unchecked Sendable { // Protected by `lock`.
    private let lock = NSLock()
    private var entries: [(Int64, Int64?)] = []

    func add(_ done: Int64, _ total: Int64?) { lock.withLock { entries.append((done, total)) } }
    var last: (Int64, Int64?)? { lock.withLock { entries.last } }
}

final class ClaudeAgentTests: XCTestCase {
    private var dir: URL!
    private let spawner = POSIXProcessSpawner()

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("claude-agent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        ClaudeAgent.directoryOverride = dir.appendingPathComponent("agent")
        ClaudeAgent.claudeDesktopOverride = nil
    }

    override func tearDown() {
        ClaudeAgent.directoryOverride = nil
        ClaudeAgent.claudeDesktopOverride = nil
        try? FileManager.default.removeItem(at: dir)
    }

    private func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func fakeBinary(marker: String = "2.1.332") -> Data {
        Data("#!/bin/sh\necho \"\(marker)\"\n".utf8)
    }

    private func manifest(platform: String = "darwin-arm64", checksum: String, size: Int64 = 384_000_000, binary: String = "claude") -> Data {
        let json: [String: Any] = [
            "version": "2.1.332",
            "platforms": [
                platform: [
                    "binary": binary,
                    "checksum": checksum,
                    "size": size,
                ]
            ]
        ]
        return try! JSONSerialization.data(withJSONObject: json)
    }

    // MARK: Version & Checksum validation

    func testValidatesSemverAndRejectsHTMLOrPathTraversal() {
        XCTAssertTrue(ClaudeAgent.isValidVersion("2.1.332"))
        XCTAssertTrue(ClaudeAgent.isValidVersion("2.1.332-beta.1"))
        XCTAssertFalse(ClaudeAgent.isValidVersion(""))
        XCTAssertFalse(ClaudeAgent.isValidVersion("<html>error</html>"))
        XCTAssertFalse(ClaudeAgent.isValidVersion("../2.1.0"))
        XCTAssertFalse(ClaudeAgent.isValidVersion("2.1.0/../../etc"))
    }

    func testLatestReleaseParsesStableAndManifest() async throws {
        let binary = fakeBinary()
        let sum = sha(binary)
        let base = URL(string: "https://example.test/releases")!
        let fetcher = StubClaudeFetcher(routes: [
            "/releases/stable": Data("2.1.332\n".utf8),
            "/releases/2.1.332/manifest.json": manifest(platform: "darwin-arm64", checksum: sum, size: 383_795_280),
        ])
        let release = try await ClaudeAgent.latestRelease(baseURL: base, platform: "darwin-arm64", fetcher: fetcher)
        XCTAssertEqual(release.version, "2.1.332")
        XCTAssertEqual(release.checksum, sum)
        XCTAssertEqual(release.size, 383_795_280)
        XCTAssertEqual(release.binaryURL.absoluteString, "https://example.test/releases/2.1.332/darwin-arm64/claude")
    }

    func testLatestReleaseRejectsInvalidVersionBody() async {
        let base = URL(string: "https://example.test/releases")!
        let fetcher = StubClaudeFetcher(routes: ["/releases/stable": Data("<html>502 Bad Gateway</html>".utf8)])
        do {
            _ = try await ClaudeAgent.latestRelease(baseURL: base, platform: "darwin-arm64", fetcher: fetcher)
            XCTFail("expected invalidVersion")
        } catch let error as ClaudeAgentError {
            guard case .invalidVersion = error else { return XCTFail("unexpected error: \(error)") }
        } catch {
            XCTFail("unexpected error type: \(error)")
        }
    }

    func testLatestReleaseRejectsMissingPlatformChecksum() async {
        let base = URL(string: "https://example.test/releases")!
        let fetcher = StubClaudeFetcher(routes: [
            "/releases/stable": Data("2.1.332".utf8),
            "/releases/2.1.332/manifest.json": manifest(platform: "darwin-x64", checksum: String(repeating: "a", count: 64)),
        ])
        do {
            _ = try await ClaudeAgent.latestRelease(baseURL: base, platform: "darwin-arm64", fetcher: fetcher)
            XCTFail("expected checksumMissing")
        } catch let error as ClaudeAgentError {
            XCTAssertEqual(error, .checksumMissing("darwin-arm64"))
        } catch {
            XCTFail("unexpected error type: \(error)")
        }
    }

    // MARK: Download, SHA-256 verification & Atomic swap

    func testInstallVerifiesChecksumSetsExecutableAndRecordsVersion() async throws {
        let binary = fakeBinary(marker: "v1")
        let release = ClaudeAgentRelease(
            version: "2.1.332",
            platform: "darwin-arm64",
            binaryURL: URL(string: "https://example.test/claude")!,
            checksum: sha(binary),
            size: Int64(binary.count)
        )
        let progress = ProgressRecorder()
        try await ClaudeAgent.install(release: release, spawner: spawner, fetcher: StubClaudeFetcher(routes: ["claude": binary])) { done, total in
            progress.add(done, total)
        }
        XCTAssertTrue(ClaudeAgent.isInstalled)
        XCTAssertEqual(ClaudeAgent.installedVersion, "2.1.332")
        XCTAssertEqual(progress.last?.0, Int64(binary.count))
    }

    func testTamperedBinaryIsRefusedAndNothingIsInstalled() async {
        let good = fakeBinary(marker: "good")
        let bad = fakeBinary(marker: "tampered")
        let release = ClaudeAgentRelease(
            version: "2.1.332",
            platform: "darwin-arm64",
            binaryURL: URL(string: "https://example.test/claude")!,
            checksum: sha(good),
            size: Int64(good.count)
        )
        do {
            try await ClaudeAgent.install(release: release, spawner: spawner, fetcher: StubClaudeFetcher(routes: ["claude": bad]))
            XCTFail("expected checksumMismatch")
        } catch let error as ClaudeAgentError {
            XCTAssertEqual(error, .checksumMismatch)
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        XCTAssertFalse(ClaudeAgent.isInstalled)
        XCTAssertNil(ClaudeAgent.installedVersion)
    }

    func testTamperedUpdateKeepsWorkingBuildInPlace() async throws {
        let v1 = fakeBinary(marker: "v1")
        let rel1 = ClaudeAgentRelease(version: "2.1.1", platform: "darwin-arm64", binaryURL: URL(string: "https://example.test/claude")!, checksum: sha(v1), size: Int64(v1.count))
        try await ClaudeAgent.install(release: rel1, spawner: spawner, fetcher: StubClaudeFetcher(routes: ["claude": v1]))

        let v2 = fakeBinary(marker: "v2")
        let rel2 = ClaudeAgentRelease(version: "2.1.2", platform: "darwin-arm64", binaryURL: URL(string: "https://example.test/claude")!, checksum: String(repeating: "0", count: 64), size: Int64(v2.count))
        do {
            try await ClaudeAgent.install(release: rel2, spawner: spawner, fetcher: StubClaudeFetcher(routes: ["claude": v2]))
            XCTFail("expected checksumMismatch")
        } catch {}

        XCTAssertTrue(ClaudeAgent.isInstalled)
        XCTAssertEqual(ClaudeAgent.installedVersion, "2.1.1")
        XCTAssertEqual(try Data(contentsOf: ClaudeAgent.executable), v1)
    }

    func testUpdateReplacesWorkingBuildCleanly() async throws {
        let v1 = fakeBinary(marker: "v1")
        let rel1 = ClaudeAgentRelease(version: "2.1.1", platform: "darwin-arm64", binaryURL: URL(string: "https://example.test/claude")!, checksum: sha(v1), size: Int64(v1.count))
        try await ClaudeAgent.install(release: rel1, spawner: spawner, fetcher: StubClaudeFetcher(routes: ["claude": v1]))

        let v2 = fakeBinary(marker: "v2")
        let rel2 = ClaudeAgentRelease(version: "2.1.2", platform: "darwin-arm64", binaryURL: URL(string: "https://example.test/claude")!, checksum: sha(v2), size: Int64(v2.count))
        try await ClaudeAgent.install(release: rel2, spawner: spawner, fetcher: StubClaudeFetcher(routes: ["claude": v2]))

        XCTAssertEqual(ClaudeAgent.installedVersion, "2.1.2")
        XCTAssertEqual(try Data(contentsOf: ClaudeAgent.executable), v2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ClaudeAgent.directory.appendingPathComponent("\(ClaudeAgent.executableName).previous").path))
    }

    func testUpdateCheckDueRespectsDailyInterval() throws {
        XCTAssertTrue(ClaudeAgent.updateCheckDue(now: Date(timeIntervalSince1970: 100_000)))
        try FileManager.default.createDirectory(at: ClaudeAgent.directory, withIntermediateDirectories: true)
        try Data("100000".utf8).write(to: ClaudeAgent.checkedFile)
        XCTAssertFalse(ClaudeAgent.updateCheckDue(now: Date(timeIntervalSince1970: 100_000 + 3600)))
        XCTAssertTrue(ClaudeAgent.updateCheckDue(now: Date(timeIntervalSince1970: 100_000 + ClaudeAgent.updateInterval)))
    }

    // MARK: Executable Precedence

    /// Windows paths ignore case, and PATHEXT lists `.EXE` in capitals, so the lookup may return `claude.EXE`.
    private func foldCase(_ path: String?) -> String? {
        #if os(Windows)
        return path?.lowercased()
        #else
        return path
        #endif
    }

    func testExecutablePrecedencePrefersConfiguredThenPathThenManaged() throws {
        let managed = ClaudeAgent.executable
        try FileManager.default.createDirectory(at: ClaudeAgent.directory, withIntermediateDirectories: true)
        try fakeBinary(marker: "managed").write(to: managed)
        #if !os(Windows)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: managed.path)
        #endif

        let pathDir = dir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: pathDir, withIntermediateDirectories: true)
        let onPath = pathDir.appendingPathComponent(ClaudeAgent.executableName)
        try fakeBinary(marker: "path").write(to: onPath)
        #if !os(Windows)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: onPath.path)
        #endif

        #if os(Windows)
        // Windows runs a program by its extension, so a configured program needs one.
        let custom = dir.appendingPathComponent("custom-claude.exe")
        #else
        let custom = dir.appendingPathComponent("custom-claude")
        #endif
        try fakeBinary(marker: "custom").write(to: custom)
        #if !os(Windows)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: custom.path)
        #endif

        // Managed binary is found when PATH has no claude.
        XCTAssertEqual(foldCase(ClaudeAgent.resolvedExecutable(programs: [:], path: "/nonexistent")?.path), foldCase(managed.path))
        // PATH claude wins over managed binary.
        XCTAssertEqual(foldCase(ClaudeAgent.resolvedExecutable(programs: [:], path: pathDir.path)?.path), foldCase(onPath.path))
        // Explicit agentPrograms entry wins over both.
        XCTAssertEqual(foldCase(ClaudeAgent.resolvedExecutable(programs: ["claude": custom.path], path: pathDir.path)?.path), foldCase(custom.path))
        // Invalid explicit agentPrograms never falls back to managed or PATH.
        XCTAssertNil(ClaudeAgent.resolvedExecutable(programs: ["claude": "/does/not/exist"], path: pathDir.path))
    }

    // MARK: Auth status JSON parsing & CLI execution

    func testParsesAuthStatusVariants() {
        let signedOut = Data(#"{"loggedIn":false,"authMethod":"none","apiProvider":"firstParty"}"#.utf8)
        XCTAssertEqual(ClaudeAuthStatus.parse(jsonData: signedOut), .signedOut)
        XCTAssertFalse(ClaudeAuthStatus.parse(jsonData: signedOut).isSignedIn)

        let pro = Data(#"{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","subscriptionType":"pro","email":"alex@example.com"}"#.utf8)
        XCTAssertEqual(ClaudeAuthStatus.parse(jsonData: pro), .subscription(label: "Claude Pro", email: "alex@example.com"))
        XCTAssertEqual(ClaudeAuthStatus.parse(jsonData: pro).displaySummary, "Claude Pro (alex@example.com)")

        let ultra = Data(#"{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","subscriptionType":"max","planTier":"max_20x","email":"alex@example.com"}"#.utf8)
        XCTAssertEqual(ClaudeAuthStatus.parse(jsonData: ultra), .subscription(label: "Claude Ultra", email: "alex@example.com"))

        let oauthOnly = Data(#"{"loggedIn":true,"authMethod":"oauth_token","apiProvider":"firstParty"}"#.utf8)
        XCTAssertEqual(ClaudeAuthStatus.parse(jsonData: oauthOnly), .subscription(label: "Claude subscription", email: nil))

        let apiKey = Data(#"{"loggedIn":false,"apiProvider":"firstParty","apiKeySource":"ANTHROPIC_API_KEY"}"#.utf8)
        XCTAssertEqual(ClaudeAuthStatus.parse(jsonData: apiKey), .apiKey(detail: "ANTHROPIC_API_KEY"))
        XCTAssertTrue(ClaudeAuthStatus.parse(jsonData: apiKey).isSignedIn)

        let bedrock = Data(#"{"loggedIn":false,"apiProvider":"bedrock"}"#.utf8)
        XCTAssertEqual(ClaudeAuthStatus.parse(jsonData: bedrock), .external(label: "AWS Bedrock"))

        let garbage = Data("not json".utf8)
        XCTAssertEqual(ClaudeAuthStatus.parse(jsonData: garbage), .unknown)
    }

    func testClaudeAuthStatusAndSignInRunAgainstStubCLI() async throws {
        #if os(Windows)
        throw XCTSkip("drives a #!/bin/sh stub as the claude CLI, which Windows cannot run")
        #endif
        let marker = dir.appendingPathComponent("signed-in")
        let cli = dir.appendingPathComponent("fake-claude")
        let script = """
        #!/bin/sh
        if [ "$1" = "auth" ] && [ "$2" = "status" ]; then
          if [ -f "\(marker.path)" ]; then
            echo '{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","subscriptionType":"max","email":"sam@example.com"}'
          else
            echo '{"loggedIn":false,"authMethod":"none","apiProvider":"firstParty"}'
          fi
          exit 0
        fi
        if [ "$1" = "auth" ] && [ "$2" = "login" ] && [ "$3" = "--claudeai" ]; then
          touch "\(marker.path)"
          exit 0
        fi
        if [ "$1" = "auth" ] && [ "$2" = "logout" ]; then
          rm -f "\(marker.path)"
          exit 0
        fi
        exit 1
        """
        try script.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)

        let before = await ClaudeAuth.status(executable: cli, spawner: spawner)
        XCTAssertEqual(before, .signedOut)

        let afterSignIn = try await ClaudeAuth.signIn(executable: cli, spawner: spawner)
        XCTAssertEqual(afterSignIn, .subscription(label: "Claude Max", email: "sam@example.com"))

        try await ClaudeAuth.signOut(executable: cli, spawner: spawner)
        let afterSignOut = await ClaudeAuth.status(executable: cli, spawner: spawner)
        XCTAssertEqual(afterSignOut, .signedOut)
    }

    func testClaudeAuthSignInThrowsWhenPostLoginStatusReportsSignedOut() async throws {
        #if os(Windows)
        throw XCTSkip("drives a #!/bin/sh stub as the claude CLI, which Windows cannot run")
        #endif
        let cli = dir.appendingPathComponent("fake-claude-still-out")
        let script = """
        #!/bin/sh
        if [ "$1" = "auth" ] && [ "$2" = "status" ]; then
          echo '{"loggedIn":false,"authMethod":"none","apiProvider":"firstParty"}'
          exit 0
        fi
        if [ "$1" = "auth" ] && [ "$2" = "login" ]; then
          exit 0
        fi
        exit 1
        """
        try script.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)

        do {
            _ = try await ClaudeAuth.signIn(executable: cli, spawner: spawner)
            XCTFail("expected signIn to throw when post-login status explicitly reports signedOut")
        } catch let error as ClaudeAgentError {
            if case .signInFailed = error { return }
            XCTFail("expected signInFailed, got \(error)")
        }
    }

    func testStripANSIRemovesEscapeCodes() {
        XCTAssertEqual(ClaudeAuth.stripANSI("\u{001B}[31mLogin failed\u{001B}[0m"), "Login failed")
    }
}
