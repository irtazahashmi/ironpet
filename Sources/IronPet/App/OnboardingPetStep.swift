import AppKit
import IronPetCore
import SwiftUI

/// What the pet step shows and does: the gallery to pick from, the "Create your own" sentence and the state of a drawing that
/// runs in the background. Picking a pet applies it at once, so the desktop pet and every avatar change with the tile.
@MainActor
final class PetStepModel: ObservableObject {
    @Published private(set) var entries: [PetEntry] = []
    @Published var description = ""
    @Published private(set) var creation: PetCreation.State = .idle
    let clock = PetClock()
    var reduceMotion: Bool { reduceMotionOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    var reduceMotionOverride: Bool?

    let petCreation: PetCreation
    private let library: URL
    private let bundled: URL?
    private let fixedEntries: Bool
    private var timer: Timer?
    private var generation = 0

    init(creation: PetCreation, library: URL = PetLibrary.folder, bundled: URL? = PetLibrary.bundledFolder) {
        petCreation = creation
        self.library = library
        self.bundled = bundled
        fixedEntries = false
    }

    /// Previews: sample pets, nothing read from disk.
    init(creation: PetCreation, entries: [PetEntry]) {
        petCreation = creation
        library = PetLibrary.folder
        bundled = nil
        self.entries = entries
        fixedEntries = true
    }

    /// The pet the user has now: the tile with the check.
    var selectedID: String? { PetLibrary.selectedID(in: entries, sprite: SettingsAPI.live.config.pet.sprite) }
    var selectedName: String { entries.first { $0.id == selectedID }?.name ?? SettingsAPI.live.config.pet.name }
    var trimmedDescription: String { description.trimmingCharacters(in: .whitespacesAndNewlines) }

    func load() {
        guard !fixedEntries else { return }
        generation += 1
        let (id, library, bundled, current) = (generation, library, bundled, SettingsAPI.live.config.pet.sprite)
        Task.detached { [weak self] in
            let entries = PetLibrary.entries(bundled: bundled, library: library, current: current)
            await MainActor.run { [weak self] in
                guard let self, self.generation == id else { return }
                self.entries = entries
            }
        }
    }

    func choose(_ entry: PetEntry) {
        PetAPI.live.select(entry)
        objectWillChange.send()
    }

    func creationChanged(_ state: PetCreation.State) {
        creation = state
        if case .ready = state {
            // The sentence is spent. Left in the field, Continue on this step would draw the same pet again.
            description = ""
            load()
        }
    }

    func startAnimation() {
        guard timer == nil, !reduceMotion else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.clock.time += 1.0 / 15 }  // the timer is scheduled on the main run loop
        }
    }

    func stopAnimation() {
        timer?.invalidate()
        timer = nil
    }
}

struct OnboardingPetStep: View {
    @ObservedObject var model: PetStepModel
    @ObservedObject private var settings = SettingsAPI.live
    @FocusState private var fieldFocused: Bool

    private let columns = 4

    private enum Cell: Identifiable {
        case pet(PetEntry)
        case create

        var id: String {
            switch self {
            case .pet(let entry): entry.id
            case .create: "create"
            }
        }
    }

    /// Four to a row, the "Create your own" card after the last pet and two cells wide. It starts a new row when it does not fit.
    private var rows: [[Cell]] {
        var rows: [[Cell]] = [[]]
        var used = 0
        for cell in model.entries.map(Cell.pet) + [.create] {
            let width = if case .create = cell { 2 } else { 1 }
            if used + width > columns { rows.append([]); used = 0 }
            rows[rows.count - 1].append(cell)
            used += width
        }
        return rows
    }

    var body: some View {
        let selected = model.selectedID
        Grid(horizontalSpacing: 10, verticalSpacing: 10) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                GridRow {
                    ForEach(row) { cell in
                        switch cell {
                        case .pet(let entry):
                            PetStepTile(entry: entry, index: model.entries.firstIndex { $0.id == entry.id } ?? 0,
                                        isSelected: entry.id == selected, model: model, clock: model.clock) { model.choose(entry) }
                        case .create:
                            create.gridCellColumns(2)
                        }
                    }
                }
            }
        }
        .onAppear { model.load(); model.startAnimation() }
        .onDisappear { model.stopAnimation() }
    }

    private var create: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label { Text("Create your own").font(.system(size: 13.5, weight: .semibold)) } icon: {
                Image(systemName: "pencil").foregroundStyle(Color.accentColor)
            }
            TextField("Describe it: a red fox with a scarf", text: $model.description)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($fieldFocused)
                .padding(.horizontal, 10).frame(height: 32)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(fieldFocused ? Color.accentColor : Color.primary.opacity(0.15),
                                                                  lineWidth: fieldFocused ? 1.5 : 1))
                .accessibilityIdentifier("onboarding.pet.description")
            status
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.18), style: StrokeStyle(lineWidth: 1, dash: [4])))
    }

    @ViewBuilder private var status: some View {
        switch model.creation {
        case .creating(let description):
            note("hourglass", "Drawing \"\(description)\" in the background. I'll keep \(model.selectedName) until it's ready.")
        case .failed(_, let reason):
            note("exclamationmark.triangle.fill", "Could not draw it: \(reason) I'll keep \(model.selectedName).", tint: .orange)
        case .idle, .ready:
            note("info.circle", "The agent draws it in the background. I'll use the pet you picked until it's ready, then tell you.")
        }
    }

    private func note(_ symbol: String, _ text: String, tint: Color = .secondary) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(tint)
            Text(text).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityIdentifier("onboarding.pet.status")
    }
}

private struct PetStepTile: View {
    let entry: PetEntry
    let index: Int
    let isSelected: Bool
    let model: PetStepModel
    @ObservedObject var clock: PetClock
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            VStack(spacing: 0) {
                preview.frame(width: 96, height: 104)
                Text(entry.name).font(.system(size: 12.5, weight: isSelected ? .semibold : .regular)).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 8).padding(.bottom, 10).padding(.horizontal, 8)
            .background(RoundedRectangle(cornerRadius: 12).fill(isSelected ? Color.accentColor.opacity(0.10) : Color.primary.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(isSelected ? Color.accentColor : Color.primary.opacity(0.08),
                                                                lineWidth: isSelected ? 1.5 : 1))
            .overlay(alignment: .topTrailing) {
                if isSelected {
                    Image(systemName: "checkmark").font(.system(size: 9, weight: .heavy)).foregroundStyle(.white)
                        .frame(width: 18, height: 18).background(Color.accentColor, in: Circle()).padding(8)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(entry.name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("onboarding.pet.\(entry.name.lowercased())")
    }

    @ViewBuilder private var preview: some View {
        // Each tile starts at a different point so the grid does not move in lockstep.
        if let frame = PetPreview.frame(in: entry.atlas, at: clock.time + Double(index) * 0.7, reduceMotion: model.reduceMotion) {
            Image(decorative: frame, scale: 1).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
        }
    }
}
