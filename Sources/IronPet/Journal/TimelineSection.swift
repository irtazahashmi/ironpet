import AppKit
import enum IronPetKit.SharedSymbols
import IronPetCore
import SwiftUI

/// The Timeline section: one card per day, newest first, each with its first three bullets and the apps used most. A card opens the
/// whole entry. "Jump to a day" opens a date, and "Summarise" sends a range of entries to the chat.
struct TimelineSection: View {
    @ObservedObject var model: JournalTimelineModel
    @ObservedObject private var pet = SettingsAPI.live
    /// Sends the text to the active agent's chat and shows it.
    let onSummarise: (String) -> Void

    @State private var jumping = false
    @State private var jumpDate = Date()

    var body: some View {
        ListScreen(title: IronPetSection.timeline.title, detailOpen: model.open != nil, trailing: {
            Button { jumping.toggle() } label: { Label("Jump to a day", systemImage: "calendar") }
                .buttonStyle(.borderless)
                .scaledFont(12)
                .popover(isPresented: $jumping, arrowEdge: .bottom) { jumpPicker }
                .accessibilityLabel("Jump to a day")
            SummariseMenu(model: model, day: nil, onSummarise: onSummarise)
        }) {
            content
        }
        .onAppear { model.setVisible(true) }
        .onDisappear { model.setVisible(false) }
    }

    @ViewBuilder private var content: some View {
        if let detail = model.open {
            TimelineDayPage(detail: detail, model: model, onSummarise: onSummarise)
        } else if model.cards.isEmpty {
            EmptyState(symbol: "calendar.day.timeline.left", title: model.enabled ? "No days yet" : "The journal is off",
                       detail: model.enabled
                           ? (model.lastError.map { "The last entry failed: \($0)" } ?? PetCopy.timelineEmpty(pet.config.pet.name))
                           : "Turn it on in Settings, under Screen.")
        } else {
            ListScroll {
                if let notice = model.notice {
                    Text(notice).scaledFont(12).foregroundStyle(.secondary).padding(.horizontal, 2)
                }
                ForEach(model.cards) { card in
                    TimelineCardView(card: card) { model.show(day: card.day) }
                }
            }
        }
    }

    private var jumpPicker: some View {
        VStack(spacing: 8) {
            DatePicker("Day", selection: $jumpDate, in: ...Date(), displayedComponents: .date)
                .datePickerStyle(.graphical)
                .labelsHidden()
            Button("Open") { jumping = false; model.jump(to: jumpDate) }
                .keyboardShortcut(.defaultAction)
        }
        .padding(12)
        .frame(width: 260)
    }
}

/// The ranges "Summarise" offers. Each asks the chat's agent for a short summary of the entries in it.
private struct SummariseMenu: View {
    @ObservedObject var model: JournalTimelineModel
    let day: String?
    let onSummarise: (String) -> Void

    var body: some View {
        Menu {
            if let day { Button("This day") { send(.day(day)) } }
            Button("This week") { send(.thisWeek) }
            Button("Last week") { send(.lastWeek) }
            Button("This month") { send(.thisMonth) }
            Button("Last month") { send(.lastMonth) }
        } label: {
            Label("Summarise", systemImage: "text.append")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .scaledFont(12)
        .accessibilityLabel("Summarise")
    }

    private func send(_ range: JournalRange) {
        if let text = model.summaryRequest(range) { onSummarise(text) }
    }
}

private struct TimelineCardView: View {
    let card: JournalCard
    let onOpen: () -> Void

    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(card.weekday).scaledFont(14, weight: .semibold)
                Text(card.date).scaledFont(12).foregroundStyle(.secondary)
                if card.live { Text("Updating").scaledFont(10, weight: .medium).foregroundStyle(.tertiary) }
                Spacer(minLength: 8)
                AppIconRow(apps: card.apps)
            }
            if card.bullets.isEmpty, let summary = card.summary {
                Text(JournalMarkdown.rendered(summary)).scaledFont(12.5).lineLimit(2)
            }
            ForEach(Array(card.bullets.enumerated()), id: \.offset) { _, bullet in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("•").foregroundStyle(.secondary)
                    Text(JournalMarkdown.rendered(bullet)).lineLimit(2)
                }
                .scaledFont(12.5)
            }
            if card.more > 0 {
                Text("\(card.more) more").scaledFont(11).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(hovering ? 0.09 : 0.05)))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: onOpen)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(card.weekday), \(card.date)")
        .accessibilityAction(named: "Open") { onOpen() }
    }
}

/// The apps used most that day, as their icons.
private struct AppIconRow: View {
    let apps: [JournalApp]

    var body: some View {
        HStack(spacing: 4) {
            ForEach(apps.prefix(JournalBuilder.maxTopApps), id: \.bundleId) { app in
                if let icon = Self.icon(app.bundleId) {
                    Image(nsImage: icon).resizable().frame(width: 16, height: 16).help(app.name).accessibilityLabel(app.name)
                }
            }
        }
    }

    private static func icon(_ bundleId: String) -> NSImage? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) else { return nil }
        return NSWorkspace.shared.icon(forFile: url.path)
    }
}

/// One entry in full: its sections and bullets, the time per project when there is a ledger, and its links.
private struct TimelineDayPage: View {
    let detail: JournalDayDetail
    @ObservedObject var model: JournalTimelineModel
    let onSummarise: (String) -> Void

    var body: some View {
        ListDetailPage(section: IronPetSection.timeline.title, onBack: { model.close() }) {
            HStack(alignment: .firstTextBaseline) {
                Text(detail.title).scaledFont(18, weight: .semibold)
                Spacer(minLength: 8)
                SummariseMenu(model: model, day: detail.day, onSummarise: onSummarise)
                Button { Task { await model.regenerateOpen() } } label: { Label("Write again", systemImage: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .scaledFont(12)
                    .disabled(model.busy)
                    .help("Writes this day's entry again from what ironpet kept")
            }
            if let notice = model.notice { Text(notice).scaledFont(12).foregroundStyle(.secondary) }
            ForEach(Array(detail.blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let text):
                    Text(text).scaledFont(13.5, weight: .semibold).padding(.top, 6)
                case .bullet(let text):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•").foregroundStyle(.secondary)
                        Text(JournalMarkdown.rendered(text)).textSelection(.enabled)
                    }
                    .scaledFont(13)
                case .text(let text):
                    Text(JournalMarkdown.rendered(text)).scaledFont(13).textSelection(.enabled)
                }
            }
            if !detail.times.isEmpty {
                ListGroupTitle("Time per project")
                Text(detail.times.map { "\($0.name) \($0.label)" }.joined(separator: " · ")).scaledFont(12.5)
            }
            if !detail.links.isEmpty {
                ListGroupTitle("Links")
                ForEach(detail.links) { link in
                    if let host = link.url.host {
                        Link(destination: link.url) { Text("\(link.title)  \(host)").scaledFont(12.5) }
                    }
                }
            }
            Text(detail.finalized ? "Finished" : "Updated \(detail.updated.formatted(date: .omitted, time: .shortened)), and rewritten every hour today")
                .scaledFont(11).foregroundStyle(.tertiary)
        }
    }
}
