#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What runs the bundled adapter `.mjs` files: the user's Node, or a Bun that ironpet downloaded on request.
package struct ACPRuntime {
    package init(kind: Kind, executable: URL) {
        self.kind = kind
        self.executable = executable
    }

    package enum Kind: Equatable { case node, bun }
    package let kind: Kind
    package let executable: URL

    /// The adapters' `engines` field: the Claude adapter needs Node 22, pi-acp needs 20.
    package static func minimumNodeMajor(adapter: String) -> Int { adapter == "pi" ? 20 : 22 }

    package static func nodeMajor(fromVersionOutput output: String) -> Int? {
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("v") else { return nil }
        return Int(text.dropFirst().prefix { $0.isNumber })
    }

    /// The first `node` on the PATH that is new enough, else the runtime ironpet downloaded earlier, else nil. A node that is too old
    /// does not stop the search: the next one on the PATH may do.
    package static func resolve(adapter: String, path: String = LoginShell.path, downloaded: URL = DownloadedRuntime.executable,
                        downloadedKind: Kind = DownloadedRuntime.kind, spawner: ProcessSpawner, versionTimeout: TimeInterval = 5) -> ACPRuntime? {
        for node in LoginShell.findAll("node", path: path) {
            if let major = major(of: node, spawner: spawner, timeout: versionTimeout), major >= minimumNodeMajor(adapter: adapter) {
                return ACPRuntime(kind: .node, executable: node)
            }
        }
        if FileManager.default.isExecutableFile(atPath: downloaded.path) { return ACPRuntime(kind: downloadedKind, executable: downloaded) }
        return nil
    }

    /// Why no Node was used, for the person who sees the download offer. It does not start Node: it only looks on `path`.
    package static func nodeReport(adapter: String, path: String = LoginShell.path, machine: String) -> String {
        let need = "Node \(minimumNodeMajor(adapter: adapter)) or newer"
        let found = LoginShell.findAll("node", path: path)
        guard let first = found.first else { return "No \(need) was found: there is no node on \(machine)'s PATH." }
        if found.count == 1 { return "No \(need) was found: the node at \(first.path) is older or did not answer `node --version`." }
        return "No \(need) was found: the \(found.count) nodes on \(machine)'s PATH (the first is \(first.path)) are older or did not answer `node --version`."
    }

    /// Runs `node --version`. A node that does not answer within `timeout` is killed and counts as unusable.
    private static func major(of node: URL, spawner: ProcessSpawner, timeout: TimeInterval) -> Int? {
        guard let process = try? spawner.spawn(ProcessSpec(executable: node.path, arguments: ["--version"], error: .null, ownProcessGroup: true)) else { return nil }
        // The timer runs on its own thread, so a saturated dispatch pool cannot delay it.
        let finished = DispatchSemaphore(value: 0)
        let timer = Thread {
            if finished.wait(timeout: .now() + timeout) == .timedOut, process.isRunning {
                process.signalGroup(SIGKILL)
            }
        }
        timer.start()
        let data = process.output?.readDataToEndOfFile() ?? Data()
        process.waitUntilExit()
        finished.signal()
        return nodeMajor(fromVersionOutput: String(decoding: data, as: UTF8.self))
    }

    /// Where the bundled adapters live: `IronPet.app/Contents/Resources/acp`, an `acp` folder next to the executable (the Windows zip and
    /// any other build without an app bundle), or `sidecar/out` when run from a checkout. `IRONPET_ACP_DIR` comes first.
    package static func adapterFile(_ adapter: String, environment: [String: String] = ProcessInfo.processInfo.environment,
                                    resources: URL? = Bundle.main.resourceURL, executableFolder: URL? = Bundle.main.executableURL?.deletingLastPathComponent(),
                                    currentDirectory: String = FileManager.default.currentDirectoryPath) -> URL? {
        var candidates: [URL] = []
        if let override = environment["IRONPET_ACP_DIR"] { candidates.append(URL(fileURLWithPath: override)) }
        if let resources { candidates.append(resources.appendingPathComponent("acp")) }
        if let executableFolder { candidates.append(executableFolder.appendingPathComponent("acp")) }
        candidates.append(URL(fileURLWithPath: currentDirectory).appendingPathComponent("sidecar/out"))
        return candidates.map { $0.appendingPathComponent("\(adapter).mjs") }.first { FileManager.default.fileExists(atPath: $0.path) }
    }
}

