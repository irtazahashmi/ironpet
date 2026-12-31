import AppKit
import Combine
import IronPetCore
import IronPetKit
import SwiftUI

/// One user-defined dashboard in the ironpet window: the view its script builds, drawn with native components. It runs the script again
/// when the dashboard's data, code or approval changes, so a value an automation posts shows without reopening.
struct DashboardPage: View {
    let id: String
    @ObservedObject var dashboards: DashboardsAPI
    /// Shows the chat, for a click that sent the pet a prompt or asked to open it.
    var onOpenChat: () -> Void
    /// The dashboard whose icon picker is open. Set by the sidebar's context menu, cleared when the picker closes.
    @Binding var editing: String?

    @State private var view: RemoteDashboardView?
    @State private var generation = 0
    @State private var showApproval = false
    /// "Capabilities…" on a dashboard nothing waits on: what it may do, with Ask again.
    @State private var showCapabilities = false
    @State private var confirmDelete = false
    @State private var clickError: DashboardClickError?
    @State private var showStack = false
    @State private var detail: DashboardDetail?
    @State private var asked: Set<String> = []
    @State private var values = DashboardValueQueue()
    @Environment(\.textScale) private var textScale

    private var dashboard: RemoteDashboard? { dashboards.list().first { $0.id == id } }

    var body: some View {
        Group {
            if let dashboard {
                page(dashboard)
            } else {
                // Deleted elsewhere while open.
                Color.clear
            }
        }
        // Only this dashboard's own changes draw it again, not another dashboard's.
        .onReceive(dashboards.viewChanges(id).objectWillChange.debounce(for: .milliseconds(200), scheduler: RunLoop.main)) { _ in generation += 1 }
        .task(id: "\(id)#\(generation)") { await reload() }
        // A class dashboard's instance, with its timers, runs only while its page is open.
        .onDisappear { dashboards.close(id) }
    }

