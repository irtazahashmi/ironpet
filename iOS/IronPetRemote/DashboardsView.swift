import IronPetKit
import SwiftUI
import UIKit

/// The Dashboards section at the top of More: each dashboard with the icon and colour it has on the Mac, and its count.
struct DashboardsSection: View {
    let model: DashboardsModel

    var body: some View {
        if !model.dashboards.isEmpty {
            Section("Dashboards") {
                ForEach(model.dashboards) { dashboard in
                    NavigationLink(value: MoreDestination.dashboard(dashboard.id)) {
                        HStack {
                            Label { Text(dashboard.title) } icon: { Image(systemName: dashboard.icon).foregroundStyle(DashboardColors.color(dashboard.color)) }
                            Spacer()
                            if dashboard.approval == "pending" {
                                Label("Needs approval", systemImage: SharedSymbols.approval).labelStyle(.iconOnly).foregroundStyle(.orange)
                                    .accessibilityLabel("Waiting for your approval").accessibilityIdentifier("dashboard-pending-\(dashboard.id)")
                            } else if let count = dashboard.count { Text("\(count)").foregroundStyle(.secondary) }
                        }
                    }
                    .accessibilityIdentifier("dashboard-\(dashboard.id)")
                }
            }
            .listRowBackground(SharedTheme.card)
        }
    }
}

/// One dashboard, drawn from the tree the Mac built. "…" holds Edit dashboard and Capabilities.
struct DashboardDetailView: View {
    let list: DashboardsModel
    /// The view owns its model. The parent builds this view again on every change elsewhere in the app, and a model passed in would be a new, unloaded one each time.
    @State private var model: DashboardViewModel
    @State private var editing = false
    @State private var showingCapabilities = false
    @Environment(\.scenePhase) private var scenePhase

    init(list: DashboardsModel, id: String, makeModel: (String) -> DashboardViewModel) {
        self.list = list
        _model = State(initialValue: makeModel(id))
    }

    @Environment(\.terminalChannelFactory) private var terminalChannel

    private var dashboard: RemoteDashboard? { Self.shownDashboard(list: list, model: model) }

    /// The dashboard the page, the title and the Capabilities sheet read. The list row wins, except when the list is the phone's synced
    /// copy (no approval state in it) and the host answered this page: then the host's own view is the one that knows what is pending.
    static func shownDashboard(list: DashboardsModel, model: DashboardViewModel) -> RemoteDashboard? {
        if list.showsLocal, !model.showsLocal, let live = model.view?.dashboard { return live }
        return list.dashboards.first { $0.id == model.id } ?? model.view?.dashboard
    }

    /// The approval card shows for a pending dashboard the host answered. A saved copy never shows it.
    static func showsApprovalCard(list: DashboardsModel, model: DashboardViewModel) -> Bool {
        guard let dashboard = shownDashboard(list: list, model: model) else { return false }
        return dashboard.approval == "pending" && !model.showsLocal
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let dashboard, Self.showsApprovalCard(list: list, model: model) {
                    DashboardApprovalCard(list: list, dashboard: dashboard, reachable: model.network.failingSince == nil,
                                          onDecided: { await model.reload() })
                }
                if let notice = model.hostNotice {
                    DashboardOfflineLine(updated: model.view?.updated, hostNotice: notice)
                } else if model.showsLocal {
                    DashboardOfflineLine(updated: model.view?.updated)
                }
                if let error = model.view?.error {
                    if model.showsLocal {
                        Label(error, systemImage: "tray").foregroundStyle(.secondary).font(.footnote).accessibilityIdentifier("dashboard-no-saved-view")
                    } else {
                        Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.footnote)
                    }
                } else if let root = model.view?.root {
                    DashboardNodeView(node: root, lazyColumn: true) { handler in Task { await model.tap(handler) } }
                        .onDashboardValue { event in model.values.enqueue(event) { await model.tap($0) } }
                        .environment(\.dashboardLazyLists, true)
                        .environment(\.dashboardMarkdown) { AnyView(MarkdownBody(text: $0)) }
                        .environment(\.dashboardTerminal) { [id = model.id, client = model.client, channel = terminalChannel] node in
                            AnyView(PhoneTerminalCard(dashboard: id, node: node, client: client, makeChannel: channel))
                        }
                } else if model.loaded {
                    ContentUnavailableView("Nothing to show", systemImage: "square.grid.2x2")
                } else {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
                }
                if let notice = model.notice { Text(notice).font(.footnote).foregroundStyle(.orange) }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle(dashboard?.title ?? "Dashboard")
        .navigationBarTitleDisplayMode(.inline)
        .themedScreen()
        .refreshable { await model.refresh() }
        // While the script can go back, the system back button and the edge swipe run its `back(cx)` and the screen stays open.
        .navigationBarBackButtonHidden(model.canGoBack)
        .background { DashboardEdgeBack(enabled: model.canGoBack) { Task { await model.back() } } }
        .toolbar {
            if model.canGoBack {
                ToolbarItem(placement: .topBarLeading) {
                    Button { Task { await model.back() } } label: { Label("Back", systemImage: "chevron.left") }
                        .accessibilityIdentifier("dashboard-back")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button { editing = true } label: { Label("Edit dashboard", systemImage: "pencil") }.accessibilityIdentifier("dashboard-edit").disabled(model.showsLocal)
                    Button { showingCapabilities = true } label: { Label("Capabilities", systemImage: "checkmark.shield") }.accessibilityIdentifier("dashboard-capabilities").disabled(model.showsLocal)
                } label: { Image(systemName: "ellipsis.circle") }
                    .accessibilityIdentifier("dashboard-menu")
            }
        }
        .alert(model.view?.confirm?.text ?? "", isPresented: Binding(get: { model.view?.confirm != nil && !model.showsLocal }, set: { _ in }),
               presenting: model.view?.confirm) { question in
            Button("OK") { Task { await model.answer(question, yes: true) } }
            Button("Cancel", role: .cancel) { Task { await model.answer(question, yes: false) } }
        } message: { _ in
            Text(dashboard?.title ?? "")
        }
        .sheet(isPresented: $editing) { if let dashboard { DashboardEditSheet(list: list, dashboard: dashboard) } }
        .sheet(isPresented: $showingCapabilities) { if let dashboard { DashboardCapabilitiesSheet(dashboard: dashboard) } }
        .task { model.start() }
        .onDisappear { model.stop() }
        // A class dashboard's instance lives only while the screen is in front. Going to the background closes it, coming back opens a new one.
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { model.stop() } else if phase == .active { model.start() }
        }
    }
}