/// Bun, downloaded once into `~/.ironpet/runtime` after the user allows it.
package enum BunRuntime {
    package static let version = "1.4.4"
    package static let sizeDescription = "about 40 MB"

    package enum Failure: LocalizedError {
        case checksumMissing(String)
        case checksumMismatch
        case unpackFailed(String)

        package var errorDescription: String? {
            switch self {
            case .checksumMissing(let file): return "The Bun release has no checksum for \(file), so ironpet did not use it."
            case .checksumMismatch: return "The Bun download did not match its published checksum, so ironpet did not use it."
            case .unpackFailed(let why): return "Could not unpack Bun: \(why)"
            }
        }
    }

    package static var directory: URL {
        if let override = ProcessInfo.processInfo.environment["IRONPET_RUNTIME_DIR"] { return URL(fileURLWithPath: override) }
        return Paths.root.appendingPathComponent("runtime")
    }

    package static var executable: URL { directory.appendingPathComponent(executableName) }

    /// The file name of the Bun executable inside the archive and in `directory`.
    package static var executableName: String { "bun" }

    package static var assetName: String {
        #if arch(arm64)
        return "bun-darwin-aarch64.zip"
        #else
        return "bun-darwin-x64.zip"
        #endif
    }

    package static func releaseURL(_ file: String) -> URL {
        URL(string: "https://github.com/oven-sh/bun/releases/download/bun-v\(version)/\(file)")!
    }

    /// `SHASUMS256.txt` lines look like `<64 hex digits>  <file>`.
    package static func expectedChecksum(in shasums: String, file: String) -> String? {
        for line in shasums.split(separator: "\n") {
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            if fields.count == 2, fields[1].trimmingCharacters(in: CharacterSet(charactersIn: "*")) == file { return String(fields[0]).lowercased() }
        }
        return nil
    }

    package static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Downloads Bun, checks it against the release's `SHASUMS256.txt`, then unpacks it. Nothing is written to `directory`
    /// unless the checksum matches.
    package static func install(spawner: ProcessSpawner, directory: URL = BunRuntime.directory, asset: String = BunRuntime.assetName,
                        fetch: (URL) async throws -> Data = { try await URLSession.shared.data(from: $0).0 }) async throws {
        do {
            try await RuntimeArchive.install(shasums: releaseURL("SHASUMS256.txt"), archive: releaseURL(asset), asset: asset,
                                             member: asset.replacingOccurrences(of: ".zip", with: "") + "/" + executableName,
                                             target: executableName, directory: directory, spawner: spawner, fetch: fetch)
        } catch let failure as RuntimeArchive.Failure {
            switch failure {
            case .checksumMissing(let file): throw Failure.checksumMissing(file)
            case .checksumMismatch: throw Failure.checksumMismatch
            case .unpackFailed(let why): throw Failure.unpackFailed(why)
            }
        }
    }
}

/// Node.js for Windows, downloaded once into the runtime folder after the user allows it. Only `node.exe` is kept.
package enum NodeRuntime {
    package static let version = "24.22.1"
    /// The zip is 37.7 MB and `node.exe` is 93.9 MB once unpacked, as measured for this version.
    package static let sizeDescription = "38 MB, 94 MB once unpacked"

    package enum Failure: LocalizedError {
        case checksumMissing(String)
        case checksumMismatch
        case unpackFailed(String)

        package var errorDescription: String? {
            switch self {
            case .checksumMissing(let file): return "The Node.js release has no checksum for \(file), so ironpet did not use it."
            case .checksumMismatch: return "The Node.js download did not match its published checksum, so ironpet did not use it."
            case .unpackFailed(let why): return "Could not unpack Node.js: \(why)"
            }
        }
    }

    package static var directory: URL { BunRuntime.directory }
    package static var executableName: String {
        #if os(Windows)
        return "node.exe"
        #else
        return "node"
        #endif
    }
    package static var executable: URL { directory.appendingPathComponent(executableName) }
    package static var assetName: String { "node-v\(version)-win-x64.zip" }

    package static func releaseURL(_ file: String) -> URL {
        URL(string: "https://nodejs.org/dist/v\(version)/\(file)")!
    }

    /// Downloads the zip, checks it against the release's `SHASUMS256.txt`, and unpacks `node.exe` only. Nothing is written to
    /// `directory` unless the checksum matches.
    package static func install(spawner: ProcessSpawner, directory: URL = NodeRuntime.directory, asset: String = NodeRuntime.assetName,
                        fetch: (URL) async throws -> Data = { try await URLSession.shared.data(from: $0).0 }) async throws {
        do {
            try await RuntimeArchive.install(shasums: releaseURL("SHASUMS256.txt"), archive: releaseURL(asset), asset: asset,
                                             member: asset.replacingOccurrences(of: ".zip", with: "") + "/node.exe",
                                             target: executableName, directory: directory, spawner: spawner, fetch: fetch,
                                             onlyMember: true)
        } catch let failure as RuntimeArchive.Failure {
            switch failure {
            case .checksumMissing(let file): throw Failure.checksumMissing(file)
            case .checksumMismatch: throw Failure.checksumMismatch
            case .unpackFailed(let why): throw Failure.unpackFailed(why)
            }
        }
    }
}

