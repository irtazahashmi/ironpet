import Foundation
import IronPetKit

/// What a downloaded model is used for right now. Dictation, voice notes, voice mode and meetings share one speech-to-text setting,
/// so they are one use.
package enum ModelUse: String, CaseIterable, Equatable {
    case speechToText, wakeWord, desktopAgent, spokenReplies, speakerLabels

    /// The words the "In use" line and the delete confirmation show.
    package var label: String {
        switch self {
        case .speechToText: "dictation, voice notes, voice mode, meetings"
        case .wakeWord: "wake word"
        case .desktopAgent: "desktop agent"
        case .spokenReplies: "spoken replies"
        case .speakerLabels: "speaker labels in meetings"
        }
    }
}

package enum ModelGroup: String, CaseIterable, Equatable {
    case speechToText, textToSpeech, speakerLabels

    package var title: String {
        switch self {
        case .speechToText: "Speech to text"
        case .textToSpeech: "Text to speech"
        case .speakerLabels: "Speaker labels"
        }
    }

    /// The line under the group on a Windows or Linux server. The wake word runs on the Mac, so it is not named. The desktop agent is, because
    /// it transcribes its recordings with the model picked here.
    package var hostFooter: String {
        switch self {
        case .speechToText: "Dictation, voice notes, voice mode, meetings and the desktop agent share one speech-to-text model. Deleting the model you use turns these off until you download it again or pick another. The models run on this computer's processor."
        case .textToSpeech: "Spoken replies use Supertonic-3, which is released under the BigScience OpenRAIL-M license with use restrictions. Read them before you download it: https://huggingface.co/Supertone/supertonic-3/blob/main/LICENSE"
        case .speakerLabels: "Splits the other side of a call into speakers. Turn it on under Meetings."
        }
    }

    /// The tooltip of the Use button of a row in this group.
    package func useTooltip(catalog: ModelsCatalog) -> String {
        switch self {
        case .speechToText:
            catalog == .mac ? "Use for dictation, voice notes, voice mode and meetings" : "Use for dictation, voice notes, voice mode, meetings and the desktop agent"
        case .textToSpeech: "Use for spoken replies"
        case .speakerLabels: "Use for speaker labels"
        }
    }

    /// The line under the group, which the Mac and the desktop app both show.
    package var footer: String {
        switch self {
        case .speechToText: "Voice input (dictation, voice notes, voice mode and meetings) uses the speech-to-text model you chose, and works without Parakeet. The wake word, the desktop agent and live text need Parakeet. Deleting the model you use turns voice input off until you download it again or pick another."
        case .textToSpeech: "Spoken replies use the model marked in use. Picking another model keeps the first one on disk."
        case .speakerLabels: "Splits the other side of a call into speakers. Turn it on under Meetings."
        }
    }
}

package enum ModelsPageState: Equatable {
    case notDownloaded
    case downloading(fraction: Double)
    case ready
    case failed(String)
}

package enum ModelsPageAction: String, Equatable {
    case download, cancel, retry, delete
    /// Makes this the model dictation (or spoken replies) runs on.
    case use
}

package struct ModelsPageRow: Identifiable, Equatable {
    package var id: String
    package var model: SpeechModel
    package var group: ModelGroup
    package var name: String
    package var detail: String
    /// The size on disk once downloaded, the estimate before.
    package var sizeBytes: Int64
    package var state: ModelsPageState
    package var runsOn: String
    package var uses: [ModelUse]
    /// The model the group's setting names. A chosen model that is not downloaded stays chosen.
    package var isChosen: Bool
    package var actions: [ModelsPageAction]

    /// "In use: ...", or nil when nothing uses the model.
    package var inUseText: String? {
        uses.isEmpty ? nil : "In use: " + uses.map(\.label).joined(separator: ", ")
    }

    package var fraction: Double {
        if case .downloading(let fraction) = state { return fraction }
        return 0
    }

    package var message: String? {
        if case .failed(let message) = state { return message }
        return nil
    }

    /// The state in words, as the row shows it.
    package var stateText: String {
        switch state {
        case .notDownloaded: "Not downloaded"
        case .downloading(let fraction): "Downloading \(Int((fraction * 100).rounded()))%"
        case .ready: "Downloaded"
        case .failed: "Failed"
        }
    }

    /// The memory rating in words. No model has a published number yet, and then it says "not rated".
    package var memoryText: String {
        guard let bytes = model.memoryBytes else { return "not rated" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .memory)
    }
}