    private func page(_ dashboard: RemoteDashboard) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let notice = view?.notice { hostNotice(notice) }
                if let clickError { errorBanner(clickError) }
                if let error = view?.error {
                    errorCard(error)
                } else if let root = view?.root {
                    DashboardNodeView(node: root, scale: textScale, lazyColumn: true, onAction: click)
                        .environment(\.dashboardLazyLists, true)
                        .environment(\.dashboardLocalImage) { path in localImage(path) }
                        .onDashboardValue { event in values.enqueue(event) { await send($0) } }
                        .environment(\.dashboardMarkdown) { AnyView(MarkdownView(text: $0)) }
                        .environment(\.dashboardTerminal) { DashboardTerminalView.card($0, scale: textScale) }
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.top, 40)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .pageHeader(dashboard.title, leading: { backChevron }, trailing: { controls(dashboard) })
        .background { backShortcut }
        .background(MouseBackButton(gate: gate) { goBack() })
        .sheet(isPresented: $showApproval) { approvalSheet(dashboard) }
        .sheet(isPresented: $showCapabilities) {
            DashboardCapabilitiesSheet(dashboard: dashboard, onAskAgain: { askAgain() }, onClose: { showCapabilities = false })
        }
        // A script waiting on `await ironpet.confirm(text)`. Both buttons answer it; the script goes on or stops.
        .alert(view?.confirm?.text ?? "", isPresented: Binding(get: { view?.confirm != nil }, set: { _ in }), presenting: view?.confirm) { question in
            Button("OK") { answer(question, yes: true) }
            Button("Cancel", role: .cancel) { answer(question, yes: false) }
        } message: { _ in
            Text(dashboard.title)
        }
        .confirmationDialog("Delete \(dashboard.title)?", isPresented: $confirmDelete) {
            Button("Delete dashboard", role: .destructive) { try? dashboards.delete(id, agent: nil) }
        } message: {
            Text("Its icon and its saved data are removed. Automations that post to it stop working.")
        }
    }

    // MARK: Back

    private var gate: DashboardBackGate { DashboardBackGate(canGoBack: view?.canGoBack == true) }

    /// The chevron of the Memory page, shown while the script says it can go back.
    @ViewBuilder private var backChevron: some View {
        if gate.showsChevron {
            Button { goBack() } label: { Image(systemName: "chevron.left").frame(width: 22, height: 22) }
                .buttonStyle(.borderless)
                .help(ShortcutKeys.label("dashboard.back").map { "Back (\($0))" } ?? "Back")
                .accessibilityLabel("Back")
        }
    }

    /// ⌘[ runs the script's `back(cx)` while it can go back. Without that it does nothing here.
    private var backShortcut: some View {
        Button("Back") { goBack() }.catalogShortcut("dashboard.back").disabled(!gate.fires(for: .commandBracket))
            .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
    }

    private func goBack() {
        guard gate.fires(for: .chevron) else { return }
        Task {
            guard let result = try? await dashboards.back(id) else { return }
            clickError = result.error.map { DashboardClickError(message: $0) }
        }
    }

    private func controls(_ dashboard: RemoteDashboard) -> some View {
        HStack(spacing: 8) {
            if let name = dashboard.hostName, view?.notice == nil {
                Text("Runs on \(name)").scaledFont(11).foregroundStyle(.secondary)
            }
            if let updated = view?.updated {
                Text("Updated \(updated.formatted(.relative(presentation: .named)))").scaledFont(11).foregroundStyle(.secondary)
            }
            Button { generation += 1 } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless).help("Run the dashboard again")
            Menu {
                Button { editing = id } label: { Label("Edit dashboard…", systemImage: "pencil") }
                Button { editCode() } label: { Label("Edit code…", systemImage: "doc.text") }
                Button { Task { await openApproval() } } label: { Label("Capabilities…", systemImage: "checkmark.shield") }
                hostMenu(dashboard)
                Divider()
                Button(role: .destructive) { confirmDelete = true } label: { Label("Delete dashboard…", systemImage: "trash") }
            } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .popover(isPresented: Binding(get: { editing == id }, set: { if !$0 { editing = nil } }), arrowEdge: .bottom) {
                    DashboardEditPopup(dashboards: dashboards, dashboard: dashboard, onClose: { editing = nil })
                }
        }
    }

    /// The Macs this dashboard can run on. Picking one moves it from the next sync and copies no data.
    @ViewBuilder private func hostMenu(_ dashboard: RemoteDashboard) -> some View {
        let choices = (try? dashboards.hostChoices(for: id)) ?? []
        if choices.count > 1 {
            Picker(selection: Binding(get: { dashboard.host ?? "" }, set: { node in
                do { try dashboards.setHost(id, node); clickError = nil } catch { clickError = DashboardClickError(message: error.localizedDescription) }
            })) {
                ForEach(choices) { choice in Text(choice.label).tag(choice.node) }
            } label: { Label("Host", systemImage: "desktopcomputer") }
        }
    }

    /// The host cannot be reached: this is the last view it logged, and taps do nothing.
    private func hostNotice(_ text: String) -> some View {
        Label(text, systemImage: "wifi.slash")
            .scaledFont(12).foregroundStyle(.secondary)
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.12)))
            .accessibilityIdentifier("dashboard-host-notice")
    }

    private func errorCard(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("This dashboard's code failed", systemImage: "exclamationmark.triangle.fill").scaledFont(13, weight: .semibold).foregroundStyle(.orange)
            Text(message).scaledFont(12, design: .monospaced).textSelection(.enabled)
            Text("Ask the pet to fix it, or edit the code.").scaledFont(11).foregroundStyle(.secondary)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.12)))
    }

    /// A failed click: one line, Dismiss, and a disclosure for the stack. A refused command or host also gets Approve, which adds
    /// only that command line or host to the dashboard's capabilities. The rest of the view stays below it.
    private func errorBanner(_ error: DashboardClickError) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(error.summary).scaledFont(12).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                Spacer(minLength: 8)
                if let need = error.need {
                    Button("Approve") { approve(need) }.buttonStyle(.borderedProminent).controlSize(.small)
                        .help("Allow this \(need.kind == .run ? "command" : "host") for this dashboard: \(need.value)")
                }
                Button("Dismiss") { clickError = nil }.controlSize(.small)
            }
            if let stack = error.stack {
                DisclosureGroup("Details", isExpanded: $showStack) {
                    Text(stack).scaledFont(11, design: .monospaced).foregroundStyle(.secondary)
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .scaledFont(11)
            }
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
    }

    private func approve(_ need: DashboardClickError.Need) {
        do {
            try dashboards.allow(id, need)
            clickError = nil
        } catch {
            clickError = DashboardClickError(message: error.localizedDescription)
        }
    }

    // MARK: Running

    private func reload() async {
        guard let current = try? await dashboards.view(id) else { return }
        view = current
        // Decided elsewhere, such as on the iPhone: nothing is left to ask here.
        if Self.closesApproval(current.dashboard) { showApproval = false }
        // The first time a dashboard that asks for something is opened, or after an edit adds a request, ask once.
        if current.dashboard.approval == "pending", !asked.contains(signature(current.dashboard)) {
            asked.insert(signature(current.dashboard))
            await openApproval()
        }
    }

    /// The approval sheet has nothing left to ask once no capability is pending.
    static func closesApproval(_ dashboard: RemoteDashboard) -> Bool { dashboard.approval != "pending" }

    private func signature(_ d: RemoteDashboard) -> String { d.capabilities.filter(\.isNew).map(\.kind).joined(separator: ",") + "|" + d.capabilities.map(\.kind).joined(separator: ",") }

    private func click(_ action: String) {
        Task { await run(DashboardClickRequest(id: id, handler: action)) }
    }

    /// A change or a submit of a text field. The queue calls this one at a time, so the script sees the texts in the order they were typed.
    private func send(_ event: DashboardValueEvent) async {
        await run(DashboardClickRequest(id: id, event: event))
    }

    private func run(_ request: DashboardClickRequest) async {
        // The saved view of a host that cannot be reached is read-only. Nothing is sent and nothing is queued.
        guard view?.notice == nil else { return }
        guard let result = try? await dashboards.click(request) else { return }
        clickError = result.error.map { DashboardClickError(message: $0) }
        showStack = false
        for effect in result.effects { perform(effect) }
    }

    private func answer(_ question: DashboardConfirm, yes: Bool) {
        view?.confirm = nil
        dashboards.answer(DashboardAnswerRequest(id: id, confirm: question.id, yes: yes))
    }

    private func perform(_ effect: RemoteDashboardEffect) {
        switch effect.kind {
        case "chat": onOpenChat()
        case "open":
            if let text = effect.value, let url = URL(string: text) { NSWorkspace.shared.open(url) }
        case "file":
            if let path = effect.value { DashboardFiles.open(path) }
        default: break
        }
    }

    private static let imageCache = DashboardImageCache()

    /// The picture of an `Image({ path })`, read from the dashboard's folder.
    private func localImage(_ path: String) -> Image? {
        guard let file = dashboards.imageFile(id, path: path), let image = Self.imageCache.image(at: file) else { return nil }
        return Image(nsImage: image)
    }

    private func editCode() {
        guard let file = dashboards.scriptFile(id) else { return }
        NSWorkspace.shared.open(file)
    }

    // MARK: Approval

    /// Approve or Deny. A dashboard another Mac runs sends the decision there, where it is saved, and the sheet closes when that
    /// Mac took it.
    private func decide(approving: Bool, _ dashboard: RemoteDashboard) {
        let tokens = Set(dashboard.pendingTokens)
        Task {
            do {
                if approving { try await dashboards.approveHosted(id, tokens: tokens) } else { try await dashboards.denyHosted(id, tokens: tokens) }
                showApproval = false
            } catch {
                clickError = DashboardClickError(message: error.localizedDescription)
                showApproval = false
            }
        }
    }

    private func openApproval() async {
        detail = try? dashboards.get(id)
        guard let detail else { return }
        // Nothing waits: show what the dashboard may do, not a request with no buttons.
        if detail.dashboard.approval == "pending" { showApproval = true } else { showCapabilities = true }
    }

    /// "Ask again": the dashboard waits for a decision as a new one does, and the request opens.
    private func askAgain() {
        do {
            try dashboards.resetApproval(id)
            showCapabilities = false
            Task { await reload() }
        } catch {
            clickError = DashboardClickError(message: error.localizedDescription)
            showCapabilities = false
        }
    }

    @ViewBuilder private func approvalSheet(_ dashboard: RemoteDashboard) -> some View {
        DashboardApprovalSheet(dashboard: dashboard, decidedBefore: detail?.decided ?? false, onApprove: {
            decide(approving: true, dashboard)
        }, onDeny: {
            decide(approving: false, dashboard)
        })
    }
}