/// The runtime the chat offers to download when the machine has no Node new enough: Node.js on Windows, Bun on a Mac.
package enum DownloadedRuntime {
    package static var name: String {
        #if os(Windows)
        return "Node.js"
        #else
        return "Bun"
        #endif
    }

    package static var sizeDescription: String {
        #if os(Windows)
        return NodeRuntime.sizeDescription
        #else
        return BunRuntime.sizeDescription
        #endif
    }

    package static var kind: ACPRuntime.Kind {
        #if os(Windows)
        return .node
        #else
        return .bun
        #endif
    }

    package static var executable: URL {
        #if os(Windows)
        return NodeRuntime.executable
        #else
        return BunRuntime.executable
        #endif
    }

    package static var directory: URL { BunRuntime.directory }

    /// The zip the install fetches, and where it and its `SHASUMS256.txt` come from.
    package static var assetName: String {
        #if os(Windows)
        return NodeRuntime.assetName
        #else
        return BunRuntime.assetName
        #endif
    }

    package static func releaseURL(_ file: String) -> URL {
        #if os(Windows)
        return NodeRuntime.releaseURL(file)
        #else
        return BunRuntime.releaseURL(file)
        #endif
    }

    package static func install(spawner: ProcessSpawner) async throws {
        try await install(spawner: spawner, directory: directory)
    }

    /// Node.js on Windows and Bun elsewhere, into `directory`, fetching through `fetch`.
    package static func install(spawner: ProcessSpawner, directory: URL,
                                fetch: @escaping (URL) async throws -> Data = { try await URLSession.shared.data(from: $0).0 }) async throws {
        #if os(Windows)
        try await NodeRuntime.install(spawner: spawner, directory: directory, fetch: fetch)
        #else
        try await BunRuntime.install(spawner: spawner, directory: directory, fetch: fetch)
        #endif
    }
}

/// Download, verify and unpack one executable from a zip. The SHA-256 of the zip must match its line in the release's checksum list.
package enum RuntimeArchive {
    package enum Failure: Error {
        case checksumMissing(String)
        case checksumMismatch
        case unpackFailed(String)
    }

    /// `member` is the executable's path inside the zip. `onlyMember` unpacks just that file, which `tar.exe` can do on Windows.
    package static func install(shasums: URL, archive archiveURL: URL, asset: String, member: String, target targetName: String,
                                directory: URL, spawner: ProcessSpawner, fetch: (URL) async throws -> Data,
                                onlyMember: Bool = false) async throws {
        let list = String(decoding: try await fetch(shasums), as: UTF8.self)
        guard let expected = BunRuntime.expectedChecksum(in: list, file: asset) else { throw Failure.checksumMissing(asset) }
        let archive = try await fetch(archiveURL)
        guard BunRuntime.sha256(archive) == expected else { throw Failure.checksumMismatch }
        try unpack(archive, asset: asset, member: member, target: targetName, into: directory, spawner: spawner, onlyMember: onlyMember)
    }

    private static func unpack(_ archive: Data, asset: String, member: String, target targetName: String, into directory: URL,
                               spawner: ProcessSpawner, onlyMember: Bool) throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("ironpet-runtime-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let zip = work.appendingPathComponent(asset)
        try archive.write(to: zip)
        let unpacked = work.appendingPathComponent("out")
        #if canImport(Darwin)
        try run("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path], spawner: spawner)
        #elseif os(Windows)
        // Windows 10 and later ship bsdtar as tar.exe, which also unpacks zip files. It is taken from System32: a GNU tar earlier on
        // PATH (Git for Windows) reads "C:" in a path as a host name and fails.
        try fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
        let systemRoot = ProcessInfo.processInfo.environment["SystemRoot"] ?? "C:\\Windows"
        let system32Tar = systemRoot + "\\System32\\tar.exe"
        try run(fm.fileExists(atPath: system32Tar) ? system32Tar : "tar.exe", ["-xf", zip.path, "-C", unpacked.path] + (onlyMember ? [member] : []), spawner: spawner)
        #else
        try run("/usr/bin/unzip", ["-q", zip.path, "-d", unpacked.path], spawner: spawner)
        #endif
        let found = unpacked.appendingPathComponent(member)
        #if os(Windows)
        // Windows has no execute bit: any file that unpacked is runnable.
        let isRunnable = fm.fileExists(atPath: found.path)
        #else
        let isRunnable = fm.isExecutableFile(atPath: found.path)
        #endif
        guard isRunnable else { throw Failure.unpackFailed("the archive has no \(member)") }
        // The checksum has passed, so the download is the release its publisher made. Clear the quarantine flag.
        #if canImport(Darwin)
        _ = try? run("/usr/bin/xattr", ["-d", "com.apple.quarantine", found.path], spawner: spawner)
        #endif
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent(targetName)
        try? fm.removeItem(at: target)
        try fm.moveItem(at: found, to: target)
        #if os(Windows)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
        #else
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
        #endif
    }

    @discardableResult
    private static func run(_ tool: String, _ args: [String], spawner: ProcessSpawner) throws -> String {
        let process = try spawner.spawn(ProcessSpec(executable: tool, arguments: args, error: .mergedIntoOutput))
        let data = process.output?.readDataToEndOfFile() ?? Data()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else { throw Failure.unpackFailed(output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return output
    }
}
