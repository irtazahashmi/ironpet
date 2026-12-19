import Foundation

/// The key file of the bench copy (part BC). In test mode only, the app reads the helper's Anthropic key once at launch from the file
/// named by `IRONPET_BENCH_KEY_FILE`, keeps it in memory, and never writes it anywhere. The file must be a plain file of this user with
/// mode 600, so no other account and no group can read it. A message never holds the key or any text of the file.
package enum BenchKeyFile {
    package enum Outcome: Equatable {
        case key(String)
        /// The file is there but is not used. The text is the line for the log.
        case refused(String)
        case missing
    }

    package static let keyLine = "ANTHROPIC_API_KEY"

    #if os(Windows)
    /// The bench copy runs on a Mac. Windows has no file owner or mode 600 to check, so a key file is never used there.
    package static func read(path: String, owner: UInt32 = 0) -> Outcome {
        FileManager.default.fileExists(atPath: path) ? .refused("Bench key file refused: \(path) is not supported on this system") : .missing
    }
    #else
    package static func read(path: String, owner: UInt32 = UInt32(getuid())) -> Outcome {
        let files = FileManager.default
        guard let attributes = try? files.attributesOfItem(atPath: path) else { return .missing }
        func refused(_ why: String) -> Outcome { .refused("Bench key file refused: \(path) \(why)") }
        guard attributes[.type] as? FileAttributeType == .typeRegular else { return refused("is not a plain file") }
        guard (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == owner else { return refused("is not owned by this user") }
        guard (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600 else { return refused("is not mode 600") }
        guard let data = files.contents(atPath: path), let text = String(data: data, encoding: .utf8),
              let key = Self.key(in: text) else { return refused("has no \(keyLine) line") }
        return .key(key)
    }
    #endif

    /// The value of the `ANTHROPIC_API_KEY=` line: an optional `export `, optional quotes, no surrounding blanks.
    static func key(in text: String) -> String? {
        for raw in text.split(whereSeparator: \.isNewline) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("export ") { line = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
            guard line.hasPrefix(keyLine + "=") else { continue }
            var value = String(line.dropFirst(keyLine.count + 1)).trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let first = value.first, first == "\"" || first == "'", value.last == first { value = String(value.dropFirst().dropLast()) }
            return value.isEmpty ? nil : value
        }
        return nil
    }
}

/// The WAV the bench feeds to the helper's speech path in place of the microphone: 16 kHz, 16-bit, mono, which is what
/// `say --file-format=WAVE --data-format=LEI16@16000` writes.
package enum BenchWav {
    package enum Failure: Error, Equatable {
        case notWav
        case format(String)
    }

    /// Seconds from the start of 16 kHz `samples` to the last one louder than the noise floor: when the speech ends, whatever silence follows.
    package static func speechEnd(_ samples: [Float], floor: Float = 0.01) -> Double {
        guard let last = samples.lastIndex(where: { abs($0) > floor }) else { return 0 }
        return Double(last + 1) / 16_000
    }

    package static func samples(_ data: Data) throws -> [Float] {
        let bytes = [UInt8](data)
        func u16(_ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
        func u32(_ at: Int) -> Int { u16(at) | u16(at + 2) << 16 }
        func tag(_ at: Int) -> String { String(decoding: bytes[at..<at + 4], as: UTF8.self) }
        guard bytes.count >= 12, tag(0) == "RIFF", tag(8) == "WAVE" else { throw Failure.notWav }
        var at = 12
        var rate = 0, bits = 0, channels = 0
        while at + 8 <= bytes.count {
            let size = u32(at + 4)
            let body = at + 8
            if tag(at) == "fmt ", body + 16 <= bytes.count {
                channels = u16(body + 2)
                rate = u32(body + 4)
                bits = u16(body + 14)
            } else if tag(at) == "data" {
                guard rate == 16_000, bits == 16, channels == 1 else {
                    throw Failure.format("\(rate) Hz, \(bits)-bit, \(channels) channel(s); it must be 16000 Hz, 16-bit, mono")
                }
                let end = min(bytes.count, body + size)
                return stride(from: body, to: end - 1, by: 2).map { Float(Int16(bitPattern: UInt16(u16($0)))) / 32_768 }
            }
            at = body + size + (size & 1)
        }
        throw Failure.notWav
    }
}
