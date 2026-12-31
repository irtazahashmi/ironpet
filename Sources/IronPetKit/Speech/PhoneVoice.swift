import Foundation

/// A language that has its own filler words (`TranscriptCleanup`). Nobody picks it: `TranscriptLanguage` finds the language of each
/// transcript, and `.automatic` means it is unknown.
public enum DictationLanguage: String, CaseIterable, Codable, Sendable, Identifiable {
    case automatic, english, serbian, croatian
    case bosnian, bulgarian, czech, danish, dutch, finnish, french, german, greek, hungarian, italian, norwegian, polish, portuguese
    case romanian, russian, slovak, slovenian, spanish, swedish, ukrainian

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .automatic: "Automatic"
        case .english: "English"
        case .serbian: "Serbian (Latin script)"
        case .croatian: "Croatian"
        case .bosnian: "Bosnian"
        case .bulgarian: "Bulgarian"
        case .czech: "Czech"
        case .danish: "Danish"
        case .dutch: "Dutch"
        case .finnish: "Finnish"
        case .french: "French"
        case .german: "German"
        case .greek: "Greek"
        case .hungarian: "Hungarian"
        case .italian: "Italian"
        case .norwegian: "Norwegian"
        case .polish: "Polish"
        case .portuguese: "Portuguese"
        case .romanian: "Romanian"
        case .russian: "Russian"
        case .slovak: "Slovak"
        case .slovenian: "Slovenian"
        case .spanish: "Spanish"
        case .swedish: "Swedish"
        case .ukrainian: "Ukrainian"
        }
    }

    /// The language code Whisper takes, or nil to let Whisper detect the language. Whisper has its own Serbian, `sr`, and writes it in
    /// Cyrillic, so the transcribers convert Serbian that Whisper detected to Latin script.
    public var whisperCode: String? {
        switch self {
        case .automatic: nil
        case .english: "en"
        case .serbian: "sr"
        case .croatian: "hr"
        case .bosnian: "bs"
        case .bulgarian: "bg"
        case .czech: "cs"
        case .danish: "da"
        case .dutch: "nl"
        case .finnish: "fi"
        case .french: "fr"
        case .german: "de"
        case .greek: "el"
        case .hungarian: "hu"
        case .italian: "it"
        case .norwegian: "no"
        case .polish: "pl"
        case .portuguese: "pt"
        case .romanian: "ro"
        case .russian: "ru"
        case .slovak: "sk"
        case .slovenian: "sl"
        case .spanish: "es"
        case .swedish: "sv"
        case .ukrainian: "uk"
        }
    }

}

/// A speech model the Mac can download and run.
public enum SpeechModelID: String, CaseIterable, Codable, Sendable, Identifiable {
    case parakeetUltra = "parakeet-ultra"
    case kokoro = "kokoro-82m"
    case speakerLabels = "speaker-labels"
    case whisperTurbo = "whisper-turbo"
    case whisperLargeV3 = "whisper-large-v3"
    case supertonic3 = "supertonic-3"
    /// Whisper Small on the CPU of a Windows or Linux server (`ironpet-speech`). The Mac never lists or downloads it.
    case whisperSmall = "whisper-small"

    public var id: String { rawValue }
}

public enum SpeechModelKind: String, CaseIterable, Codable, Sendable {
    case transcription, speech, speakers
}

public struct SpeechModel: Identifiable, Equatable, Sendable {
    public var id: SpeechModelID
    public var kind: SpeechModelKind
    public var name: String
    /// One line that says what the model is for and how it compares.
    public var detail: String
    /// Rounded, shown before anything is downloaded.
    public var estimatedBytes: Int64
    /// ISO 639-1 codes of the languages the model supports, as far as ironpet offers them. Kokoro lists English only, because ironpet
    /// ships only its English voices.
    public var languages: [String] = []
    /// How many languages the model supports in all, for the row's summary. Can exceed `languages`.
    public var languageCount = 0
    /// Published word error rates in percent, by language. A language that is missing has no published number and shows as untested.
    public var werByLanguage: [String: Double] = [:]
    /// The published speed, or nil for a model with none, which shows as not rated.
    public var speed: SpeedBenchmark?
    public var license: String?
    /// The published memory the model needs while it runs, in bytes, or nil when nobody published a number, which shows as "not rated".
    /// Fill it only from a cited source, in a comment beside the model.
    public var memoryBytes: Int64? = nil
}

