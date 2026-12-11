import AppKit
import IronPetCore
import IronPetKit
import SwiftTerm
import SwiftUI

/// The argv a terminal starts. The command runs through `/usr/bin/env`, which finds it on the login shell's PATH. No shell parses it.
struct DashboardTerminalLaunch: Equatable {
    var executable: String
    var arguments: [String]

    init?(command: [String]) {
        guard let first = command.first, !first.isEmpty else { return nil }
        executable = "/usr/bin/env"
        arguments = command
    }

    static func environment(path: String) -> [String] {
        var variables = Terminal.getEnvironmentVariables(termName: "xterm-256color").filter { !$0.hasPrefix("PATH=") }
        variables.append("PATH=\(path)")
        return variables
    }
}

/// One pseudo-terminal in a dashboard card. The view owns the process: it starts when the card appears and is hung up when the card
/// goes away, so a closed dashboard leaves nothing running.
struct DashboardTerminalView: NSViewRepresentable {
    let node: DashboardNode
    let scale: CGFloat

    static let defaultHeight: CGFloat = 320

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> LocalProcessTerminalView {
        let view = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: Self.defaultHeight))
        view.font = NSFont.monospacedSystemFont(ofSize: 12 * scale, weight: .regular)
        view.processDelegate = context.coordinator
        context.coordinator.view = view
        if let launch = DashboardTerminalLaunch(command: node.command ?? []) {
            view.startProcess(executable: launch.executable, args: launch.arguments,
                              environment: DashboardTerminalLaunch.environment(path: LoginShell.path),
                              currentDirectory: NSHomeDirectory())
            context.coordinator.group = view.process.shellPid
            context.coordinator.tty = ProcessGroupHangup.slaveDevice(master: view.process.childfd)
        }
        return view
    }

    func updateNSView(_ view: LocalProcessTerminalView, context: Context) {
        let size = 12 * scale
        if abs(view.font.pointSize - size) > 0.01 { view.font = NSFont.monospacedSystemFont(ofSize: size, weight: .regular) }
    }

    static func dismantleNSView(_ view: LocalProcessTerminalView, coordinator: Coordinator) { coordinator.close() }

    final class Coordinator: NSObject, LocalProcessTerminalViewDelegate {
        weak var view: LocalProcessTerminalView?
        var group: pid_t = 0
        var tty: dev_t?
        private var closed = false

        // A view that goes away without `dismantleNSView` still hangs up its process.
        deinit { close() }

        func close() {
            guard !closed else { return }
            closed = true
            ProcessGroupHangup.hangUp(group: group, tty: tty)
            // Closes the pseudo-terminal's descriptor. The hang-up above already went to the group and to everything on the terminal.
            view?.terminate()
            view = nil
        }

        func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
        func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        /// Once the child is gone its pid and the terminal number are free for other processes, so neither is signalled any more.
        func processTerminated(source: TerminalView, exitCode: Int32?) {
            let forget = { [weak self] in self?.group = 0; self?.tty = nil }
            if Thread.isMainThread { forget() } else { DispatchQueue.main.async(execute: forget) }
        }
    }
}

extension DashboardTerminalView {
    /// The card the Mac draws for an approved `terminal` node: the terminal at the node's height, or a default one.
    static func card(_ node: DashboardNode, scale: CGFloat) -> AnyView {
        AnyView(DashboardTerminalView(node: node, scale: scale)
            .frame(height: CGFloat(node.height ?? Double(defaultHeight)))
            .clipShape(RoundedRectangle(cornerRadius: 8)))
    }
}
