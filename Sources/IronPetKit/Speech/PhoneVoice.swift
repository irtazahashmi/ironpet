import Foundation

/// The language the user dictates in. Parakeet detects the language on its own, so only the choices that change how the text is written
/// need a value.
public enum DictationLanguage: String, CaseIterable, Codable, Sendable, Identifiable {
    case automatic, english, serbian, croatian

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .automatic: "Automatic"
        case .english: "English"
        case .serbian: "Serbian (Latin script)"
        case .croatian: "Croatian"
        }
    }

    /// Serbian is told to the model as Croatian. Parakeet writes Serbian in Cyrillic when it hears it, and the Croatian hint keeps the
    /// text in Latin script (issue #546).
    public var usesCroatianHint: Bool { self == .serbian || self == .croatian }
}

/// A model the phone can download and run.
public enum SpeechModelID: String, CaseIterable, Codable, Sendable, Identifiable {
    case parakeetUltra = "parakeet-ultra"
    case kokoro = "kokoro-82m"
    case speakerLabels = "speaker-labels"

    public var id: String { rawValue }
}

public enum SpeechModelKind: String, CaseIterable, Codable, Sendable {
    case transcription, speech, speakers
}

public struct SpeechModel: Identifiable, Equatable, Sendable {
    public var id: SpeechModelID
    public var kind: SpeechModelKind
    public var name: String
    public var detail: String
    /// Rounded, shown before anything is downloaded.
    public var estimatedBytes: Int64
}

/// The speech models the phone offers, one list for the setup step and for Settings.
public enum SpeechModelCatalog {
    public static let all: [SpeechModel] = [
        SpeechModel(id: .parakeetUltra, kind: .transcription, name: "Parakeet Ultra", detail: "Speech to text, for dictation, voice mode and meetings", estimatedBytes: 500_000_000),
        SpeechModel(id: .kokoro, kind: .speech, name: "Kokoro 82M", detail: "Text to speech, for spoken replies", estimatedBytes: 110_000_000),
        SpeechModel(id: .speakerLabels, kind: .speakers, name: "Speaker labels", detail: "Tells voices apart in a meeting", estimatedBytes: 21_000_000),
    ]

    public static func models(of kind: SpeechModelKind) -> [SpeechModel] { all.filter { $0.kind == kind } }

    public static func model(_ id: SpeechModelID) -> SpeechModel { all.first { $0.id == id }! }
}

/// The voice choices of a phone that runs on its own. All three take effect on the next recording or reply.
public struct PhoneVoiceSettings: Codable, Equatable, Sendable {
    /// The model that turns speech into text.
    public var transcriptionModel: SpeechModelID = .parakeetUltra
    /// Replies are read aloud in voice mode. Off keeps voice mode silent, and the speaker button of a message still reads it.
    public var spokenReplies = true
    public var dictationLanguage: DictationLanguage = .automatic

    public init() {}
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
    func transcribe(samples: [Float], language: DictationLanguage) async throws -> [TimedSegment]
}

public protocol SpeechSynthesizing: Sendable {
    /// A 16-bit PCM WAV of `text`.
    func synthesize(_ text: String) async throws -> Data
}

/// 16-bit little-endian PCM from the microphone, as the voice socket carries it, to the floats the models read.
public enum PCMSamples {
    public static func floats(fromPCM16 pcm: Data) -> [Float] {
        pcm.withUnsafeBytes { raw in
            (0..<(raw.count / 2)).map { Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))) / 32768 }
        }
    }

    public static func floats(fromWAV wav: Data) -> [Float] { WAV.samples(of: wav).map { Float($0) / 32768 } }
}
