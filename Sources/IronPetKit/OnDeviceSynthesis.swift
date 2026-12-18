import Foundation

/// What the on-device Kokoro model is given: cleaned text in pieces small enough for its fixed input shape, whose audio is joined in order.
/// The model cannot take more than 510 phonemes in one pass, and a piece with nothing to say (only symbols) makes its stages fail,
/// so both are handled here and not left to the model.
package enum OnDeviceSynthesis {
    /// Text the model can read: markup, URLs, emoji and code spans removed, quotes and dashes made plain, and anything that is
    /// not a letter, a digit or common punctuation replaced by a space.
    package static func prepare(_ text: String) -> String {
        var result = removeCodeSpans(text)
        result = SpeechText.clean(SpeechText.stripMarkup(result))
        result = result
            .replacingOccurrences(of: "\u{2018}", with: "'").replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{201C}", with: "\"").replacingOccurrences(of: "\u{201D}", with: "\"")
            .replacingOccurrences(of: "\u{2014}", with: ", ").replacingOccurrences(of: "\u{2013}", with: ", ")
            .replacingOccurrences(of: "\u{2026}", with: "...")
        let kept = result.unicodeScalars.map { allowed($0) ? Character($0) : " " }
        return String(kept).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Pieces of `text` of at most `limit` characters, in order. A piece ends at a sentence end when it can, then at a comma, semicolon
    /// or colon, then at a space. A word longer than `limit` is cut. A piece with no letter or digit is dropped.
    package static func chunks(of text: String, limit: Int) -> [String] {
        precondition(limit > 0)
        let prepared = prepare(text)
        var pieces: [String] = []
        var rest = Substring(prepared)
        while !rest.isEmpty {
            if rest.count <= limit {
                pieces.append(String(rest))
                break
            }
            let window = rest.prefix(limit + 1)
            let cut = boundary(in: window, limit: limit)
            pieces.append(String(rest.prefix(cut)))
            rest = rest.dropFirst(cut)
            while rest.first == " " { rest = rest.dropFirst() }
        }
        return pieces.map { $0.trimmingCharacters(in: .whitespaces) }.filter { piece in piece.contains { $0.isLetter || $0.isNumber } }
    }

    package struct Failure: Equatable {
        package var length: Int
        package var reason: String
    }

    /// How a run ended: the joined audio of the pieces that played, and the pieces that failed.
    package struct Result: Equatable {
        package var audio: Data
        package var failures: [Failure]
    }

    /// Speaks `text` piece by piece. A piece that fails is skipped and the others still play. Nothing is retried. When every piece fails,
    /// `healthCheck` speaks one short plain sentence: if that fails too, the model is at fault and `modelFailed` is thrown, otherwise the
    /// text was the problem and `textFailed` names the length of the first piece that failed. Text with nothing to read throws `textFailed` too.
    package static func speak(
        _ text: String,
        limit: Int,
        synthesize: (String) async throws -> Data,
        healthCheck: () async throws -> Void
    ) async throws -> Result {
        let pieces = chunks(of: text, limit: limit)
        guard !pieces.isEmpty else { throw OnDeviceSpeechError.textFailed("There is nothing to read aloud in this text.") }
        var parts: [Data] = []
        var failures: [Failure] = []
        for piece in pieces {
            try Task.checkCancellation()
            do {
                parts.append(try await synthesize(piece))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failures.append(Failure(length: piece.count, reason: error.localizedDescription))
            }
        }
        if parts.isEmpty {
            do {
                try await healthCheck()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw OnDeviceSpeechError.modelFailed(error.localizedDescription)
            }
            let first = failures[0]
            throw OnDeviceSpeechError.textFailed("a piece of \(first.length) characters could not be spoken: \(first.reason)")
        }
        return Result(audio: join(parts), failures: failures)
    }

    /// One WAV from several, in order. All must share a sample rate, as the pieces of one model do.
    package static func join(_ wavs: [Data]) -> Data {
        guard wavs.count > 1, let first = wavs.first, first.count >= 44 else { return wavs.first ?? Data() }
        let rate = Int(first.subdata(in: 24..<28).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian)
        return WAV.encode(wavs.flatMap { WAV.samples(of: $0) }, sampleRate: rate)
    }

    private static func boundary(in window: Substring, limit: Int) -> Int {
        let characters = Array(window)
        // A mark ends a piece when a space follows it, so "3.5" and "a,b" stay whole.
        for marks in [".!?", ",;:"] {
            if let index = (1...limit).reversed().first(where: { characters[$0] == " " && marks.contains(characters[$0 - 1]) }) { return index }
        }
        return (1...limit).reversed().first(where: { characters[$0] == " " }) ?? limit
    }

    private static func removeCodeSpans(_ text: String) -> String {
        guard let expression = try? NSRegularExpression(pattern: #"```[\s\S]*?```|`[^`\n]*`"#) else { return text }
        return expression.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
    }

    private static func allowed(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.isASCII { return scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) || " .,!?;:'\"-()%$&+/@#".unicodeScalars.contains(scalar) }
        // Accented Latin letters are read by the English front end; other scripts and symbols are not.
        return scalar.properties.isAlphabetic && scalar.value < 0x250
    }
}