/// The speech models the Mac offers, one list for the setup step and for Settings. Every number below comes from a published
/// benchmark, named in the comment beside it. A model with no published number for something has none here, and its row says "not rated".
public enum SpeechModelCatalog {
    /// The 25 languages Parakeet v3 and Ultra were trained on (NVIDIA Parakeet TDT 0.6B v3 model card).
    private static let parakeetLanguages = ["bg", "cs", "da", "de", "el", "en", "es", "et", "fi", "fr", "hr", "hu", "it", "lt", "lv", "mt", "nl", "pl", "pt", "ro", "ru", "sk", "sl", "sv", "uk"]

    /// Whisper hears 99 languages. The list holds the languages `DictationLanguage` has a filler table for, which is every one of them.
    private static let whisperLanguages = DictationLanguage.allCases.compactMap(\.ratingCode)

    /// The 31 languages of Supertonic-3 (Supertone/supertonic-3 model card on Hugging Face).
    private static let supertonicLanguages = ["en", "ko", "ja", "ar", "bg", "cs", "da", "de", "el", "es", "et", "fi", "fr", "hi", "hr", "hu", "id", "it", "lt", "lv", "nl", "pl", "pt", "ro", "ru", "sk", "sl", "sv", "tr", "uk", "vi"]

    public static let all: [SpeechModel] = [
        SpeechModel(
            id: .parakeetUltra, kind: .transcription, name: "Parakeet Ultra",
            detail: "Fast and accurate for 25 European languages. The default for dictation, voice mode and meetings.",
            // About 630 MB with the int8 encoder (issue #546, comparison table).
            estimatedBytes: 630_000_000,
            languages: parakeetLanguages, languageCount: 25,
            // WER in percent from the moondream/parakeet-ultra model card: English is the Open ASR leaderboard average, German and
            // Croatian are FLEURS. Other languages have no published number.
            werByLanguage: ["en": 5.80, "de": 3.61, "hr": 9.65],
            // 126.7x real time on LibriSpeech test-clean, measured with FluidAudio (FluidAudio Documentation/ASR, cited in issue #546).
            speed: .realTimeFactor(126.7),
            license: "CC BY 4.0"),
        SpeechModel(
            id: .whisperTurbo, kind: .transcription, name: "Whisper Large v3 Turbo",
            detail: "Hears 99 languages. Slower than Parakeet and less accurate in English.",
            estimatedBytes: 632_000_000,
            languages: whisperLanguages, languageCount: 99,
            // English WER 7.83 % is the Open ASR leaderboard average for openai/whisper-large-v3-turbo, cited in issue #546. Whisper has
            // no published number here for the other languages. No speed number is published on Apple silicon, so it is not rated.
            werByLanguage: ["en": 7.83],
            speed: nil,
            license: "MIT"),
        SpeechModel(
            id: .whisperLargeV3, kind: .transcription, name: "Whisper Large v3",
            detail: "Hears 99 languages. The most accurate Whisper, but slower than Turbo and it uses more memory.",
            // The 626 MB compressed build of the 2024-09-30 weights in argmaxinc/whisperkit-coreml.
            estimatedBytes: 626_000_000,
            languages: whisperLanguages, languageCount: 99,
            // English WER 7.44 % is the Open ASR leaderboard mean for openai/whisper-large-v3 ("Mean Wer" under Evaluation results on
            // https://huggingface.co/openai/whisper-large-v3, the same source as turbo's 7.83). No speed number is published on
            // Apple silicon, so it is not rated.
            werByLanguage: ["en": 7.44],
            speed: nil,
            license: "Apache 2.0"),
        SpeechModel(
            id: .kokoro, kind: .speech, name: "Kokoro 82M",
            detail: "Natural English voices and the quickest to start. English only.",
            estimatedBytes: 110_000_000,
            languages: ["en"], languageCount: 1,
            // 0.68 % round-trip WER (speech transcribed back by Parakeet) and 241 ms p50 per phrase on an M5 Pro, from FluidAudio
            // Documentation/TTS/Benchmarks.md, MiniMax English corpus.
            werByLanguage: ["en": 0.68],
            speed: .secondsPerPhrase(0.241),
            license: "Apache 2.0"),
        SpeechModel(
            id: .supertonic3, kind: .speech, name: "Supertonic-3",
            detail: "Speaks 31 languages.",
            estimatedBytes: 175_000_000,
            languages: supertonicLanguages, languageCount: 31,
            // Size is the measured 174.7 MB on disk (ANE int4 build, voices included). English only: 1.02 % round-trip WER and 81 ms p50 per phrase for the int4 build on an M5 Pro, from FluidAudio
            // Documentation/TTS/Benchmarks.md, MiniMax English corpus. The model card has no German or Croatian figure as text, so
            // those two show as untested.
            werByLanguage: ["en": 1.02],
            speed: .secondsPerPhrase(0.081),
            license: "OpenRAIL-M"),
        SpeechModel(id: .speakerLabels, kind: .speakers, name: "Speaker labels", detail: "Tells voices apart in a meeting", estimatedBytes: 21_000_000),
    ]

