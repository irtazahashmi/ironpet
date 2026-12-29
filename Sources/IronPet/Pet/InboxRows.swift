import AppKit
import enum IronPetKit.SharedSymbols
import IronPetCore
import IronPetKit
import SwiftUI

/// The Today, Tomorrow, Pick a date and No due date choices of a date menu. `onPick` opens the date picker.
struct InboxDateMenuItems: View {
    let state: InboxState
    let hasDue: Bool
    let onSet: (String?) -> Void
    let onPick: () -> Void

    var body: some View {
        Button("Today") { onSet(state.day(0)) }
        Button("Tomorrow") { onSet(state.day(1)) }
        Button("Pick a date…", action: onPick)
        if hasDue {
            Divider()
            Button("No due date") { onSet(nil) }
        }
    }
}

/// A month calendar in a popover. A click on a day calls `onPick` and the popover closes.
struct InboxDatePopover: View {
    @State private var date: Date
    let onPick: (Date) -> Void

    init(start: Date? = nil, onPick: @escaping (Date) -> Void) {
        _date = State(initialValue: start ?? Date())
        self.onPick = onPick
    }

    var body: some View {
        DatePicker("Due date", selection: $date, displayedComponents: .date)
            .datePickerStyle(.graphical)
            .labelsHidden()
            .padding(12)
            .frame(width: 260)
            .onChange(of: date) { _, new in onPick(new) }
    }
}

/// The round checkbox of a row and of the details panel: an empty circle, or a green check once the item is ticked.
struct InboxCheckbox: View {
    let model: InboxRowModel
    let size: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: model.ticked ? "checkmark" : "circle")
                .scaledFont(model.ticked ? size - 4 : size, weight: model.ticked ? .bold : nil)
                .foregroundStyle(model.ticked ? Color.green : Color.secondary)
                .frame(width: size + 2, height: size + 2)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(model.ticked ? "Put this item back on the list" : "Mark this item done")
        .accessibilityLabel(model.checkboxLabel)
        .accessibilityValue(model.checkboxValue)
        .accessibilityIdentifier("inbox-checkbox")
    }
}

/// One line per item: the checkbox, the title, where it came from (or when), its labels, an Open button for an item with a link, and the
/// due date, red when it is overdue. The pointer over the row, or the keyboard focus in it, swaps the due date for the Date and Remove
/// buttons. A ticked row is crossed out and keeps its place until the person leaves the Inbox.
struct InboxRow: View {
    let model: InboxRowModel
    let item: TaskSuggestion
    let selected: Bool
    let state: InboxState
    /// Draws the row as if the pointer were over it. Only the previews set it.
    var forceHover = false
    let onToggle: () -> Void
    let onRemove: () -> Void
    let onOpenURL: (URL) -> Void
    let onShow: () -> Void
    /// Set for an item the weekly review filed.
    var onAutomate: (() -> Void)?

    private enum Field: Hashable { case date, remove }

    @State private var hovering = false
    @State private var pickingDate = false
    @FocusState private var focus: Field?

    private var showsActions: Bool { InboxRowModel.showsActions(ticked: model.ticked, hovering: hovering || forceHover, focused: focus != nil) }