/// What a dashboard nothing waits on may run, with Close and Ask again.
struct DashboardCapabilitiesSheet: View {
    let dashboard: RemoteDashboard
    let onAskAgain: () -> Void
    let onClose: () -> Void

    private var copy: DashboardCapabilitiesCopy { DashboardCapabilitiesCopy(dashboard) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(copy.title).scaledFont(15, weight: .semibold)
                Text(copy.status).scaledFont(12).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 0) {
                ForEach(Array(dashboard.capabilities.enumerated()), id: \.element.kind) { index, capability in
                    if index > 0 { Divider() }
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: DashboardApprovalSheet.symbol(capability.kind)).frame(width: 22).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(capability.title).scaledFont(13, weight: .semibold)
                            Text(capability.detail).scaledFont(12).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(10)
                }
            }
            .background(RoundedRectangle(cornerRadius: 10).fill(SharedTheme.card))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            HStack {
                Spacer()
                Button("Ask again", action: onAskAgain).accessibilityIdentifier("dashboard-ask-again")
                Button("Close", action: onClose).keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}

/// "Add dashboard X?" for a new dashboard, "Allow more for X?" when an edit asks for more. Every capability is listed, and the new
/// ones are marked, so the user sees what changes. Nothing the dashboard asks for runs before Approve.
struct DashboardApprovalSheet: View {
    let dashboard: RemoteDashboard
    /// The user decided on this dashboard before, so this is an edit.
    let decidedBefore: Bool
    let onApprove: () -> Void
    let onDeny: () -> Void

