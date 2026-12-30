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

/// A model the phone can download and run.
public enum SpeechModelID: String, CaseIterable, Codable, Sendable, Identifiable {
    case parakeetUltra = "parakeet-ultra"
    case kokoro = "kokoro-82m"
    case speakerLabels = "speaker-labels"
    case whisperTurbo = "whisper-turbo"
    case whisperLargeV3 = "whisper-large-v3"
    case supertonic3 = "supertonic-3"
    /// Whisper Small on the CPU of a Windows or Linux server (`ironpet-speech`). The Mac and the iPhone never list or download it.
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

/// The speech models the phone offers, one list for the setup step and for Settings. Every number below comes from a published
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
            detail: "Hears 99 languages, including Serbian. Slower than Parakeet and less accurate in English.",
            estimatedBytes: 632_000_000,
            languages: whisperLanguages, languageCount: 99,
            // English WER 7.83 % is the Open ASR leaderboard average for openai/whisper-large-v3-turbo, cited in issue #546. Whisper has
            // no published number here for the other languages. No speed number is published on Apple silicon, so it is not rated.
            werByLanguage: ["en": 7.83],
            speed: nil,
            license: "MIT"),
        SpeechModel(
            id: .whisperLargeV3, kind: .transcription, name: "Whisper Large v3",
            detail: "Hears 99 languages, including Serbian. The most accurate Whisper, but slower than Turbo and it uses more memory.",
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
            detail: "Speaks 31 languages, including German and Croatian.",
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
    /// existing configs load. It is not in `all`, which lists what the iPhone runs. Numbers are the v3 column of the same moondream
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

    /// Whisper Small, the smaller model of a Windows or Linux server. It is not in `all`, which lists what the iPhone runs, and the
    /// Mac's Settings, Models page does not list it either.
    public static let hostWhisperSmall = SpeechModel(
        id: .whisperSmall, kind: .transcription, name: "Whisper Small",
        detail: "Hears 99 languages, including Serbian. Runs on the processor and is much faster than Large v3 Turbo, with more mistakes.",
        // ggml-small.bin of whisper.cpp (487,601,967 bytes).
        estimatedBytes: 488_000_000,
        languages: whisperLanguages, languageCount: 99,
        license: "MIT")

    public static func model(_ id: SpeechModelID) -> SpeechModel { all.first { $0.id == id } ?? hostWhisperSmall }
}

/// The voice choices of a phone that runs on its own. All of them take effect on the next recording or reply.
public struct PhoneVoiceSettings: Codable, Equatable, Sendable {
    /// The model that turns speech into text.
    public var transcriptionModel: SpeechModelID = .parakeetUltra
    /// The model that reads replies aloud. Only the user changes it, in Settings.
    public var speechModel: SpeechModelID = .kokoro
    /// Replies are read aloud in voice mode. Off keeps voice mode silent, and the speaker button of a message still reads it.
    public var spokenReplies = true
    /// Takes "um", "uh" and stutters out of the final text of dictation, voice mode and meetings (`TranscriptCleanup`).
    public var removeFillerWords = true
    /// How long the phone keeps the speech model loaded in the background after a voice message.
    public var keepVoiceReady: KeepVoiceReady = .tenMinutes

    public init() {}

    // Written by earlier versions without `keepVoiceReady`, so a missing key keeps the default and the other choices. A stored
    // `dictationLanguage` is ignored: the speech engines always detect the language.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        transcriptionModel = try values.decodeIfPresent(SpeechModelID.self, forKey: .transcriptionModel) ?? transcriptionModel
        speechModel = try values.decodeIfPresent(SpeechModelID.self, forKey: .speechModel) ?? speechModel
        spokenReplies = try values.decodeIfPresent(Bool.self, forKey: .spokenReplies) ?? spokenReplies
        keepVoiceReady = try values.decodeIfPresent(KeepVoiceReady.self, forKey: .keepVoiceReady) ?? keepVoiceReady
        removeFillerWords = try values.decodeIfPresent(Bool.self, forKey: .removeFillerWords) ?? removeFillerWords
    }
}

/// "Keep voice ready": how long the phone keeps its audio engine and speech model alive in the background after a voice message, so the
/// next one does not wait for the model. Minutes are the raw value, and 0 is off.
public enum KeepVoiceReady: Int, Codable, CaseIterable, Sendable {
    case off = 0, oneMinute = 1, fiveMinutes = 5, tenMinutes = 10, thirtyMinutes = 30, oneHour = 60

    public var duration: Duration? { self == .off ? nil : .seconds(rawValue * 60) }

    public var label: String {
        switch self {
        case .off: "Off"
        case .oneMinute: "1 minute"
        case .oneHour: "1 hour"
        default: "\(rawValue) minutes"
        }
    }
}

/// The audio engine that keeps the app alive in the background: it runs with the microphone muted and drops every sample, and plays
/// nothing. `stop(endSession: false)` stops the engine for a recording that takes the session over. `endSession: true` also ends the
/// audio session, so the system's microphone indicator goes out.
public protocol WarmAudioEngine: Sendable {
    func start() async throws
    func stop(endSession: Bool) async
}

