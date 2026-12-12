#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import IronPetCore
@testable import IronPetKit

#if canImport(Darwin)
/// Serves canned answers for `URLSession`, so the real fetcher runs against a fake release server.
private final class FakeReleaseServer: URLProtocol {
    nonisolated(unsafe) static var routes: [String: Data] = [:] // Set before a test starts its requests, read on the loading thread.
    nonisolated(unsafe) static var failure: URLError?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        if let failure = Self.failure { return client?.urlProtocol(self, didFailWithError: failure) ?? () }
        guard let url = request.url, let body = Self.routes[url.path] else {
            let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            return client?.urlProtocolDidFinishLoading(self) ?? ()
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Length": "\(body.count)"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}
#endif

/// Answers from memory and counts what it served.
private struct StubFetcher: ReleaseFetcher {
    var files: [String: Data] = [:]
    var failure: Error?

    func data(from url: URL) async throws -> Data {
        if let failure { throw failure }
        guard let data = files[url.lastPathComponent] else { throw BuiltinAgentError.server("HTTP 404") }
        return data
    }

    func file(from url: URL, progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> URL {
        let data = try await self.data(from: url)
        progress(Int64(data.count) / 2, Int64(data.count))
        progress(Int64(data.count), Int64(data.count))
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("stub-\(UUID().uuidString)")
        try data.write(to: out)
        return out
    }
}

final class BuiltinAgentTests: XCTestCase {
    private var dir: URL!
    private let spawner = POSIXProcessSpawner()

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("builtin-agent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        BuiltinAgent.directoryOverride = dir.appendingPathComponent("agent")
    }

    override func tearDown() {
        BuiltinAgent.directoryOverride = nil
        #if canImport(Darwin)
        FakeReleaseServer.routes = [:]
        FakeReleaseServer.failure = nil
        #endif
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Fixtures

    /// A tarball shaped like Pi's release: a `pi` folder holding an executable `pi`.
    private func archive(marker: String = "v1") throws -> Data {
        let src = dir.appendingPathComponent("src-\(marker)")
        try FileManager.default.createDirectory(at: src.appendingPathComponent("pi"), withIntermediateDirectories: true)
        let program = src.appendingPathComponent("pi/pi")
        try "#!/bin/sh\necho \(marker)\n".write(to: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        let tar = dir.appendingPathComponent("\(marker).tar.gz")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = ["-czf", tar.path, "-C", src.path, "pi"]
        try process.run()
        process.waitUntilExit()
        return try Data(contentsOf: tar)
    }

    private func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    private let asset = "pi-darwin-test.tar.gz"

    private func release(tag: String = "v1.0.0", size: Int64? = 48_000_000) -> BuiltinAgentRelease {
        BuiltinAgentRelease(tag: tag, assetName: asset, assetURL: URL(string: "https://example.test/dl/\(asset)")!, assetSize: size,
                            checksumsURL: URL(string: "https://example.test/dl/SHA256SUMS")!)
    }

    private func fetcher(archive: Data, sums: String? = nil) -> StubFetcher {
        StubFetcher(files: [asset: archive, "SHA256SUMS": Data((sums ?? "\(sha(archive))  \(asset)\n").utf8)])
    }

    // MARK: S1 and S2: download, checksum

    func testInstallUnpacksAndRecordsTheVersion() async throws {

        #if os(Windows)

        throw XCTSkip("unpacks archives with /usr/bin/ditto and starts shell scripts, which Windows does not have")

        #endif
        let data = try archive()
        let progress = ProgressLog()
        try await BuiltinAgent.install(release: release(), spawner: spawner, fetcher: fetcher(archive: data)) { done, total in progress.add(done, total) }
        XCTAssertTrue(BuiltinAgent.isInstalled)
        XCTAssertEqual(BuiltinAgent.installedVersion, "v1.0.0")
        XCTAssertEqual(progress.last?.0, Int64(data.count), "progress reaches the full size")
    }

    func testTamperedDownloadIsRefusedAndNothingIsInstalled() async throws {

        #if os(Windows)

        throw XCTSkip("unpacks archives with /usr/bin/ditto and starts shell scripts, which Windows does not have")

        #endif
        let good = try archive()
        var bad = good
        bad.append(Data("tampered".utf8))
        let tampered = StubFetcher(files: [asset: bad, "SHA256SUMS": Data("\(sha(good))  \(asset)\n".utf8)])
        do {
            try await BuiltinAgent.install(release: release(), spawner: spawner, fetcher: tampered)
            XCTFail("a download that fails its checksum must not install")
        } catch let error as BuiltinAgentError {
            XCTAssertEqual(error, .checksumMismatch)
            XCTAssertTrue(error.localizedDescription.contains("refused"))
        }
        XCTAssertFalse(BuiltinAgent.isInstalled)
        XCTAssertNil(BuiltinAgent.installedVersion)
    }

    func testTamperedUpdateKeepsTheWorkingBuild() async throws {

        #if os(Windows)

        throw XCTSkip("unpacks archives with /usr/bin/ditto and starts shell scripts, which Windows does not have")

        #endif
        let v1 = try archive(marker: "v1")
        try await BuiltinAgent.install(release: release(tag: "v1"), spawner: spawner, fetcher: fetcher(archive: v1))
        let v2 = try archive(marker: "v2")
        let tampered = StubFetcher(files: [asset: v2, "SHA256SUMS": Data("\(String(repeating: "0", count: 64))  \(asset)\n".utf8)])
        do { try await BuiltinAgent.install(release: release(tag: "v2"), spawner: spawner, fetcher: tampered) } catch {}
        XCTAssertEqual(BuiltinAgent.installedVersion, "v1")
        XCTAssertTrue(BuiltinAgent.isInstalled)
    }

    func testMissingChecksumLineIsRefused() async throws {

        #if os(Windows)

        throw XCTSkip("unpacks archives with /usr/bin/ditto and starts shell scripts, which Windows does not have")

        #endif
        let data = try archive()
        do {
            try await BuiltinAgent.install(release: release(), spawner: spawner, fetcher: fetcher(archive: data, sums: "abc  other-file.tar.gz\n"))
            XCTFail("no published checksum for the asset")
        } catch let error as BuiltinAgentError {
            XCTAssertEqual(error, .checksumMissing(asset))
        }
        XCTAssertFalse(BuiltinAgent.isInstalled)
    }

    func testUpdateReplacesTheBuild() async throws {

        #if os(Windows)

        throw XCTSkip("unpacks archives with /usr/bin/ditto and starts shell scripts, which Windows does not have")

        #endif
        try await BuiltinAgent.install(release: release(tag: "v1"), spawner: spawner, fetcher: fetcher(archive: try archive(marker: "v1")))
        try await BuiltinAgent.install(release: release(tag: "v2"), spawner: spawner, fetcher: fetcher(archive: try archive(marker: "v2")))
        XCTAssertEqual(BuiltinAgent.installedVersion, "v2")
        XCTAssertFalse(FileManager.default.fileExists(atPath: BuiltinAgent.directory.appendingPathComponent("pi.previous").path))
    }

    #if canImport(Darwin)
    // MARK: Release lookup through the real URLSession fetcher

    private func serverFetcher() -> URLSessionFetcher {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeReleaseServer.self]
        return URLSessionFetcher(configuration: configuration)
    }

    func testLatestReleaseReadsTheAssetAndItsSize() async throws {
        let json = """
        {"tag_name":"v9.9.9","assets":[
          {"name":"pi-darwin-test.tar.gz","size":48159938,"browser_download_url":"https://example.test/dl/pi-darwin-test.tar.gz"},
          {"name":"SHA256SUMS","size":822,"browser_download_url":"https://example.test/dl/SHA256SUMS"}]}
        """
        FakeReleaseServer.routes["/releases/latest"] = Data(json.utf8)
        let found = try await BuiltinAgent.latestRelease(api: URL(string: "https://example.test/releases/latest")!, asset: asset, fetcher: serverFetcher())
        XCTAssertEqual(found.tag, "v9.9.9")
        XCTAssertEqual(found.assetSize, 48_159_938)
        XCTAssertEqual(found.checksumsURL.lastPathComponent, "SHA256SUMS")
    }

    func testFullDownloadFromTheFakeServerInstalls() async throws {
        let data = try archive()
        FakeReleaseServer.routes["/dl/\(asset)"] = data
        FakeReleaseServer.routes["/dl/SHA256SUMS"] = Data("\(sha(data))  \(asset)\n".utf8)
        let progress = ProgressLog()
        try await BuiltinAgent.install(release: release(), spawner: spawner, fetcher: serverFetcher()) { done, total in progress.add(done, total) }
        XCTAssertTrue(BuiltinAgent.isInstalled)
        XCTAssertNotNil(progress.last, "the real fetcher reports progress")
    }

    func testServerErrorIsReported() async throws {
        do {
            _ = try await BuiltinAgent.latestRelease(api: URL(string: "https://example.test/nothing")!, asset: asset, fetcher: serverFetcher())
            XCTFail("a 404 must throw")
        } catch let error as BuiltinAgentError {
            guard case .server(let why) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(why.contains("404"))
        }
    }

    // MARK: S6: no network

    @MainActor
    func testNoNetworkSaysWhyAndOffersARetry() async throws {
        FakeReleaseServer.failure = URLError(.notConnectedToInternet)
        let setup = BuiltinAgentSetup(fetcher: serverFetcher(), releaseAPI: URL(string: "https://example.test/releases/latest")!, asset: asset,
                                      runtimeNeeded: { _ in false }, runtimeDirectory: dir.appendingPathComponent("runtime"))
        setup.spawner = spawner
        let ok = await setup.install()
        XCTAssertFalse(ok)
        guard case .failed(let message) = setup.state else { return XCTFail("expected a failure") }
        XCTAssertTrue(message.contains("network connection"), message)
        XCTAssertTrue(message.contains("try again"), message)
        XCTAssertTrue(message.contains("pick another agent"), message)
        XCTAssertFalse(BuiltinAgent.isInstalled)

        // The retry works once the network is back.
        FakeReleaseServer.failure = nil
        let data = try archive()
        let json = """
        {"tag_name":"v3","assets":[{"name":"\(asset)","size":\(data.count),"browser_download_url":"https://example.test/dl/\(asset)"},
        {"name":"SHA256SUMS","size":10,"browser_download_url":"https://example.test/dl/SHA256SUMS"}]}
        """
        FakeReleaseServer.routes["/releases/latest"] = Data(json.utf8)
        FakeReleaseServer.routes["/dl/\(asset)"] = data
        FakeReleaseServer.routes["/dl/SHA256SUMS"] = Data("\(sha(data))  \(asset)\n".utf8)
        let retried = await setup.install()
        XCTAssertTrue(retried, "\(setup.state)")
        guard case .ready(let version) = setup.state else { return XCTFail("expected ready") }
        XCTAssertEqual(version, "v3")
    }

    @MainActor
    func testChecksumFailureShowsOnTheSetupState() async throws {
        let good = try archive()
        var bad = good
        bad.append(0)
        FakeReleaseServer.routes["/releases/latest"] = Data("""
        {"tag_name":"v4","assets":[{"name":"\(asset)","size":1,"browser_download_url":"https://example.test/dl/\(asset)"},
        {"name":"SHA256SUMS","size":10,"browser_download_url":"https://example.test/dl/SHA256SUMS"}]}
        """.utf8)
        FakeReleaseServer.routes["/dl/\(asset)"] = bad
        FakeReleaseServer.routes["/dl/SHA256SUMS"] = Data("\(sha(good))  \(asset)\n".utf8)
        let setup = BuiltinAgentSetup(fetcher: serverFetcher(), releaseAPI: URL(string: "https://example.test/releases/latest")!, asset: asset,
                                      runtimeNeeded: { _ in false }, runtimeDirectory: dir.appendingPathComponent("runtime"))
        setup.spawner = spawner
        _ = await setup.install()
        guard case .failed(let message) = setup.state else { return XCTFail("expected a failure") }
        XCTAssertTrue(message.contains("checksum"), message)
        XCTAssertFalse(BuiltinAgent.isInstalled)
    }

    @MainActor
    func testSizeIsShownBeforeTheDownload() async throws {
        let setup = BuiltinAgentSetup(fetcher: serverFetcher(), releaseAPI: URL(string: "https://example.test/releases/latest")!, asset: asset,
                                      runtimeNeeded: { _ in true }, runtimeDirectory: dir.appendingPathComponent("runtime"))
        FakeReleaseServer.routes["/releases/latest"] = Data("""
        {"tag_name":"v5","assets":[{"name":"\(asset)","size":48159938,"browser_download_url":"https://example.test/dl/\(asset)"},
        {"name":"SHA256SUMS","size":10,"browser_download_url":"https://example.test/dl/SHA256SUMS"}]}
        """.utf8)
        await setup.loadOffer()
        let offer = setup.offer
        XCTAssertEqual(offer?.totalBytes, 48_159_938 + BuiltinAgent.runtimeSizeBytes)
        XCTAssertEqual(offer?.sizeDescription, "about 90 MB")
        XCTAssertEqual(BuiltinAgent.sizeDescription(10_000_000), "10 MB")
    }

    #if canImport(Darwin)
    @MainActor
    func testOfflineLookupLeavesAnInstalledAgentReady() async throws {
        let program = BuiltinAgent.executable
        try FileManager.default.createDirectory(at: program.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        FakeReleaseServer.routes = [:]
        let setup = BuiltinAgentSetup(fetcher: serverFetcher(), releaseAPI: URL(string: "https://example.test/releases/latest")!, asset: asset,
                                      runtimeNeeded: { _ in false }, runtimeDirectory: dir.appendingPathComponent("runtime"))
        await setup.loadOffer()
        XCTAssertTrue(setup.isReady)
        XCTAssertNil(setup.offer)
    }
    #endif
    #endif

    // MARK: S3 and S5: key and separation

    func testKeyLivesInTheSecretStoreOnly() throws {
        let keys = BuiltinAgentKeys(store: InMemorySecretStore())
        XCTAssertFalse(keys.isSet(.anthropic))
        XCTAssertTrue(keys.save("  sk-ant-secret-123 ", for: .anthropic))
        XCTAssertEqual(keys.load(.anthropic), "sk-ant-secret-123")
        XCTAssertNil(keys.load(.openai), "each provider has its own key")
        keys.delete(.anthropic)
        XCTAssertNil(keys.load(.anthropic))
    }

    func testNoFileHoldsTheKey() throws {
        let keys = BuiltinAgentKeys(store: InMemorySecretStore())
        let secret = "sk-ant-never-in-a-file-9f3a"
        keys.save(secret, for: .anthropic)
        let folder = try BuiltinAgent.prepareConfig(provider: .anthropic, servers: [["name": "ironpet", "command": "/Applications/IronPet.app/Contents/MacOS/IronPet", "args": ["mcp"]]])
        let env = try BuiltinAgent.environment(provider: .anthropic, keys: keys, configDirectory: folder)
        XCTAssertEqual(env["ANTHROPIC_API_KEY"], secret, "the key reaches the agent through its environment")
        let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)!
        var scanned = 0
        for case let url as URL in enumerator where !url.hasDirectoryPath {
            scanned += 1
            XCTAssertFalse(String(decoding: (try? Data(contentsOf: url)) ?? Data(), as: UTF8.self).contains(secret), "\(url.lastPathComponent) holds the key")
        }
        XCTAssertGreaterThan(scanned, 0)
    }

    func testMissingKeyNamesTheProvider() {
        XCTAssertThrowsError(try BuiltinAgent.environment(provider: .openrouter, keys: BuiltinAgentKeys(store: InMemorySecretStore()), configDirectory: dir)) { error in
            XCTAssertEqual(error as? BuiltinAgentError, .keyMissing(.openrouter))
            XCTAssertTrue(error.localizedDescription.contains("OpenRouter"))
        }
    }

    func testEachProviderUsesItsOwnVariable() throws {
        let keys = BuiltinAgentKeys(store: InMemorySecretStore())
        for provider in BuiltinAgentProvider.allCases {
            keys.save("k-\(provider.rawValue)", for: provider)
            let env = try BuiltinAgent.environment(provider: provider, keys: keys, configDirectory: dir)
            XCTAssertEqual(env[provider.environmentVariable], "k-\(provider.rawValue)")
            XCTAssertEqual(env.keys.filter { $0.hasSuffix("_API_KEY") }.count, 1, "only the chosen provider's key is passed")
        }
    }

    func testSettingsAndSessionsAreApartFromAUserInstalledPi() throws {
        // The user's Pi keeps everything under ~/.pi (settings and auth in ~/.pi/agent, sessions in ~/.pi/agent/sessions).
        let userPi = Paths.home.appendingPathComponent(".pi").standardizedFileURL.path
        BuiltinAgent.directoryOverride = nil
        let keys = BuiltinAgentKeys(store: InMemorySecretStore())
        keys.save("k", for: .anthropic)
        let env = try BuiltinAgent.environment(provider: .anthropic, keys: keys, configDirectory: BuiltinAgent.configDirectory)
        for name in ["PI_CODING_AGENT_DIR", "PI_CODING_AGENT_SESSION_DIR"] {
            let path = try XCTUnwrap(env[name])
            XCTAssertFalse(path.hasPrefix(userPi), "\(name) = \(path) is inside \(userPi)")
            XCTAssertTrue(path.hasPrefix(Paths.root.standardizedFileURL.path), "\(name) = \(path) is outside ironpet's folder")
        }
        XCTAssertNotEqual(env["PI_CODING_AGENT_DIR"], env["PI_CODING_AGENT_SESSION_DIR"])
        XCTAssertFalse(BuiltinAgent.executable.path.hasPrefix(userPi))
    }

    func testBuildingTheConfigNeverTouchesTheUsersPi() throws {
        let home = dir.appendingPathComponent("home/.pi/agent")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try "{\"defaultProvider\":\"openai\"}".write(to: home.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
        let before = try Data(contentsOf: home.appendingPathComponent("settings.json"))
        _ = try BuiltinAgent.prepareConfig(provider: .anthropic, servers: [], root: dir.appendingPathComponent("agent"))
        XCTAssertEqual(try Data(contentsOf: home.appendingPathComponent("settings.json")), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path), ["settings.json"])
    }

    func testIronPetsToolsReachPiThroughMCPJSON() throws {
        let servers: [[String: Any]] = [["name": "ironpet", "command": "/x/IronPet", "args": ["mcp"], "env": [["name": "IRONPET_ROOT", "value": "/tmp/r"]]]]
        let folder = try BuiltinAgent.prepareConfig(provider: .openai, servers: servers)
        XCTAssertEqual(folder.lastPathComponent, "config", "a plain chat uses the shared folder")
        let file = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("mcp.json"))) as? [String: Any]
        let entry = (file?["mcpServers"] as? [String: Any])?["ironpet"] as? [String: Any]
        XCTAssertEqual(entry?["command"] as? String, "/x/IronPet")
        XCTAssertEqual(entry?["args"] as? [String], ["mcp"])
        XCTAssertEqual((entry?["env"] as? [String: String])?["IRONPET_ROOT"], "/tmp/r")
        let settings = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("settings.json"))) as? [String: String]
        XCTAssertEqual(settings?["defaultProvider"], "openai")
    }