    private var copy: DashboardApprovalCopy { DashboardApprovalCopy(dashboard, decidedBefore: decidedBefore) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: dashboard.icon).font(.system(size: 22)).foregroundStyle(DashboardColors.color(dashboard.color))
                    .frame(width: 44, height: 44).background(RoundedRectangle(cornerRadius: 10).fill(DashboardColors.color(dashboard.color).opacity(0.15)))
                VStack(alignment: .leading, spacing: 3) {
                    Text(copy.title).scaledFont(15, weight: .semibold)
                    Text(copy.intro)
                        .scaledFont(12).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(spacing: 0) {
                ForEach(Array(dashboard.capabilities.enumerated()), id: \.element.kind) { index, capability in
                    if index > 0 { Divider() }
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: Self.symbol(capability.kind)).frame(width: 22).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(capability.title).scaledFont(13, weight: .semibold)
                                if capability.isNew { Text("New").scaledFont(10, weight: .bold).padding(.horizontal, 5).padding(.vertical, 1).background(Capsule().fill(Color.orange)).foregroundStyle(.black) }
                            }
                            Text(capability.detail).scaledFont(12).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(10)
                    .background(capability.isNew ? Color.orange.opacity(0.10) : Color.clear)
                }
            }
            .background(RoundedRectangle(cornerRadius: 10).fill(SharedTheme.card))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            HStack {
                Text(copy.denyLine)
                    .scaledFont(11).foregroundStyle(.secondary)
                Spacer()
                Button("Deny", action: onDeny).keyboardShortcut(.cancelAction)
                Button("Approve", action: onApprove).keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    static func symbol(_ kind: String) -> String {
        switch kind {
        case "run": return "terminal"
        case "network": return "network"
        case "read": return "externaldrive"
        case "write": return "pencil"
        case "prompt": return "bubble.left.and.text.bubble.right"
        default: return "questionmark"
        }
    }
}

/// The popover that edits a dashboard's name, icon and colour. The edits stay in the form until Done writes them in one call.
/// Cancel, Esc and a click outside drop them.
struct DashboardEditPopup: View {
    @ObservedObject var dashboards: DashboardsAPI
    let dashboard: RemoteDashboard
    let onClose: () -> Void

    @State private var form: DashboardEditForm
    @State private var query = ""
    @State private var error: String?
    @FocusState private var nameFocused: Bool

