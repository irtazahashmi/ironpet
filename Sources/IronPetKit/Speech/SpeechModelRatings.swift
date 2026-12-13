import Foundation

/// An accuracy grade from a word error rate, banded the way Handy bands it (https://github.com/cjpais/Handy, MIT,
/// `src/lib/models/catalog.ts`, `GRADE_CEILINGS`): under 5 % is A, under 10 % B, under 20 % C, under 30 % D, and anything above F.
/// A missing number has no grade. Nothing here guesses one.
public enum AccuracyGrade: String, CaseIterable, Comparable, Sendable {
    case a = "A", b = "B", c = "C", d = "D", f = "F"

    /// The exclusive upper bound of each grade's WER in percent. F has none.
    public static let ceilings: [(grade: AccuracyGrade, below: Double)] = [(.a, 5), (.b, 10), (.c, 20), (.d, 30)]

    /// The grade of a word error rate in percent, or nil when there is no number.
    public static func grade(wer: Double?) -> AccuracyGrade? {
        guard let wer, wer.isFinite, wer >= 0 else { return nil }
        return ceilings.first { wer < $0.below }?.grade ?? .f
    }

    public static func < (lhs: AccuracyGrade, rhs: AccuracyGrade) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }

    /// What the legend says about the grade, such as "under 5 % errors".
    public var band: String {
        switch self {
        case .a: "under 5 % word errors"
        case .b: "5 to 10 %"
        case .c: "10 to 20 %"
        case .d: "20 to 30 %"
        case .f: "over 30 %"
        }
    }

    /// The grade of several languages: the geometric mean of their errors, as Handy does. Nil when any of them has no number.
    public static func overall(wers: [Double?]) -> AccuracyGrade? {
        guard !wers.isEmpty else { return nil }
        let numbers = wers.compactMap { $0 }
        guard numbers.count == wers.count, numbers.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return nil }
        // A WER of 0 would zero the mean. 0.01 % is far inside the A band, so the grade is the same.
        return grade(wer: exp(numbers.reduce(0) { $0 + log(max($1, 0.01)) } / Double(numbers.count)))
    }
}

/// How long a model takes, as a published measurement. Speech to text is measured in real-time factor, and text to speech in seconds
/// for one phrase.
public enum SpeedBenchmark: Equatable, Sendable {
    /// Seconds of audio transcribed per second of work (RTFx).
    case realTimeFactor(Double)
    /// Seconds from text to finished audio for one short phrase.
    case secondsPerPhrase(Double)

    /// Seconds to wait. A real-time factor is taken for 30 seconds of speech, which is Handy's reference dictation.
    public var waitSeconds: Double? {
        switch self {
        case .realTimeFactor(let factor): factor > 0 && factor.isFinite ? 30 / factor : nil
        case .secondsPerPhrase(let seconds): seconds >= 0 && seconds.isFinite ? seconds : nil
        }
    }
}

/// Speed as 1 to 4 bars, 4 the fastest. Handy cuts at 2, 3.5, 7.5 and 20 seconds, with no bar for the slowest band. Here the slowest
/// band gets one bar, so a rated model always has at least one and "not rated" is the only way to have none.
public enum SpeedLevel: Int, CaseIterable, Comparable, Sendable {
    case one = 1, two, three, four

    /// The wait in seconds below which each level from four down to two applies.
    public static let cutoffs: [Double] = [2, 3.5, 7.5]

    public static func level(waitSeconds: Double?) -> SpeedLevel? {
        guard let waitSeconds, waitSeconds.isFinite, waitSeconds >= 0 else { return nil }
        switch waitSeconds {
        case ..<cutoffs[0]: return .four
        case ..<cutoffs[1]: return .three
        case ..<cutoffs[2]: return .two
        default: return .one
        }
    }

    public static func level(_ benchmark: SpeedBenchmark?) -> SpeedLevel? { level(waitSeconds: benchmark?.waitSeconds) }

    public static func < (lhs: SpeedLevel, rhs: SpeedLevel) -> Bool { lhs.rawValue < rhs.rawValue }

    public var band: String {
        switch self {
        case .four: "under 2 s"
        case .three: "2 to 3.5 s"
        case .two: "3.5 to 7.5 s"
        case .one: "over 7.5 s"
        }
    }
}

/// What one model row shows for one language.
public enum LanguageRating: Equatable, Sendable {
    case grade(AccuracyGrade)
    /// The model speaks or hears the language and has no published number for it.
    case untested
    /// The model does not support the language.
    case unsupported

    public var label: String {
        switch self {
        case .grade(let grade): grade.rawValue
        case .untested: "?"
        case .unsupported: "\u{2014}"
        }
    }
}

extension SpeechModel {
    /// Whether the model supports the language with this ISO 639-1 code.
    public func supports(_ code: String) -> Bool { languages.contains(code) }

    /// The published word error rate in percent, or nil.
    public func wer(for code: String) -> Double? { werByLanguage[code] }

    /// The grade of one language. A language with no published number is `untested`, never a guessed letter.
    public func rating(for code: String) -> LanguageRating {
        guard supports(code) else { return .unsupported }
        return AccuracyGrade.grade(wer: wer(for: code)).map(LanguageRating.grade) ?? .untested
    }

    /// One grade over all of `codes`. Nil when the model misses one of them or has no number for one.
    public func overallGrade(for codes: [String]) -> AccuracyGrade? {
        guard !codes.isEmpty, codes.allSatisfy(supports) else { return nil }
        return AccuracyGrade.overall(wers: codes.map(wer(for:)))
    }

    /// The speed in bars, or nil for a model with no published speed.
    public var speedLevel: SpeedLevel? { SpeedLevel.level(speed) }

    /// "English only", "31 languages" or "25 languages".
    public var languageSummary: String {
        languageCount == 1 && languages == ["en"] ? "English only" : "\(languageCount) languages"
    }
}

extension DictationLanguage {
    /// The ISO 639-1 code the ratings use, or nil for Automatic.
    public var ratingCode: String? { whisperCode }
}

/// The languages a model row grades. The dictation language when one is chosen. Otherwise English, German and Croatian, the languages the
/// published benchmarks cover.
public enum RatingFocus {
    public static let defaults = ["en", "de", "hr"]

    public static func codes(dictation: DictationLanguage = .automatic) -> [String] {
        dictation.ratingCode.map { [$0] } ?? defaults
    }

    /// A row with more languages than this shows one overall grade instead of one chip per language, as Handy does.
    public static let overallThreshold = 5
}