    var body: some View {
        HStack(spacing: 10) {
            InboxCheckbox(model: model, size: 18, action: onToggle)
            Text(model.title)
                .scaledFont(13, weight: .medium)
                .strikethrough(model.ticked)
                .foregroundStyle(model.ticked ? Color.secondary : Color.primary)
                .lineLimit(1)
                .layoutPriority(1)
            // The second text goes first when the row is too narrow for it.
            ViewThatFits(in: .horizontal) {
                Text(model.secondText).scaledFont(12).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                Color.clear.frame(width: 0, height: 0)
            }
            .layoutPriority(-1)
            Spacer(minLength: 8)
            if !model.ticked {
                // The title keeps its room first. Labels shorten to the first one, then go.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { ForEach(item.labels.prefix(3), id: \.self) { Chip(text: $0, tint: .accentColor).lineLimit(1) } }.fixedSize()
                    HStack(spacing: 10) { ForEach(item.labels.prefix(1), id: \.self) { Chip(text: $0, tint: .accentColor).lineLimit(1) } }.fixedSize()
                    Color.clear.frame(width: 0, height: 0)
                }
                .layoutPriority(-2)
                Group {
                    if let onAutomate {
                        Button("Automate this", action: onAutomate)
                            .controlSize(.small)
                            .buttonStyle(.borderedProminent)
                            .help("Open a chat that proposes an automation or skill for this routine. Nothing is created until you agree.")
                    } else if let url = item.openURL {
                        Button { onOpenURL(url) } label: {
                            HStack(spacing: 3) {
                                Text("Open")
                                Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .semibold))
                            }
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                        .help("Open \(url.host ?? "the link")")
                    }
                }
                .fixedSize()
                .padding(.trailing, 2)
            }
            trailing
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 30)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(selected ? 0.12 : (hovering || forceHover) ? 0.09 : 0.05)))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: onShow)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(model.label)
        .accessibilityActions(model: model, onToggle: onToggle, onDate: { pickingDate = true }, onRemove: onRemove, onShow: onShow)
    }

    /// The due date, or the Date and Remove buttons. A ticked row keeps its due date.
    private var trailing: some View {
        ZStack(alignment: .trailing) {
            Text(model.due.text ?? "")
                .scaledFont(.caption)
                .foregroundStyle(model.due.overdue && !model.ticked ? Color.red : Color.secondary)
                .lineLimit(1)
                .opacity(showsActions ? 0 : 1)
                .accessibilityHidden(true)
            if !model.ticked {
                HStack(spacing: 6) {
                    Menu {
                        InboxDateMenuItems(state: state, hasDue: item.due != nil, onSet: { state.setDue(item, $0) }, onPick: { pickingDate = true })
                    } label: {
                        Image(systemName: "calendar").scaledFont(15).frame(width: 24, height: 24)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .focused($focus, equals: .date)
                    .help("Change the due date")
                    .accessibilityLabel("Change date")
                    .popover(isPresented: $pickingDate) {
                        InboxDatePopover(start: InboxEditForm(item: item).dueDate) { state.setDue(item, dateText($0)); pickingDate = false }
                    }
                    Button(action: onRemove) {
                        Image(systemName: SharedSymbols.removeAttachment).font(.system(size: 13, weight: .semibold)).frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .focused($focus, equals: .remove)
                    .help("Remove from the Inbox")
                    .accessibilityLabel("Remove")
                }
                .opacity(showsActions ? 1 : 0)
                .allowsHitTesting(showsActions)
                // VoiceOver reaches Change date and Remove through the row's actions while the buttons are hidden.
                .accessibilityHidden(!showsActions)
            }
        }
        .frame(minWidth: 52, alignment: .trailing)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func dateText(_ date: Date) -> String {
        var form = InboxEditForm()
        form.dueDate = Calendar.current.startOfDay(for: date)
        return form.due ?? ""
    }
}

extension View {
    /// The actions VoiceOver lists for a row, from the row model.
    func accessibilityActions(model: InboxRowModel, onToggle: @escaping () -> Void, onDate: @escaping () -> Void, onRemove: @escaping () -> Void,
                              onShow: @escaping () -> Void) -> some View {
        modifier(InboxRowActions(model: model, onToggle: onToggle, onDate: onDate, onRemove: onRemove, onShow: onShow))
    }
}

private struct InboxRowActions: ViewModifier {
    let model: InboxRowModel
    let onToggle: () -> Void
    let onDate: () -> Void
    let onRemove: () -> Void
    let onShow: () -> Void

    func body(content: Content) -> some View {
        var view = AnyView(content)
        for name in model.actionNames {
            let action: () -> Void
            switch InboxRowModel.intent(for: name) {
            case .toggle: action = onToggle
            case .changeDate: action = onDate
            case .remove: action = onRemove
            case .show: action = onShow
            }
            view = AnyView(view.accessibilityAction(named: name, action))
        }
        return view
    }
}