/// Which computer's models Settings, Models lists. The Mac keeps its list exactly as it was.
package enum ModelsCatalog: Equatable {
    case mac, windowsLinux
}

package struct ModelsPageGroup: Identifiable, Equatable {
    package var catalog = ModelsCatalog.mac
    package var group: ModelGroup
    package var rows: [ModelsPageRow]
    /// Set when the speech server does the work, so the group's models are idle for it.
    package var inUseText: String?

    package var id: String { group.rawValue }
    package var title: String { group.title }
    package var footer: String { catalog == .mac ? group.footer : group.hostFooter }
    /// What the Use button says when the pointer rests on it. A Windows or Linux server also names the desktop agent, which transcribes
    /// with the model picked here.
    package var useTooltip: String { group.useTooltip(catalog: catalog) }
}

/// What Settings → Models lists, built from plain values so a test needs no model files. The Mac app maps its download states into
/// `states` and `bytes` by row id.
package enum ModelsPage {
    package static let parakeet = "transcription"
    package static let whisperTurbo = "whisper"
    package static let whisperLargeV3 = "whisperLargeV3"
    package static let whisperSmall = "whisperSmall"
    package static let kokoro = "speech"
    package static let supertonic = "supertonic"
    package static let speakers = "speakers"

    package static let runsOnThisMac = "Runs on this Mac"
    package static let runsOnThisComputer = "Runs on this computer"

    /// What a Windows or Linux server lists: the models `ironpet-speech` runs. Whisper Large v3 Turbo keeps the Mac's row id and
    /// model id, so a setting that names it means the same model; the text here describes the build the server downloads.
    private static let hostCatalog: [(id: String, model: SpeechModel, group: ModelGroup)] = {
        var turbo = SpeechModelCatalog.model(.whisperTurbo)
        turbo.name = "Whisper Large v3 Turbo"
        turbo.detail = "Hears 99 languages. The most accurate model this computer offers. A 5-bit build that runs on the processor."
        // ggml-large-v3-turbo-q5_0.bin of whisper.cpp (574,041,195 bytes).
        turbo.estimatedBytes = 574_041_195
        // The published error rates are for the Mac's Core ML build, not this 5-bit one, so the row shows none.
        turbo.werByLanguage = [:]
        turbo.speed = nil
        var speech = SpeechModelCatalog.model(.supertonic3)
        speech.detail = "Speaks 31 languages. BigScience OpenRAIL-M license with use restrictions."
        // Four ONNX files, two JSON files and ten voices of the original release: 401 MB.
        speech.estimatedBytes = 401_000_000
        speech.speed = nil
        speech.werByLanguage = [:]
        var labels = SpeechModelCatalog.model(.speakerLabels)
        labels.detail = "Tells voices apart in a meeting. WeSpeaker ResNet34, CC BY 4.0."
        labels.estimatedBytes = 26_530_309
        return [
            (whisperSmall, SpeechModelCatalog.hostWhisperSmall, .speechToText),
            (whisperTurbo, turbo, .speechToText),
            (supertonic, speech, .textToSpeech),
            (speakers, labels, .speakerLabels),
        ]
    }()

    /// Row id, catalog entry and group of every model, in display order.
    private static let macCatalog: [(id: String, model: SpeechModel, group: ModelGroup)] = [
        (parakeet, SpeechModelCatalog.macParakeet, .speechToText),
        (whisperTurbo, SpeechModelCatalog.model(.whisperTurbo), .speechToText),
        (whisperLargeV3, SpeechModelCatalog.model(.whisperLargeV3), .speechToText),
        (kokoro, SpeechModelCatalog.model(.kokoro), .textToSpeech),
        (supertonic, SpeechModelCatalog.model(.supertonic3), .textToSpeech),
        (speakers, SpeechModelCatalog.model(.speakerLabels), .speakerLabels),
    ]

    /// The row id of the model a speech-to-text or text-to-speech choice names.
    package static func rowID(of model: SpeechModelID) -> String {
        switch model {
        case .whisperTurbo: whisperTurbo
        case .whisperLargeV3: whisperLargeV3
        case .whisperSmall: whisperSmall
        case .supertonic3: supertonic
        case .kokoro: kokoro
        case .speakerLabels: speakers
        case .parakeetUltra: parakeet
        }
    }

    /// The three groups in a fixed order. `states` and `bytes` are keyed by row id; a missing state is not downloaded. `desktopOnDevice`
    /// is true when the desktop agent's speech to text runs on this Mac, and `supported` is false on a Mac that cannot run the models.
    package static func groups(states: [String: ModelsPageState], bytes: [String: Int64] = [:], config: Config,
                               desktopOnDevice: Bool, supported: Bool = true, catalog kind: ModelsCatalog = .mac) -> [ModelsPageGroup] {
        let catalog = kind == .mac ? macCatalog : hostCatalog
        let runs = kind == .mac ? runsOnThisMac : runsOnThisComputer
        let unsupportedText = kind == .mac ? "Needs a Mac with Apple silicon" : "Not available on this computer"
        let onDevice = config.voice.provider == .onDevice
        let sttChosen = rowID(of: config.voice.transcriptionModel)
        let ttsChosen = rowID(of: config.speech.onDeviceModel)
        let serverLine = "In use: the speech server at \(config.voice.baseUrl)"
        return ModelGroup.allCases.map { group in
            let rows = catalog.filter { $0.group == group }.map { entry -> ModelsPageRow in
                let state = states[entry.id] ?? .notDownloaded
                var uses: [ModelUse] = []
                var isChosen = false
                switch entry.id {
                case parakeet:
                    isChosen = sttChosen == entry.id
                    if onDevice, isChosen { uses.append(.speechToText) }
                    // The wake word always listens with Parakeet. The desktop agent does too, unless it uses a speech server.
                    uses.append(.wakeWord)
                    if desktopOnDevice { uses.append(.desktopAgent) }
                case whisperTurbo, whisperLargeV3, whisperSmall:
                    isChosen = sttChosen == entry.id
                    if onDevice, isChosen { uses.append(.speechToText) }
                case kokoro, supertonic:
                    isChosen = ttsChosen == entry.id
                    if onDevice, isChosen { uses.append(.spokenReplies) }
                default:
                    if config.meetings.recogniseSpeakers { uses.append(.speakerLabels) }
                }
                let size: Int64 = {
                    if state == .ready, let onDisk = bytes[entry.id], onDisk > 0 { return onDisk }
                    return entry.model.estimatedBytes
                }()
                return ModelsPageRow(
                    id: entry.id, model: entry.model, group: group, name: entry.model.name, detail: entry.model.detail,
                    sizeBytes: size, state: state, runsOn: supported ? runs : unsupportedText,
                    uses: uses, isChosen: isChosen,
                    actions: actions(state: state, group: group, isChosen: isChosen, supported: supported))
            }
            let serverGroup = onDevice == false && group != .speakerLabels
            return ModelsPageGroup(catalog: kind, group: group, rows: rows, inUseText: serverGroup ? serverLine : nil)
        }
    }

    private static func actions(state: ModelsPageState, group: ModelGroup, isChosen: Bool, supported: Bool) -> [ModelsPageAction] {
        switch state {
        case .notDownloaded: return supported ? [.download] : []
        case .downloading: return [.cancel]
        case .failed: return supported ? [.retry] : []
        case .ready:
            // Speaker labels have no choice to make, so they only delete.
            return group != .speakerLabels && !isChosen ? [.use, .delete] : [.delete]
        }
    }

    /// The text of the dialog the Delete button asks first, or nil when nothing uses the model and Delete runs at once.
    package static func deleteConfirmation(row: ModelsPageRow) -> String? {
        guard !row.uses.isEmpty else { return nil }
        let uses = row.uses.map(\.label).joined(separator: "; ")
        return "\(row.name) is used for \(uses). Deleting it turns these off until you download it again. Delete it?"
    }

    // MARK: Pickers

    /// The setting a picker on another page edits.
    package enum Purpose: Equatable {
        case speechToText, spokenReplies

        package var noun: String {
            switch self {
            case .speechToText: "speech-to-text"
            case .spokenReplies: "text-to-speech"
            }
        }
    }

    /// The line under a picker, or nil when the chosen model is ready. A chosen model that is not downloaded is not replaced by another
    /// one, so the line says so and points at Settings → Models.
    package static func pickerStatus(purpose: Purpose, chosenName: String, state: ModelsPageState) -> String? {
        switch state {
        case .ready: return nil
        case .downloading(let fraction): return "Downloading \(chosenName), \(Int((fraction * 100).rounded()))%."
        case .failed(let message): return "\(chosenName) could not be downloaded: \(message)"
        case .notDownloaded: return "No \(purpose.noun) model set. Download one or pick another in Models."
        }
    }

    /// The name a picker shows for a choice. A chosen model that is not downloaded says so.
    package static func pickerLabel(name: String, state: ModelsPageState) -> String {
        state == .ready ? name : "\(name) (not downloaded)"
    }
}
