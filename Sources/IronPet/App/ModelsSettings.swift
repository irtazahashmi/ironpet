import IronPetCore
import IronPetKit
import SwiftUI
import IronPetMacServer

/// Settings → Models: every model ironpet downloads, grouped by what it is for. The rows come from `ModelsPage.groups`, which holds the
/// states, the in-use lines and the delete confirmation, so they are tested without a window. Nothing downloads until a button is pressed.
struct ModelsSettings: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var store = SettingsAPI.live
    @ObservedObject var models: OnDeviceVoiceModels = .shared
    @ObservedObject var speakers: SpeakerModels = .shared
    @State private var pendingDelete: ModelsPageRow?
    @State private var deleting: Set<String> = []

    private var groups: [ModelsPageGroup] {
        var states: [String: ModelsPageState] = [:]
        var bytes: [String: Int64] = [:]
        for kind in OnDeviceVoiceModels.Kind.allCases {
            states[kind.rawValue] = models.state(kind).pageState
            bytes[kind.rawValue] = models.bytesOnDisk(kind)
        }
        states[ModelsPage.speakers] = speakers.state.pageState
        return ModelsPage.groups(states: states, bytes: bytes, config: store.config,
                                 desktopOnDevice: DesktopSTT.engine(for: store.config.desktopControl) == .device,
                                 supported: OnDeviceVoiceModels.isSupported)
    }

    var body: some View {
        Form {
            if !OnDeviceVoiceModels.isSupported {
                Section { Text(OnDeviceVoiceModels.unsupportedMessage).font(.caption).foregroundStyle(.orange) }
            }
            ForEach(groups) { group in
                Section {
                    if let line = group.inUseText { Text(line).font(.caption).foregroundStyle(.secondary) }
                    ForEach(group.rows) { row in rowView(row) }
                } header: {
                    HStack { Text(group.title); if group.group == .speechToText { RatingsLegendButton() } }
                } footer: {
                    Text(Self.footer(group.group)).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { models.refresh() }
        .confirmationDialog(pendingDelete.map { "Delete \($0.name)?" } ?? "Delete model?",
                            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                            presenting: pendingDelete) { row in
            Button("Delete \(row.name)", role: .destructive) { delete(row) }
        } message: { row in
            Text(ModelsPage.deleteConfirmation(row: row) ?? "")
        }
    }

    static func footer(_ group: ModelGroup) -> String {
        switch group {
        case .speechToText: "Dictation, voice notes, voice mode and meetings share one speech-to-text model. The wake word and the desktop agent always use Parakeet. Deleting the model you use turns these off until you download it again or pick another."
        case .textToSpeech: "Spoken replies use the model marked in use. Picking another model keeps the first one on disk."
        case .speakerLabels: "Splits the other side of a call into speakers. Turn it on under Meetings."
        }
    }

    // MARK: Rows

    private func rowView(_ row: ModelsPageRow) -> some View {
        LabeledContent {
            controls(row)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(row.name)
                Text(row.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if row.group == .speakerLabels {
                    Text("Size \(OnDeviceVoiceSection.sizeText(row.sizeBytes))").font(.caption).foregroundStyle(.secondary)
                } else {
                    ModelRatingsView(model: row.model, focus: RatingFocus.codes(), sizeText: OnDeviceVoiceSection.sizeText(row.sizeBytes))
                        .padding(.top, 2)
                    Text("Memory: \(row.memoryText)").font(.caption).foregroundStyle(.secondary)
                }
                Text(row.runsOn).font(.caption).foregroundStyle(.secondary)
                if let line = row.inUseText {
                    Text(line).font(.caption).foregroundStyle(.green).accessibilityIdentifier("models-inuse-\(row.id)")
                }
                if let message = row.message {
                    Text(message).font(.caption).foregroundStyle(.red).lineLimit(3).textSelection(.enabled)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("models-row-\(row.id)")
    }

    private func controls(_ row: ModelsPageRow) -> some View {
        HStack {
            switch row.state {
            case .downloading(let fraction):
                ProgressView(value: fraction).frame(width: 80)
                Text("\(Int((fraction * 100).rounded()))%").monospacedDigit().foregroundStyle(.secondary)
            default:
                Text(row.stateText).lineLimit(1).fixedSize().foregroundStyle(.secondary)
            }
            ForEach(row.actions, id: \.self) { action in button(action, row) }
        }
    }

    @ViewBuilder
    private func button(_ action: ModelsPageAction, _ row: ModelsPageRow) -> some View {
        switch action {
        case .download:
            Button("Download") { download(row) }.accessibilityIdentifier("models-download-\(row.id)")
        case .retry:
            Button("Retry") { download(row) }.accessibilityIdentifier("models-retry-\(row.id)")
        case .cancel:
            Button("Cancel") { cancel(row) }.accessibilityIdentifier("models-cancel-\(row.id)")
        case .use:
            Button("Use for this") { use(row) }.accessibilityIdentifier("models-use-\(row.id)")
        case .delete:
            Button("Delete", role: .destructive) { askDelete(row) }
                .disabled(deleting.contains(row.id))
                .accessibilityIdentifier("models-delete-\(row.id)")
        }
    }

    // MARK: Actions

    private func download(_ row: ModelsPageRow) {
        if row.id == ModelsPage.speakers { speakers.prepare() } else if let kind = OnDeviceVoiceModels.Kind(rawValue: row.id) { models.download(kind) }
    }

    private func cancel(_ row: ModelsPageRow) {
        if row.id == ModelsPage.speakers { speakers.cancel() } else if let kind = OnDeviceVoiceModels.Kind(rawValue: row.id) { models.cancel(kind) }
    }

    private func use(_ row: ModelsPageRow) {
        ModelPicker.choose(row.model.id, purpose: row.group == .speechToText ? .speechToText : .spokenReplies, models: models)
    }

    private func askDelete(_ row: ModelsPageRow) {
        if ModelsPage.deleteConfirmation(row: row) == nil { delete(row) } else { pendingDelete = row }
    }

    private func delete(_ row: ModelsPageRow) {
        deleting.insert(row.id)
        Task {
            if row.id == ModelsPage.speakers {
                await speakers.remove()
            } else if let kind = OnDeviceVoiceModels.Kind(rawValue: row.id) {
                await models.remove(kind)
            }
            deleting.remove(row.id)
        }
    }
}
