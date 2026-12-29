import Foundation

/// Reads this process's `IOAccelerator (graphics)` footprint and counts the regions of the leaked set, with the system's `footprint` and
/// `vmmap`. Tests use it to see whether a run leaves GPU memory behind.
enum GraphicsFootprintProbe {
    struct Reading: CustomStringConvertible {
        /// Dirty graphics memory in bytes.
        let bytes: Int64
        /// Graphics regions.
        let regions: Int
        var megabytes: Double { Double(bytes) / 1_048_576 }
        var description: String { String(format: "%.1f MB in %d regions", megabytes, regions) }
    }

    /// The footprint after a short settle, so Core ML's and Metal's lazy frees do not look like a leak.
    static func read(settle: TimeInterval = 3) -> Reading? {
        if settle > 0 { Thread.sleep(forTimeInterval: settle) }
        guard let output = run("/usr/bin/footprint", ["-p", String(getpid())]) else { return nil }
        if ProcessInfo.processInfo.environment["IRONPET_GPU_LEAK_DEBUG"] != nil { print("GPU-LEAK raw:\n\(output.prefix(1500))") }
        for line in output.split(separator: "\n") where line.contains("IOAccelerator (graphics)") {
            let words = line.split(separator: " ", omittingEmptySubsequences: true)
            guard words.count >= 4, let value = Double(words[0]) else { continue }
            let regions = words.compactMap { Int($0) }.last ?? 0
            return Reading(bytes: Int64(value * unit(String(words[1]))), regions: regions)
        }
        return Reading(bytes: 0, regions: 0)
    }

    /// How many graphics regions in `vmmap` have a size that starts with `prefix`, such as "185.9M".
    static func regionCount(sizePrefix prefix: String) -> Int {
        guard let output = run("/usr/bin/vmmap", [String(getpid())]) else { return 0 }
        return output.split(separator: "\n").filter { $0.contains("IOAccelerator (graphics)") && $0.contains("[ \(prefix)") }.count
    }

    private static func unit(_ word: String) -> Double {
        switch word {
        case "KB": 1024
        case "MB": 1_048_576
        case "GB": 1_073_741_824
        default: 1
        }
    }

    private static func run(_ path: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(data: data, encoding: .utf8)
    }
}
