import IronPetKit
import IronPetCore
import SwiftUI

/// The About you step: five questions as a chat, then a summary of what the pet will do. All state lives in `OnboardingModel`, so
/// Back and Continue in the window's footer act on the same draft as the chips here.
struct AboutYouView: View {
    @ObservedObject var model: OnboardingModel
    @FocusState private var otherFocused: Bool

    private var chat: AboutYou { model.aboutYou }
    private static let privacyNote = "Your answers go to IronPet's memory on this Mac. You can edit or delete them later in Settings, Memory."
    private static let summaryNote = "Goes to IronPet's memory on this Mac when you continue. Edit or delete it any time in Settings, Memory."

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Spacer(minLength: 0)
                    transcript
                    current
                    Color.clear.frame(height: 1).id("end")
                }
                .frame(maxWidth: 700, minHeight: 0, alignment: .leading)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(.bottom)
            .onChange(of: chat.phase) { _ in withAnimation { proxy.scrollTo("end", anchor: .bottom) } }
            .onChange(of: model.otherOpen) { _ in withAnimation { proxy.scrollTo("end", anchor: .bottom) } }
            .onChange(of: model.choosingChange) { _ in withAnimation { proxy.scrollTo("end", anchor: .bottom) } }
        }
    }

    // MARK: Earlier messages

    @ViewBuilder private var transcript: some View {
        let live = chat.question
        let past = chat.history.filter { $0.question != live }
        VStack(alignment: .leading, spacing: 10) {
            PetBubble { Text("Now a few questions so I know how to help. Short answers are fine.") }
            ForEach(Array(past.enumerated()), id: \.element.question) { _, entry in
                PetBubble(avatar: false) { Text(entry.question.prompt) }
                HStack { Spacer(minLength: 60); UserBubble(text: entry.answer.text) }
            }
        }
        .opacity(0.5)
        .accessibilityElement(children: .contain)
    }

    // MARK: The message that is waiting for an answer

    @ViewBuilder private var current: some View {
        if let question = chat.question {
            PetBubble { Text(model.changing ? "Sure, what would you like to say now?" : question.prompt) }
            chips(for: question)
            Text(Self.privacyNote).font(.caption).foregroundStyle(.tertiary).padding(.leading, 40)
                .accessibilityIdentifier("onboarding.aboutYou.privacy")
        } else if model.choosingChange {
            PetBubble { Text("Which answer do you want to change?") }
            FlowLayout(spacing: 8) {
                ForEach(AboutYouQuestion.allCases, id: \.self) { q in
                    ChipButton(title: Self.changeLabel(q), id: "onboarding.change.\(q.rawValue)") { model.startChange(q) }
                }
                ChipButton(title: "Never mind", id: "onboarding.change.cancel") { model.choosingChange = false }
            }
            .padding(.leading, 40)
        } else {
            PetBubble { Text("Thanks. Here's what I'll do for you:") }
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(chat.summary.enumerated()), id: \.offset) { _, line in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Circle().fill(Color.accentColor).frame(width: 5, height: 5).offset(y: -2)
                        Text(line).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .font(.system(size: 13.5))
            .padding(.horizontal, 16).padding(.vertical, 14)
            .frame(maxWidth: 560, alignment: .leading)
            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 16))
            .padding(.leading, 40)
            .accessibilityIdentifier("onboarding.aboutYou.summary")
            HStack(spacing: 8) {
                ChipButton(title: "Sounds good", prominent: true, id: "onboarding.aboutYou.confirm") { model.confirmAboutYou() }
                ChipButton(title: "Change something", id: "onboarding.aboutYou.change") { model.choosingChange = true }
            }
            .padding(.leading, 40)
            Text(Self.summaryNote).font(.caption).foregroundStyle(.tertiary).padding(.leading, 40)
        }
    }

    private func chips(for question: AboutYouQuestion) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            FlowLayout(spacing: 8) {
                ForEach(Array(question.chips.enumerated()), id: \.offset) { index, chip in
                    ChipButton(title: chip, checked: question.multiple ? model.draftPicks.contains(chip) : nil,
                               id: "onboarding.chip.\(question.rawValue).\(index)") { model.chooseChip(chip) }
                }
                ChipButton(title: "Something else", symbol: "pencil", dashed: true, id: "onboarding.chip.\(question.rawValue).other") {
                    model.otherOpen.toggle()
                    otherFocused = model.otherOpen
                }
            }
            if model.otherOpen {
                TextField("In your own words", text: $model.draftOther)
                    .textFieldStyle(.roundedBorder)
                    .focused($otherFocused)
                    .frame(maxWidth: 420)
                    .onChange(of: model.draftOther) { text in
                        if text.count > AboutYouAnswer.maxOther { model.draftOther = String(text.prefix(AboutYouAnswer.maxOther)) }
                    }
                    .onSubmit { model.submitDraft() }
                    .accessibilityIdentifier("onboarding.aboutYou.other")
            }
        }
        .padding(.leading, 40)
    }

    private static func changeLabel(_ q: AboutYouQuestion) -> String {
        switch q {
        case .days: "My days"
        case .hours: "Working hours"
        case .nudging: "How you nudge me"
        case .offload: "What to take off my plate"
        case .forgetting: "What I forget"
        }
    }
}

/// What the user said, on the right.
private struct UserBubble: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 13.5))
            .foregroundStyle(.white)
            .padding(.horizontal, 13).padding(.vertical, 9)
            .background(Color.accentColor, in: UnevenRoundedRectangle(topLeadingRadius: 16, bottomLeadingRadius: 16, bottomTrailingRadius: 5, topTrailingRadius: 16))
    }
}

/// A rounded answer choice. `checked` is nil for a single choice and a checkbox state for a multiple one.
private struct ChipButton: View {
    let title: String
    var symbol: String?
    var checked: Bool?
    var dashed = false
    var prominent = false
    let id: String
    let action: () -> Void

    var body: some View {
        let on = checked == true || prominent
        Button(action: action) {
            HStack(spacing: 7) {
                if let checked {
                    Image(systemName: checked ? "checkmark.square.fill" : "square").foregroundStyle(checked ? Color.accentColor : .secondary)
                }
                if let symbol { Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(.secondary) }
                Text(title).font(.system(size: 13.5))
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(on ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06), in: Capsule())
            .overlay(Capsule().strokeBorder(on ? Color.accentColor : Color.primary.opacity(0.2),
                                            style: StrokeStyle(lineWidth: on ? 1.5 : 1, dash: dashed ? [4, 3] : [])))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
        .accessibilityLabel(title)
        .accessibilityAddTraits(checked == true ? .isSelected : [])
    }
}

/// Lays chips in rows and starts a new row when one does not fit.
private struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? 560, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(width: bounds.width, subviews: subviews)
        for (subview, origin) in zip(subviews, result.origins) {
            subview.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: .unspecified)
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (size: CGSize, origins: [CGPoint]) {
        var origins: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            origins.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return (CGSize(width: widest, height: y + rowHeight), origins)
    }
}