    func testAnAutomationRunGetsItsOwnConfigFolder() throws {
        let plain: [[String: Any]] = [["name": "ironpet", "command": "/x/IronPet", "args": ["mcp"], "env": []]]
        let automation: [[String: Any]] = [["name": "ironpet", "command": "/x/IronPet", "args": ["mcp"], "env": [["name": MCPEndpoint.callerVariable, "value": "automation:7"]]]]
        let a = try BuiltinAgent.prepareConfig(provider: .anthropic, servers: plain)
        let b = try BuiltinAgent.prepareConfig(provider: .anthropic, servers: automation)
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(b.path, try BuiltinAgent.prepareConfig(provider: .anthropic, servers: automation).path, "the same caller reuses its folder")
    }

    // MARK: Launch and catalog

    func testBuiltInAgentIsInTheCatalogLast() {
        XCTAssertEqual(AgentCatalog.all.last?.id, BuiltinAgent.id)
        XCTAssertEqual(AgentCatalog.agent(id: BuiltinAgent.id)?.builtin, true)
        XCTAssertEqual(Set(AgentCatalog.all.map(\.id)).count, AgentCatalog.all.count)
    }

    func testLaunchBeforeTheDownloadOffersIt() {
        XCTAssertThrowsError(try ACPBackend.launch(for: BuiltinAgent.agent, spawner: spawner, programs: [:])) { error in
            guard case ACPLaunchError.runtimeMissing = error else { return XCTFail("\(error)") }
        }
    }