/// Keeps the voice ready for a limited time after a voice message. While the timer runs, a muted engine keeps the app, and the loaded
/// model with it, alive in the background. When it fires, the engine stops, the audio session ends and the model is released.
public actor VoiceKeepAlive {
    private let engine: any WarmAudioEngine
    private let release: @Sendable () async -> Void
    private let sleep: @Sendable (Duration) async throws -> Void
    private var timer: Task<Void, Never>?
    private var generation = 0
    /// False while a recording owns the audio session. An engine that finishes starting then must not stay up.
    private var mayRun = true

    public init(engine: any WarmAudioEngine, release: @escaping @Sendable () async -> Void,
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.engine = engine
        self.release = release
        self.sleep = sleep
    }

    /// A voice message or voice mode ended. With `.off` nothing keeps running. Otherwise the engine runs and the timer starts over.
    public func voiceActivityEnded(keep: KeepVoiceReady) async {
        timer?.cancel()
        generation += 1
        let mine = generation
        mayRun = true
        guard let duration = keep.duration else { return await engine.stop(endSession: true) }
        do { try await engine.start() } catch { return await engine.stop(endSession: true) }
        // A newer call came in while the engine started. A newer end owns the timer. A recording that began meanwhile needs the engine
        // stopped again, because it stopped the engine before this start finished.
        guard mine == generation else {
            if !mayRun { await engine.stop(endSession: false) }
            return
        }
        timer = Task { [sleep] in
            do { try await sleep(duration) } catch { return }
            await self.expired(mine)
        }
    }

    /// A recording starts and uses the audio session itself. The model stays loaded.
    public func voiceActivityStarted() async {
        timer?.cancel()
        timer = nil
        generation += 1
        mayRun = false
        await engine.stop(endSession: false)
    }

    private func expired(_ mine: Int) async {
        guard mine == generation else { return }
        timer = nil
        await engine.stop(endSession: true)
        await release()
    }
}

/// Keeps `PhoneVoiceSettings` in `UserDefaults`, as the phone's other choices are. None of it is secret.
public struct PhoneVoiceSettingsStore {
    public static let key = "standalone.voice"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public var settings: PhoneVoiceSettings {
        get { defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(PhoneVoiceSettings.self, from: $0) } ?? PhoneVoiceSettings() }
        nonmutating set { defaults.set(try? JSONEncoder().encode(newValue), forKey: Self.key) }
    }
}

/// Where a model's files come from and go. The real one is FluidAudio's; tests and the UI tests pass one that downloads nothing.
public protocol SpeechModelProviding: Sendable {
    func isDownloaded(_ id: SpeechModelID) -> Bool
    /// Downloads the model and reports progress from 0 to 1. A download that was interrupted continues from the files on disk.
    func download(_ id: SpeechModelID, progress: @escaping @Sendable (Double) -> Void) async throws
    func remove(_ id: SpeechModelID) throws
    func bytesOnDisk(_ id: SpeechModelID) -> Int64
}

/// Turns what a model says into text, with times for the meeting transcript.
public protocol SpeechTranscribing: Sendable {
    /// 16 kHz mono samples in the range -1 to 1. Segment times are seconds from the first sample.
    func transcribe(samples: [Float]) async throws -> [TimedSegment]
    /// The same with a prompt that names the terms to spell (`SpokenVocabulary.prompt`). A model that takes no prompt ignores it, and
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

/// Loads the speech models once per process, ahead of the first voice message. A call while a load runs waits for that load, and a call
/// after it returns at once, so the app becoming active again, the mic and voice mode can all ask. A load that failed is tried again by
/// the next call. The synthesizer loads only when the caller says spoken replies are on, because it holds memory the phone may not need.
public actor SpeechWarmup {
    private enum Part: String { case transcriber, synthesizer }

    private let transcriber: any SpeechTranscribing
    private let synthesizer: any SpeechSynthesizing
    private let log: @Sendable (String) -> Void
    private let launchedAt: ContinuousClock.Instant
    private var loads: [Part: Task<Bool, Never>] = [:]

    /// `log` gets the lines of the loads this object runs: the time of each load, the time from `launchedAt` to a transcriber that is
    /// ready, and the time of the warm-up inference.
    public init(transcriber: any SpeechTranscribing, synthesizer: any SpeechSynthesizing, launchedAt: ContinuousClock.Instant = .now,
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.transcriber = transcriber
        self.synthesizer = synthesizer
        self.launchedAt = launchedAt
        self.log = log
    }

    /// One second of silence, the shortest input the transcriber takes.
    static let silence = [Float](repeating: 0, count: 16_000)

    /// Loads what is downloaded and wanted. Returns when both loads are done, or failed.
    public func run(transcription: Bool, speech: Bool) async {
        if transcription { await load(.transcriber) }
        if speech { await load(.synthesizer) }
    }

    /// Forgets that a model loaded, after its files were removed and the loaded copy dropped.
    public func reset() { loads = [:] }

    private static func milliseconds(_ duration: Duration) -> Int { Int(duration / .milliseconds(1)) }

    private func load(_ part: Part) async {
        if let running = loads[part] { _ = await running.value; return }
        let (transcriber, synthesizer, log, launchedAt) = (transcriber, synthesizer, log, launchedAt)
        let task = Task(priority: .utility) { () -> Bool in
            let start = ContinuousClock.now
            do {
                switch part {
                case .transcriber: try await transcriber.warmUp()
                case .synthesizer: try await synthesizer.warmUp()
                }
            } catch {
                log("voice warm-up of the \(part.rawValue) failed")
                return false
            }
            log("voice warm-up of the \(part.rawValue) took \(Self.milliseconds(start.duration(to: .now))) ms")
            if part == .transcriber {
                log("voice model ready \(Self.milliseconds(launchedAt.duration(to: .now))) ms after launch")
                // Core ML specialises the model on its first run. A throwaway run on silence makes that the warm-up's cost, not the user's.
                let inference = ContinuousClock.now
                _ = try? await transcriber.transcribe(samples: Self.silence)
                log("voice warm-up inference took \(Self.milliseconds(inference.duration(to: .now))) ms")
            }
            return true
        }
        loads[part] = task
        if await task.value == false, loads[part] == task { loads[part] = nil }
    }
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
