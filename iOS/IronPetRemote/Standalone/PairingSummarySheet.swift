import IronPetKit
import SwiftUI

/// The sheet the phone shows once after its first sync with a Mac (#796): what came from the Mac and what both had and was merged.
/// Closing it, with Done or a swipe, marks it seen, so the next launch does not show it again.
struct PairingSummarySheet: View {
    let item: PairingSummaryItem
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if !item.summary.addedLines.isEmpty {
                    Section("Came from \(item.name)") {
                        ForEach(item.summary.addedLines, id: \.self) { Text($0) }
                    }
                    .accessibilityIdentifier("pairing-summary-added")
                }
                if !item.summary.mergedLines.isEmpty {
                    Section {
                        ForEach(item.summary.mergedLines, id: \.self) { Text($0) }
                    } header: {
                        Text("Merged with this phone")
                    } footer: {
                        Text("Both devices had these. Each keeps one copy, and the newest change to a field wins on both.")
                    }
                    .accessibilityIdentifier("pairing-summary-merged")
                }
            }
            .navigationTitle("Paired with \(item.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.accessibilityIdentifier("pairing-summary-done") } }
        }
        .presentationDetents([.large])
        .accessibilityIdentifier("pairing-summary-sheet")
    }
}

extension View {
    /// Shows the first-sync summary of `sync` as a sheet while there is one the user has not seen.
    func pairingSummarySheet(_ sync: StandaloneSync) -> some View {
        sheet(item: Binding(get: { sync.pendingSummary }, set: { next in
            if next == nil, let shown = sync.pendingSummary { sync.summarySeen(nodeID: shown.nodeID) }
        })) { PairingSummarySheet(item: $0) }
    }
}
