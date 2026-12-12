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

    /// The user's `node` if it is new enough, else a Bun downloaded earlier, else nil.
    package static func resolve(adapter: String, path: String = LoginShell.path, bun: URL = BunRuntime.executable,
                        spawner: ProcessSpawner, versionTimeout: TimeInterval = 5) -> ACPRuntime? {
        if let node = LoginShell.find("node", path: path), let major = major(of: node, spawner: spawner, timeout: versionTimeout), major >= minimumNodeMajor(adapter: adapter) {
            return ACPRuntime(kind: .node, executable: node)
        }
        if FileManager.default.isExecutableFile(atPath: bun.path) { return ACPRuntime(kind: .bun, executable: bun) }
        return nil
    }

    /// Why no Node was used, for the person who sees the Bun offer. It does not start Node: it only looks for it on `path`.
    package static func nodeReport(adapter: String, path: String = LoginShell.path, machine: String) -> String {
        let need = "Node \(minimumNodeMajor(adapter: adapter)) or newer"
        guard let node = LoginShell.find("node", path: path) else { return "No \(need) was found: there is no node on \(machine)'s PATH." }
        return "No \(need) was found: the node at \(node.path) is older or did not answer `node --version`."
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
    package static var executableName: String {
        #if os(Windows)
        return "bun.exe"
        #else
        return "bun"
        #endif
    }

    package static var assetName: String {
        #if os(Windows)
        return "bun-windows-x64.zip"
        #elseif arch(arm64)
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
        let shasums = String(decoding: try await fetch(releaseURL("SHASUMS256.txt")), as: UTF8.self)
        guard let expected = expectedChecksum(in: shasums, file: asset) else { throw Failure.checksumMissing(asset) }
        let archive = try await fetch(releaseURL(asset))
        guard sha256(archive) == expected else { throw Failure.checksumMismatch }
        try unpack(archive, asset: asset, into: directory, spawner: spawner)
    }

    private static func unpack(_ archive: Data, asset: String, into directory: URL, spawner: ProcessSpawner) throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("ironpet-bun-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let zip = work.appendingPathComponent(asset)
        try archive.write(to: zip)
        let unpacked = work.appendingPathComponent("out")
        #if canImport(Darwin)
        try run("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path], spawner: spawner)
        #elseif os(Windows)
        // Windows 10 and later ship bsdtar as tar.exe, which also unpacks zip files.
        try fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
        try run("tar.exe", ["-xf", zip.path, "-C", unpacked.path], spawner: spawner)
        #else
        try run("/usr/bin/unzip", ["-q", zip.path, "-d", unpacked.path], spawner: spawner)
        #endif
        let folder = asset.replacingOccurrences(of: ".zip", with: "")
        let bun = unpacked.appendingPathComponent(folder).appendingPathComponent(executableName)
        guard fm.isExecutableFile(atPath: bun.path) else { throw Failure.unpackFailed("the archive has no bun executable") }
        // The checksum has passed, so the download is the release Oven published. Clear the quarantine flag.
        #if canImport(Darwin)
        _ = try? run("/usr/bin/xattr", ["-d", "com.apple.quarantine", bun.path], spawner: spawner)
        #endif
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent(executableName)
        try? fm.removeItem(at: target)
        try fm.moveItem(at: bun, to: target)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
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