/// Says the view is the Mac's last one, with when the Mac rendered it. Shown while the Mac is not reachable.
struct DashboardOfflineLine: View {
    let updated: Date?
    /// "Runs on <name>, not reachable". Without it the line names "your Mac", for a dashboard whose host is not known.
    var hostNotice: String?

    var body: some View {
        Label { Text(text) } icon: { Image(systemName: "wifi.slash") }
            .font(.footnote).foregroundStyle(.secondary)
            .accessibilityIdentifier("dashboard-last-updated")
    }

    private var text: String {
        if let hostNotice {
            guard let updated else { return "\(hostNotice). Read only." }
            return "\(hostNotice). Last updated \(updated.formatted(date: .abbreviated, time: .shortened)), read only."
        }
        guard let updated else { return "Your Mac is not reachable. Read only." }
        return "Last updated \(updated.formatted(date: .abbreviated, time: .shortened)). Your Mac is not reachable, so this is read only."
    }
}

/// What a dashboard asks for and has not been allowed yet, with Approve and Deny. It lists every capability the Mac's sheet lists,
/// the new ones marked, and sends back the token list it shows, so the Mac approves exactly this. Without the Mac there is nothing to
/// decide on, so the card reads as a note.
struct DashboardApprovalCard: View {
    let list: DashboardsModel
    let dashboard: RemoteDashboard
    let reachable: Bool
    /// Runs after Approve or Deny returned, so the page reads the host's new state.
    var onDecided: () async -> Void = {}
    @State private var deciding = false

    private var copy: DashboardApprovalCopy { DashboardApprovalCopy(dashboard, decidedBefore: dashboard.decided) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(copy.title, systemImage: SharedSymbols.approval)
                .font(.headline).foregroundStyle(.orange).accessibilityIdentifier("dashboard-approval-title")
            Text(copy.intro)
                .font(.footnote).foregroundStyle(.secondary)
            ForEach(dashboard.capabilities) { capability in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(capability.title).font(.subheadline.weight(.semibold))
                        if capability.isNew { Text("New").font(.caption2.bold()).padding(.horizontal, 5).background(Capsule().fill(.orange)).foregroundStyle(.black) }
                    }
                    Text(capability.detail).font(.footnote.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
                .accessibilityElement(children: .combine)
            }
            if dashboard.canDecide && reachable {
                Text(copy.denyLine).font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button(role: .cancel) { decide { await list.deny(dashboard); await onDecided() } } label: { Text("Deny").frame(maxWidth: .infinity) }
                        .buttonStyle(.bordered).accessibilityIdentifier("dashboard-deny")
                    Button { decide { await list.approve(dashboard); await onDecided() } } label: { Text("Approve").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent).accessibilityIdentifier("dashboard-approve")
                }
                .disabled(deciding)
            } else {
                Label(reachable ? "This Mac does not send the list to decide on. Update ironpet on the Mac, or approve there."
                      : "Your Mac is not reachable. Approve it here once the Mac is back, or on the Mac.", systemImage: "wifi.slash")
                    .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("dashboard-approval-readonly")
            }
            if let notice = list.decisionNotice { Text(notice).font(.footnote).foregroundStyle(.orange).accessibilityIdentifier("dashboard-approval-notice") }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(SharedTheme.card))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("dashboard-approval")
    }

    private func decide(_ work: @escaping () async -> Void) {
        deciding = true
        Task { await work(); deciding = false }
    }
}

