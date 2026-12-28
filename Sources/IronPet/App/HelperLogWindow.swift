import AppKit
import IronPetCore
import IronPetMacServer
import SwiftUI

/// Settings → Desktop agent → Helper log: what the desktop helper did lately, one card per request. It reads `DesktopAPI.helperLog()`
/// and reloads once a second while open, so a request that starts appears at once.
@MainActor
final class HelperLogWindow {
    private var window: NSWindow?
    private let model = HelperLogModel()
    private let api: () -> DesktopAPI?

    init(api: @escaping () -> DesktopAPI?) {
        self.api = api
    }

    func show() {
        model.api = api()
        model.reload()
        if window == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: HelperLogView(model: model)))
            OwnWindowRegistry.shared.register(window, name: DesktopOwnWindows.label, role: .covering)
            window.title = "Helper log"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 640, height: 520))
            window.minSize = NSSize(width: 480, height: 320)
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.model.stopReloading() }
            }
        }
        model.startReloading()
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}

@MainActor
final class HelperLogModel: ObservableObject {
    var api: DesktopAPI?
    @Published private(set) var rows: [DesktopHelperLog.Row] = []
    /// The debug button "Try drag variants..." is offered only while Save the helper's pictures is on.
    @Published private(set) var canTry = false
    /// The last drag that had no effect, which the button tries again. Nil when there was none this session.
    @Published private(set) var target: DesktopDragVariantTarget?
    @Published private(set) var running = false
    @Published private(set) var note: String?
    private var timer: Timer?
    /// Asks the question before the real pointer moves. The window shows an alert; tests answer for it.
    var confirm: (String) -> Bool = { question in
        let alert = NSAlert()
        alert.messageText = "Try drag variants?"
        alert.informativeText = question
        alert.addButton(withTitle: "Try")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }
    /// Makes the files the experiment saves into. Tests point it at a temporary folder.
    var makeFiles: () -> DesktopDragProbeFiles = { DesktopDragProbeFiles(png: DesktopAgentController.png) }

    init(rows: [DesktopHelperLog.Row] = []) { self.rows = rows }

    func reload() {
        rows = api?.helperLog() ?? rows
        canTry = api?.canTryDragVariants() ?? false
        guard canTry, let api else { target = nil; return }
        Task { [weak self] in
            let found = await api.lastNoEffectDrag()
            self?.target = found
        }
    }

    /// Asks, then sends the last no-effect drag the twelve ways and stops at the first that moves something.
    func tryVariants() {
        guard let api, let target, !running else { return }
        guard confirm(DesktopDragVariant.question(app: target.appName, from: target.start, to: target.end)) else { return }
        running = true
        note = nil
        let files = makeFiles()
        Task { [weak self] in
            let result = await api.tryDragVariants(files: files)
            guard let self else { return }
            running = false
            if let problem = result.problem {
                note = problem
            } else if let last = result.results.last {
                note = last.outcome == .moved ? "Variant \(last.number) moved the event. Pictures are in \(files.folder.path)."
                    : "No variant moved the event. Pictures are in \(files.folder.path)."
            }
            reload()
        }
    }

    func stopVariants() { api?.stopDragVariants() }

    func startReloading() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    func stopReloading() {
        timer?.invalidate()
        timer = nil
    }
}

struct HelperLogView: View {
    @ObservedObject var model: HelperLogModel

    var body: some View {
        VStack(spacing: 10) {
            if model.canTry { debugBar }
            if model.rows.isEmpty {
                Text("The helper has not run a request in the last hour.")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(model.rows) { RowCard(row: $0) }
                    }
                }
            }
            Text("The last hour, up to 20 requests and the sentences the voice gate dropped. ironpet keeps them in memory only, so they are gone when it quits.")
                .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
    }

    /// The debug bar: shown only while Save the helper's pictures is on.
    private var debugBar: some View {
        HStack(spacing: 8) {
            Button("Try drag variants\u{2026}") { model.tryVariants() }
                .disabled(model.target == nil || model.running)
                .accessibilityIdentifier("helperlog.tryDragVariants")
            if model.running {
                Button("Stop") { model.stopVariants() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("helperlog.stopDragVariants")
            }
            Text(model.note ?? (model.target == nil ? "Needs a drag that had no effect in this session." : "Sends the last drag that had no effect twelve ways."))
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            Spacer()
        }
    }

    private struct RowCard: View {
        let row: DesktopHelperLog.Row

        var body: some View {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(row.ending).font(.callout.weight(.semibold)).foregroundStyle(color)
                    Text(row.source).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text("\(row.time), \(row.ago)").font(.caption).foregroundStyle(.secondary)
                }
                Text(row.words).font(.callout).textSelection(.enabled)
                if let cost = row.cost { Text(cost).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                if !row.actions.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(row.actions.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                }
                if !row.steps.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(row.steps.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.system(size: 10).monospacedDigit()).foregroundStyle(.tertiary).textSelection(.enabled)
                        }
                    }
                }
                if let answer = row.answer, !answer.isEmpty { Text(answer).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardMaterial()
            .accessibilityElement(children: .combine)
        }

        private var color: Color {
            if row.ending.hasPrefix("Running") { return .accentColor }
            switch row.ending {
            case "Failed": return .red
            case "Done": return .green
            default: return .secondary
            }
        }
    }
}
