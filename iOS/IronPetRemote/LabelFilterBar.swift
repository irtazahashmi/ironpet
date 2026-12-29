import IronPetKit
import SwiftUI

/// A row of chips that filters the Inbox by one label. It shows nothing while no item has a label.
struct LabelFilterBar: View {
    let labels: [String]
    @Binding var selection: String?

    var body: some View {
        if !labels.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    chip("All", selected: selection == nil) { selection = nil }.accessibilityIdentifier("inbox-filter-all")
                    ForEach(labels, id: \.self) { label in
                        chip(label, selected: selection.map { InboxLabels.contains([label], $0) } ?? false) { selection = label }
                            .accessibilityIdentifier("inbox-filter-\(label)")
                    }
                }
                .padding(.horizontal, 16)
            }
            .padding(.vertical, 8)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("inbox-filter")
        }
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.subheadline.weight(.medium))
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(Capsule().fill(selected ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.15)))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