    init(dashboards: DashboardsAPI, dashboard: RemoteDashboard, onClose: @escaping () -> Void) {
        self.dashboards = dashboards
        self.dashboard = dashboard
        self.onClose = onClose
        _form = State(initialValue: DashboardEditForm(title: dashboard.title, icon: dashboard.icon, color: dashboard.color))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: form.icon).font(.system(size: 18)).foregroundStyle(DashboardColors.color(form.color))
                    .frame(width: 40, height: 40).background(RoundedRectangle(cornerRadius: 9).fill(DashboardColors.color(form.color).opacity(0.15)))
                VStack(alignment: .leading, spacing: 1) {
                    Text("Edit dashboard").scaledFont(13, weight: .semibold)
                    Text("Name, icon and colour").scaledFont(11).foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                TextField("Name", text: $form.title).textFieldStyle(.roundedBorder).scaledFont(13)
                    .focused($nameFocused).onSubmit(save).accessibilityIdentifier("dashboard-edit-name")
                if let error { Text(error).scaledFont(11).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            }
            TextField("Search symbols", text: $query).textFieldStyle(.roundedBorder).scaledFont(13)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if query.isEmpty {
                        header("Suggested")
                        grid(DashboardSymbols.suggested.map(\.symbol))
                        header("All symbols")
                    }
                    grid(DashboardSymbols.matching(query).map(\.symbol))
                    if !query.isEmpty && DashboardSymbols.matching(query).isEmpty { Text("No symbol matches").scaledFont(11).foregroundStyle(.secondary) }
                }
            }
            .frame(height: 210)
            header("Colour")
            HStack(spacing: 8) {
                ForEach(DashboardColors.names, id: \.self) { name in
                    Button { form.color = name } label: {
                        Circle().fill(DashboardColors.color(name)).frame(width: 18, height: 18)
                            .overlay(Circle().strokeBorder(Color.primary, lineWidth: form.color == name ? 2 : 0).padding(-3))
                    }
                    .buttonStyle(.plain).accessibilityLabel(name)
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { onClose() }.keyboardShortcut(.cancelAction)
                Button("Done") { save() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).disabled(!form.canSave)
            }
        }
        .padding(14).frame(width: 340)
        .onAppear { nameFocused = true }
        .onChange(of: form) { _, _ in error = nil }
    }

    private func header(_ text: String) -> some View {
        Text(text.uppercased()).scaledFont(10, weight: .semibold).foregroundStyle(.secondary)
    }

    private func grid(_ symbols: [String]) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(34), spacing: 6), count: 8), spacing: 6) {
            ForEach(symbols, id: \.self) { symbol in
                Button { form.icon = symbol } label: {
                    Image(systemName: symbol).font(.system(size: 14)).frame(width: 34, height: 34)
                        .background(RoundedRectangle(cornerRadius: 7).fill(form.icon == symbol ? Color.accentColor.opacity(0.28) : Color.primary.opacity(0.05)))
                }
                .buttonStyle(.plain).help(symbol).accessibilityLabel(symbol)
            }
        }
    }

    /// One call with the fields that changed. Nothing changed sends nothing. A refusal shows under the name and keeps the popover open.
    private func save() {
        guard form.canSave else { return }
        guard let change = form.change else { onClose(); return }
        do {
            try dashboards.setAppearance(id: dashboard.id, title: change.title, icon: change.icon, color: change.color)
            onClose()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// What a click on a file in a dashboard does. A document opens in its app. An application, a script or anything executable only
/// shows in Finder, so a dashboard cannot start a program by naming it.
enum DashboardFiles {
    static let revealOnly: Set<String> = ["app", "command", "sh", "zsh", "bash", "pkg", "dmg", "terminal", "workflow", "scpt", "action", "jar", "exe"]

    static func open(_ rawPath: String) {
        let path = (rawPath as NSString).expandingTildeInPath
        guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path) else { return }
        let url = URL(fileURLWithPath: path)
        if shouldOpen(path) { NSWorkspace.shared.open(url) } else { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    static func shouldOpen(_ path: String) -> Bool {
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &directory) else { return false }
        let ext = (path as NSString).pathExtension.lowercased()
        if revealOnly.contains(ext) { return false }
        if !directory.boolValue, FileManager.default.isExecutableFile(atPath: path) { return false }
        return true
    }
}

/// Calls `onBack` for the mouse's back button (button 4, `buttonNumber` 3) when `gate` allows it. A local monitor sees the click in this
/// app's windows only, and it is removed with the view.
private struct MouseBackButton: NSViewRepresentable {
    let gate: DashboardBackGate
    let onBack: () -> Void

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.gate = gate
        context.coordinator.onBack = onBack
        context.coordinator.attach(to: view)
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) { coordinator.detach() }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var gate = DashboardBackGate(canGoBack: false)
        var onBack: () -> Void = {}
        private var monitor: Any?

        func attach(to view: NSView) {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .otherMouseDown) { [weak self, weak view] event in
                guard let self else { return event }
                var gate = self.gate
                gate.isActivePage = view?.window != nil && event.window === view?.window
                guard gate.fires(for: .mouseButton(event.buttonNumber)) else { return event }
                self.onBack()
                return nil
            }
        }

        func detach() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}