/// The capabilities a dashboard declares, read only. A pending request is decided in the card on the dashboard.
struct DashboardCapabilitiesSheet: View {
    let dashboard: RemoteDashboard
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if dashboard.capabilities.isEmpty {
                    Text("This dashboard asks for no capabilities. It only shows its own data.").foregroundStyle(.secondary)
                }
                ForEach(dashboard.capabilities) { capability in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(capability.title).font(.headline)
                            if capability.isNew { Text("New").font(.caption2.bold()).padding(.horizontal, 5).background(Capsule().fill(.orange)).foregroundStyle(.black) }
                        }
                        Text(capability.detail).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if dashboard.approval == "pending" {
                    Section { Text("Some of these wait for your approval. Until you approve them, they do not run.") }
                }
            }
            .navigationTitle(dashboard.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

/// Edits a dashboard's name, icon and colour. Nothing leaves the phone until Done, which sends one request to the Mac and closes the
/// sheet when the Mac took it. Cancel and a swipe down drop the edits.
struct DashboardEditSheet: View {
    let list: DashboardsModel
    let dashboard: RemoteDashboard
    @Environment(\.dismiss) private var dismiss
    @State private var form: DashboardEditForm
    @State private var query = ""
    @State private var saving = false

    init(list: DashboardsModel, dashboard: RemoteDashboard) {
        self.list = list
        self.dashboard = dashboard
        _form = State(initialValue: DashboardEditForm(title: dashboard.title, icon: dashboard.icon, color: dashboard.color))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    TextField("Name", text: $form.title).textFieldStyle(.roundedBorder).accessibilityIdentifier("dashboard-edit-name")
                    if let error = list.errorMessage { Text(error).font(.footnote).foregroundStyle(.red) }
                    HStack(spacing: 10) {
                        ForEach(DashboardColors.names, id: \.self) { name in
                            Button { form.color = name } label: {
                                Circle().fill(DashboardColors.color(name)).frame(width: 26, height: 26)
                                    .overlay(Circle().strokeBorder(Color.primary, lineWidth: form.color == name ? 2 : 0).padding(-3))
                            }
                            .accessibilityLabel(name)
                        }
                    }
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 6), spacing: 8) {
                        ForEach(DashboardSymbols.matching(query).map(\.symbol), id: \.self) { symbol in
                            Button { form.icon = symbol } label: {
                                Image(systemName: symbol).font(.title3).frame(maxWidth: .infinity, minHeight: 44)
                                    .background(RoundedRectangle(cornerRadius: 9).fill(form.icon == symbol ? Color.accentColor.opacity(0.28) : Color.primary.opacity(0.06)))
                            }
                            .buttonStyle(.plain).accessibilityLabel(symbol).accessibilityIdentifier("dashboard-icon-\(symbol)")
                        }
                    }
                }
                .padding(16)
            }
            .searchable(text: $query, prompt: "Search symbols")
            .navigationTitle("Edit dashboard")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { Task { await save() } }.disabled(!form.canSave || saving) }
            }
        }
    }

    private func save() async {
        guard let change = form.change else { dismiss(); return }
        saving = true
        defer { saving = false }
        if await list.setAppearance(dashboard, title: change.title, icon: change.icon, color: change.color) { dismiss() }
    }
}

/// Hiding the back button turns the system's edge swipe off. While `enabled`, this puts a left-edge pan on the navigation controller's
/// view that calls `onBack`, so the swipe still goes back one step in the dashboard instead of leaving it. It is removed when `enabled`
/// turns false or the screen goes away, and the system's own swipe is back.
struct DashboardEdgeBack: UIViewRepresentable {
    let enabled: Bool
    let onBack: () -> Void

    func makeUIView(context: Context) -> UIView { UIView(frame: .zero) }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.onBack = onBack
        context.coordinator.update(enabled: enabled, from: view)
    }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) { coordinator.update(enabled: false, from: view) }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator: NSObject {
        var onBack: () -> Void = {}
        private var recognizer: UIScreenEdgePanGestureRecognizer?

        func update(enabled: Bool, from view: UIView) {
            if !enabled {
                if let recognizer { recognizer.view?.removeGestureRecognizer(recognizer) }
                recognizer = nil
                return
            }
            // The view may not be in a window yet. The next update finds the navigation controller.
            guard recognizer == nil, let target = Self.navigationView(of: view) else { return }
            let pan = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(pan(_:)))
            pan.edges = .left
            target.addGestureRecognizer(pan)
            recognizer = pan
        }

        private static func navigationView(of view: UIView) -> UIView? {
            var responder: UIResponder? = view
            while let next = responder?.next {
                if let controller = next as? UINavigationController { return controller.view }
                responder = next
            }
            return nil
        }

        @objc private func pan(_ gesture: UIScreenEdgePanGestureRecognizer) {
            guard gesture.state == .ended, let view = gesture.view else { return }
            // A swipe that went far enough or was flicked, like the system's.
            let travel = gesture.translation(in: view).x
            if travel > view.bounds.width * 0.25 || gesture.velocity(in: view).x > 600 { onBack() }
        }
    }
}
