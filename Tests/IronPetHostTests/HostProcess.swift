import Foundation
import XCTest

#if !os(Windows)
/// The built `IronPetHost` as a child process on a made-up data folder, for the tests that need a real process: the lock, the exit
/// codes, the port and a kill.
final class HostProcess {
    let root: URL
    let process = Process()
    private let out = Pipe(), err = Pipe()
    private var output = ""
    private let lock = NSLock()

    /// Next to the test bundle, where `swift build` puts the products.
    static func executable() throws -> URL {
        let folder = Bundle(for: HostProcess.self).bundleURL.deletingLastPathComponent()
        return try XCTUnwrap([folder, folder.appendingPathComponent("debug")].map { $0.appendingPathComponent("IronPetHost") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }, "build IronPetHost first")
    }

    static func stubFolder() throws -> URL {
        let folder = Bundle(for: HostProcess.self).bundleURL.deletingLastPathComponent()
        return folder
    }

    init(root: URL, arguments: [String], environment: [String: String] = [:]) throws {
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        process.executableURL = try Self.executable()
        process.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        env["IRONPET_ROOT"] = root.path
        env["IRONPET_BIND"] = "none"
        env.removeValue(forKey: "IRONPET_PORT")
        for (key, value) in environment { env[key] = value }
        process.environment = env
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        for pipe in [out, err] {
            pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                // At end of file the handler stops, or it would spin on empty reads.
                guard !data.isEmpty, let self else { handle.readabilityHandler = nil; return }
                self.lock.lock(); self.output += String(decoding: data, as: UTF8.self); self.lock.unlock()
            }
        }
        try process.run()
    }

    var text: String { lock.lock(); defer { lock.unlock() }; return output }

    /// Waits until the output holds `needle` or the process ends. Returns whether the output holds it.
    @discardableResult
    func wait(for needle: String, seconds: TimeInterval) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if text.contains(needle) { return true }
            if !process.isRunning { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return text.contains(needle)
    }

    /// Waits for the process to end. Returns its status, nil when it still runs after `seconds`.
    func exitStatus(within seconds: TimeInterval) async -> Int32? {
        let end = Date().addingTimeInterval(seconds)
        while process.isRunning, Date() < end { try? await Task.sleep(nanoseconds: 50_000_000) }
        return process.isRunning ? nil : process.terminationStatus
    }

    /// The port in the `listening port=N` line.
    var listeningPort: Int? {
        guard let range = text.range(of: "listening port=") else { return nil }
        return Int(text[range.upperBound...].prefix { $0.isNumber })
    }

    /// Polls instead of `waitUntilExit`, which has no limit. The child is killed by its own pid and the wait ends after `seconds`.
    private func waitForExit(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while process.isRunning, Date() < end { usleep(20_000) }
    }

    func kill9() {
        guard process.isRunning else { return }
        Foundation.kill(process.processIdentifier, SIGKILL)
        waitForExit(10)
    }

    func stop() {
        if process.isRunning {
            process.terminate()
            waitForExit(10)
            if process.isRunning { Foundation.kill(process.processIdentifier, SIGKILL); waitForExit(5) }
        }
        out.fileHandleForReading.readabilityHandler = nil
        err.fileHandleForReading.readabilityHandler = nil
    }
}

/// A listener on a loopback port the test closes, so a host that starts meanwhile finds the port busy.
final class PortHolder {
    private var descriptor: Int32 = -1
    private(set) var port = 0

    init() throws {
        #if canImport(Glibc)
        // SOCK_STREAM is an enum on Linux and an Int32 on macOS.
        let stream = Int32(SOCK_STREAM.rawValue)
        #else
        let stream = SOCK_STREAM
        #endif
        descriptor = socket(AF_INET, stream, 0)
        var yes: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        XCTAssertEqual(bound, 0)
        listen(descriptor, 8)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(descriptor, $0, &length) } }
        port = Int(UInt16(bigEndian: address.sin_port))
    }

    func close() { if descriptor >= 0 { Foundation.close(descriptor); descriptor = -1 } }
    deinit { close() }
}
#endif
