import IronPetKit
import SwiftTerm
import SwiftUI
import UIKit

/// The `Terminal` card of a dashboard on the phone: SwiftTerm's `TerminalView` drawing the bytes the Mac's process writes, with what
/// the person types going back. A command that is not approved never gets here, and the Mac refuses it too.
struct PhoneTerminalCard: View {
    @State private var model: PhoneTerminalModel
    let scale: CGFloat
    let height: CGFloat

    init(dashboard: String, node: DashboardNode, client: IronPetClient) {
        _model = State(initialValue: PhoneTerminalModel(dashboard: dashboard, command: node.command ?? [], makeChannel: { client.openTerminalChannel() }))
        self.scale = 1
        self.height = node.height.map { CGFloat($0) } ?? 320
    }

    var body: some View {
        ZStack {
            PhoneTerminalRepresentable(model: model, scale: scale)
            if let notice = model.notice {
                VStack(spacing: 6) {
                    Label(notice, systemImage: "terminal").font(.system(size: 13 * scale, weight: .semibold)).multilineTextAlignment(.center)
                    Text(model.command.joined(separator: " ")).font(.system(size: 12 * scale, design: .monospaced)).foregroundStyle(.secondary)
                }
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black.opacity(0.85))
                .foregroundStyle(.white)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("terminal-notice")
            }
        }
        .frame(height: height)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .accessibilityIdentifier("dashboard-terminal")
    }
}

struct PhoneTerminalRepresentable: UIViewRepresentable {
    let model: PhoneTerminalModel
    let scale: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeUIView(context: Context) -> TerminalView {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 320, height: 320))
        view.terminalDelegate = context.coordinator
        view.font = UIFont.monospacedSystemFont(ofSize: 12 * scale, weight: .regular)
        context.coordinator.view = view
        model.onOutput = { [weak view] data in view?.feed(byteArray: ArraySlice([UInt8](data))) }
        return view
    }

    func updateUIView(_ view: TerminalView, context: Context) {
        let size = 12 * scale
        if abs(view.font.pointSize - size) > 0.01 { view.font = UIFont.monospacedSystemFont(ofSize: size, weight: .regular) }
    }

    static func dismantleUIView(_ view: TerminalView, coordinator: Coordinator) { coordinator.model.close() }

    final class Coordinator: NSObject, TerminalViewDelegate {
        let model: PhoneTerminalModel
        weak var view: TerminalView?

        init(model: PhoneTerminalModel) { self.model = model }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            MainActor.assumeIsolated { model.sizeChanged(cols: newCols, rows: newRows) }
        }

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            MainActor.assumeIsolated { model.send(Data(data)) }
        }

        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
        func bell(source: TerminalView) {}
        func clipboardCopy(source: TerminalView, content: Data) { UIPasteboard.general.string = String(data: content, encoding: .utf8) }
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}