    func testLaunchWithoutAKeyAsksForOne() async throws {

        #if os(Windows)

        throw XCTSkip("unpacks archives with /usr/bin/ditto and starts shell scripts, which Windows does not have")

        #endif
        try await BuiltinAgent.install(release: release(), spawner: spawner, fetcher: fetcher(archive: try archive()))
        XCTAssertThrowsError(try ACPBackend.launch(for: BuiltinAgent.agent, spawner: spawner, programs: [:], keys: BuiltinAgentKeys(store: InMemorySecretStore()))) { error in
            XCTAssertEqual(error as? BuiltinAgentError, .keyMissing(.anthropic))
        }
    }

    func testAgentProgramsSettingDoesNotRedirectTheBuiltInAgent() async throws {

        #if os(Windows)

        throw XCTSkip("unpacks archives with /usr/bin/ditto and starts shell scripts, which Windows does not have")

        #endif
        try await BuiltinAgent.install(release: release(), spawner: spawner, fetcher: fetcher(archive: try archive()))
        XCTAssertEqual(BuiltinAgent.agent.executable(programs: ["builtin": "/usr/bin/true"])?.path, BuiltinAgent.executable.path)
    }

    func testProviderChoiceFallsBackToAnthropic() {
        XCTAssertEqual(BuiltinAgentProvider.resolve("openai"), .openai)
        XCTAssertEqual(BuiltinAgentProvider.resolve("nonsense"), .anthropic)
        XCTAssertEqual(BuiltinAgentProvider.resolve(nil), .anthropic)
    }

    func testUpdateCheckRunsOncePerDay() throws {
        let folder = dir.appendingPathComponent("agent")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let now = Date()
        XCTAssertTrue(BuiltinAgent.updateCheckDue(now: now, directory: folder))
        try Data(String(Int(now.timeIntervalSince1970)).utf8).write(to: folder.appendingPathComponent("checked"))
        XCTAssertFalse(BuiltinAgent.updateCheckDue(now: now.addingTimeInterval(3600), directory: folder))
        XCTAssertTrue(BuiltinAgent.updateCheckDue(now: now.addingTimeInterval(25 * 3600), directory: folder))
        XCTAssertTrue(BuiltinAgent.isNewer(release(tag: "v2"), than: "v1"))
        XCTAssertFalse(BuiltinAgent.isNewer(release(tag: "v2"), than: "v2"))
    }
}

/// Collects progress callbacks, which arrive on another thread.
private final class ProgressLog: @unchecked Sendable { // `values` is touched only under `lock`.
    private let lock = NSLock()
    private var values: [(Int64, Int64?)] = []
    func add(_ done: Int64, _ total: Int64?) { lock.withLock { values.append((done, total)) } }
    var last: (Int64, Int64?)? { lock.withLock { values.last } }
}