    /// What the Mac's speech-to-text row describes. The Mac still runs Parakeet TDT 0.6B v3, under the stored id `parakeetUltra`, so
    /// existing configs load. It is not in `all`, which lists what the Mac runs. Numbers are the v3 column of the same moondream
    /// model card table, and the v3 RTFx from FluidAudio, both as cited in issue #546.
    public static let macParakeet = SpeechModel(
        id: .parakeetUltra, kind: .transcription, name: "Parakeet TDT 0.6B v3",
        detail: "Fast and accurate for 25 European languages. The default for dictation, voice mode and meetings.",
        // About 480 MB (issue #546, comparison table).
        estimatedBytes: 480_000_000,
        languages: parakeetLanguages, languageCount: 25,
        werByLanguage: ["en": 6.26, "de": 4.13, "hr": 10.93],
        speed: .realTimeFactor(128.6),
        license: "CC BY 4.0")

    public static func models(of kind: SpeechModelKind) -> [SpeechModel] { all.filter { $0.kind == kind } }

    /// Whisper Small, the smaller model of a Windows or Linux server. It is not in `all`, which lists what the Mac runs, and the
    /// Mac's Settings, Models page does not list it either.
    public static let hostWhisperSmall = SpeechModel(
        id: .whisperSmall, kind: .transcription, name: "Whisper Small",
        detail: "Hears 99 languages. Runs on the processor and is much faster than Large v3 Turbo, with more mistakes.",
        // ggml-small.bin of whisper.cpp (487,601,967 bytes).
        estimatedBytes: 488_000_000,
        languages: whisperLanguages, languageCount: 99,
        license: "MIT")

    public static func model(_ id: SpeechModelID) -> SpeechModel { all.first { $0.id == id } ?? hostWhisperSmall }
}

/// Turns what a model says into text, with times for the meeting transcript.
public protocol SpeechTranscribing: Sendable {
    /// 16 kHz mono samples in the range -1 to 1. Segment times are seconds from the first sample.
    func transcribe(samples: [Float]) async throws -> [TimedSegment]
    /// The same with a prompt that names the terms to spell . A model that takes no prompt ignores it, and
    /// the text is corrected afterwards either way. The default ignores it.
    func transcribe(samples: [Float], prompt: String?) async throws -> [TimedSegment]
    /// Loads the model, so the first `transcribe` does not wait for it. A call while a load runs joins it. The default does nothing.
    func warmUp() async throws
    /// Drops the loaded model and its memory. The next `transcribe` or `warmUp` loads it again. The default does nothing.
    func unload() async
}

extension SpeechTranscribing {
    public func transcribe(samples: [Float], prompt: String?) async throws -> [TimedSegment] { try await transcribe(samples: samples) }
    public func warmUp() async throws {}
    public func unload() async {}
}

public protocol SpeechSynthesizing: Sendable {
    /// A 16-bit PCM WAV of `text`.
    func synthesize(_ text: String) async throws -> Data
    /// A 16-bit PCM WAV of `text` in the named voice. A synthesizer with one voice ignores the name.
    func synthesize(_ text: String, voice: String, speed: Double) async throws -> Data
    /// Loads the model, so the first `synthesize` does not wait for it. A call while a load runs joins it. The default does nothing.
    func warmUp() async throws
    /// Drops the loaded model and its memory. The next `synthesize` or `warmUp` loads it again. The default does nothing.
    func unload() async
}

extension SpeechSynthesizing {
    public func synthesize(_ text: String, voice: String, speed: Double) async throws -> Data { try await synthesize(text) }
    public func warmUp() async throws {}
    public func unload() async {}
}

/// 16-bit little-endian PCM from the microphone, as the voice socket carries it, to the floats the models read.
public enum PCMSamples {
    public static func floats(fromPCM16 pcm: Data) -> [Float] {
        pcm.withUnsafeBytes { raw in
            (0..<(raw.count / 2)).map { Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))) / 32768 }
        }
    }

    public static func int16(fromPCM16 pcm: Data) -> [Int16] {
        pcm.withUnsafeBytes { raw in
            (0..<(raw.count / 2)).map { Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self)) }
        }
    }

    public static func floats(fromWAV wav: Data) -> [Float] { WAV.samples(of: wav).map { Float($0) / 32768 } }
}
