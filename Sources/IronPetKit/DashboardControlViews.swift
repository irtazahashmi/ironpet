#if canImport(SwiftUI) && !os(watchOS)
import SwiftUI

/// The form controls of a dashboard: `toggle`, `picker`, `datepicker`, `stepper` and `slider`. Each keeps what the person set as view
/// state, sends it to the script as a `DashboardValueEvent` with the node's `action`, and takes a different `value` from the script.
struct DashboardControl: View {
    let node: DashboardNode
    let scale: CGFloat

    @Environment(\.dashboardValueHandler) private var send

    var body: some View {
        Group {
            switch node.type {
            case "toggle": DashboardToggle(node: node, send: emit)
            case "picker": DashboardPicker(node: node, send: emit)
            case "datepicker": DashboardDatePicker(node: node, send: emit)
            case "stepper": DashboardStepper(node: node, send: emit)
            default: DashboardSlider(node: node, send: emit)
            }
        }
        .font(.system(size: 13 * scale))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func emit(_ value: String) {
        guard let action = node.action else { return }
        send(DashboardValueEvent(action: action, value: value))
    }
}

private struct DashboardToggle: View {
    let node: DashboardNode
    let send: (String) -> Void
    @State private var isOn: Bool

    init(node: DashboardNode, send: @escaping (String) -> Void) {
        self.node = node
        self.send = send
        _isOn = State(initialValue: node.value == "true")
    }

    var body: some View {
        Toggle(node.label ?? "", isOn: Binding(get: { isOn }, set: { isOn = $0; send($0 ? "true" : "false") }))
            .accessibilityIdentifier("dashboard-toggle")
            .onChange(of: node.value) { _, new in isOn = new == "true" }
    }
}

private struct DashboardPicker: View {
    let node: DashboardNode
    let send: (String) -> Void
    @State private var selection: String

    init(node: DashboardNode, send: @escaping (String) -> Void) {
        self.node = node
        self.send = send
        _selection = State(initialValue: node.value ?? "")
    }

    var body: some View {
        let binding = Binding(get: { selection }, set: { selection = $0; send($0) })
        let picker = Picker(node.label ?? "", selection: binding) {
            ForEach(node.options ?? [], id: \.self) { Text($0).tag($0) }
        }
        Group {
            if node.style == "segmented" {
                picker.pickerStyle(.segmented)
            } else {
                picker.pickerStyle(.menu)
            }
        }
        .accessibilityIdentifier("dashboard-picker")
        .onChange(of: node.value) { _, new in selection = new ?? "" }
    }
}

private struct DashboardDatePicker: View {
    let node: DashboardNode
    let send: (String) -> Void
    @State private var date: Date

    init(node: DashboardNode, send: @escaping (String) -> Void) {
        self.node = node
        self.send = send
        _date = State(initialValue: DashboardControlValue.date(node.value) ?? Date())
    }

    var body: some View {
        DatePicker(node.label ?? "", selection: Binding(get: { date }, set: { date = $0; send(DashboardControlValue.iso($0)) }), displayedComponents: .date)
            .accessibilityIdentifier("dashboard-datepicker")
            .onChange(of: node.value) { _, new in if let d = DashboardControlValue.date(new) { date = d } }
    }
}

private struct DashboardStepper: View {
    let node: DashboardNode
    let send: (String) -> Void
    @State private var value: Double

    init(node: DashboardNode, send: @escaping (String) -> Void) {
        self.node = node
        self.send = send
        _value = State(initialValue: Double(node.value ?? "") ?? node.min ?? 0)
    }

    var body: some View {
        HStack {
            Text(node.label ?? "")
            Spacer(minLength: 8)
            Text(DashboardControlValue.format(value)).monospacedDigit().foregroundStyle(.secondary)
                .accessibilityIdentifier("dashboard-stepper-value")
            // `onIncrement` and `onDecrement` of a Stepper with no range run on every tap. At a limit nothing is sent.
            Stepper("", onIncrement: { move(1) }, onDecrement: { move(-1) })
                .labelsHidden()
                .accessibilityIdentifier("dashboard-stepper")
        }
        .onChange(of: node.value) { _, new in if let n = Double(new ?? "") { value = n } }
    }

    private func move(_ direction: Int) {
        guard let next = DashboardControlValue.stepped(value, direction: direction, min: node.min, max: node.max, step: node.step) else { return }
        value = next
        send(DashboardControlValue.format(next))
    }
}

private struct DashboardSlider: View {
    let node: DashboardNode
    let send: (String) -> Void
    @State private var value: Double

    init(node: DashboardNode, send: @escaping (String) -> Void) {
        self.node = node
        self.send = send
        _value = State(initialValue: Double(node.value ?? "") ?? node.min ?? 0)
    }

    private var range: ClosedRange<Double> {
        let lo = node.min ?? 0, hi = node.max ?? 100
        return lo <= hi ? lo...hi : hi...lo
    }

    var body: some View {
        let binding = Binding(get: { value }, set: { value = $0; send(DashboardControlValue.format($0)) })
        VStack(alignment: .leading, spacing: 2) {
            if let label = node.label { Text(label).font(.caption).foregroundStyle(.secondary) }
            Group {
                if let step = node.step { Slider(value: binding, in: range, step: step) } else { Slider(value: binding, in: range) }
            }
            .accessibilityIdentifier("dashboard-slider")
        }
        .onChange(of: node.value) { _, new in if let n = Double(new ?? "") { value = n } }
    }
}
#endif
