import AppKit
import IronPetCore
import SwiftUI

/// The screen step of onboarding. Retention and excluded apps go straight to `Config.screenCapture`, so Settings shows the
/// same values. The two switches are written only after every permission they need is granted. Until then nothing is
/// enabled, so the capture service stays idle and macOS asks nothing, and Skip leaves screen memory off.
@MainActor
final class ScreenStepModel: ObservableObject {
    @MainActor struct Dependencies {
        var read: () -> Config.ScreenCapture = { SettingsAPI.live.config.screenCapture }
        var write: (@escaping (inout Config.ScreenCapture) -> Void) -> Void = { change in SettingsAPI.live.update { change(&$0.screenCapture) } }
        var isGranted: (ScreenPermission) -> Bool = { permission in
            switch permission {
            case .accessibility: AXIsProcessTrusted()
            case .screenRecording: CGPreflightScreenCaptureAccess()
            }
        }
        /// Registers IronPet in the permission's list so the user can switch it on there.
        var request: (ScreenPermission) -> Void = { permission in
            switch permission {
            case .accessibility: _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": false] as CFDictionary)
            case .screenRecording: _ = CGRequestScreenCaptureAccess()
            }
        }
        var open: (URL) -> Void = { NSWorkspace.shared.open($0) }
    }

    @Published var choices: ScreenStepChoices
    /// Set while the permissions are being walked.
    @Published private(set) var walk: ScreenPermissionWalk?
    /// Called with the summary line once the step is complete (permissions granted, or screen memory left off).
    var onDone: (String) -> Void = { _ in }

    private let deps: Dependencies
    private var timer: Timer?
    private var opened: ScreenPermission?

    init(dependencies: Dependencies? = nil) {
        let deps = dependencies ?? Dependencies()
        self.deps = deps
        // Only the retention and exclusions are carried over. Capture starts off in this step whatever config.json says.
        var start = ScreenStepChoices(deps.read())
        start.remember = false
        start.readImages = false
        choices = start
    }

    deinit { timer?.invalidate() }

    var isWalking: Bool { walk != nil }
    var isComplete: Bool { walk?.isComplete == true }

    func setRetention(_ days: Int) {
        choices.retentionDays = days
        deps.write { $0.retentionDays = days }
    }

    func exclude(_ entry: String) {
        choices.exclude(entry)
        let excluded = choices.excludedApps
        deps.write { $0.excludedApps = excluded }
    }

    func removeExcluded(_ entry: String) {
        choices.excludedApps.removeAll { $0 == entry }
        let excluded = choices.excludedApps
        deps.write { $0.excludedApps = excluded }
    }

    /// The primary button. With the switch off the step is answered "Off". With it on, the walk starts.
    func confirm() {
        guard choices.remember else {
            onDone(choices.summary)
            return
        }
        var walk = ScreenPermissionWalk(choices.permissions)
        walk.refresh(isGranted: deps.isGranted)
        self.walk = walk
        advance()
        if !walk.isComplete { startPolling() }
    }

    /// Stops the timer but keeps the walk on screen. Preview rendering uses it so the timer does not outlive the render.
    func cancelPolling() {
        timer?.invalidate()
        timer = nil
    }

    /// Leaves the walk and keeps the permissions already granted. Used by Back, Skip and closing the window.
    func cancel() {
        timer?.invalidate()
        timer = nil
        walk = nil
        opened = nil
    }

    /// Opens the page for the current permission again, for a user who closed it.
    func reopen() {
        guard let current = walk?.current else { return }
        deps.request(current)
        deps.open(URL(string: current.settingsURL)!)
    }

    func poll() {
        guard var walk else { return }
        walk.refresh(isGranted: deps.isGranted)
        self.walk = walk
        advance()
    }

    /// Opens the page of the permission that is current now, once, or finishes when none is left.
    private func advance() {
        guard let walk else { return }
        if let current = walk.current {
            guard opened != current else { return }
            opened = current
            deps.request(current)
            deps.open(URL(string: current.settingsURL)!)
        } else {
            timer?.invalidate()
            timer = nil
            let choices = self.choices
            deps.write { $0.enabled = true; $0.ocr = choices.readImages }
            onDone(choices.summary)
        }
    }

    private func startPolling() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }
}

struct ScreenStepView: View {
    @ObservedObject var model: ScreenStepModel
    @State private var addText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.isWalking { permissions } else { choose }
        }
    }

    private var choose: some View {
        VStack(alignment: .leading, spacing: 10) {
            PetBubble { Text("Want me to remember what's on your screen? Then I can find things you saw, even when you forgot where.") }
            HStack(alignment: .top, spacing: 10) {
                infoCard("What it does", icon: "magnifyingglass", tint: .accentColor,
                         "I read the text of the window you're using, through Accessibility. Later you or your agents can ask \"what was that error I saw this morning?\"")
                infoCard("What stays private", icon: "lock.shield", tint: .green,
                         "Kept redacted in IronPet's database on this Mac, never uploaded. Deleted after \(model.choices.retentionDays) days. Password managers are never read.")
            }
            .padding(.leading, 40)
            VStack(spacing: 0) {
                toggleRow("Remember my screen", "Needs the Accessibility permission. Off until you turn it on.", isOn: $model.choices.remember, id: "remember", bold: true)
                Divider()
                toggleRow("Also read text from images", "When a window has no text, I take a screenshot and read it on this Mac. The image is never saved. Needs Screen Recording.",
                          isOn: $model.choices.readImages, id: "images", bold: false)
                    .disabled(!model.choices.remember)
                Divider()
                HStack {
                    Text("Keep captures for")
                    Spacer()
                    Picker("Keep captures for", selection: Binding(get: { model.choices.retentionDays }, set: { model.setRetention($0) })) {
                        ForEach(retentionOptions, id: \.self) { Text("\($0) days").tag($0) }
                    }
                    .labelsHidden().fixedSize()
                    .accessibilityIdentifier("onboarding.screen.retention")
                }
                .padding(14)
                Divider()
                excluded
            }
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.08)))
            .padding(.leading, 40)
        }
    }

    /// The saved retention is always listed, so a value set in Settings shows as it is.
    private var retentionOptions: [Int] { Array(Set(ScreenStepChoices.retentionOptions + [model.choices.retentionDays])).sorted() }

    private var excluded: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Excluded apps")
                Spacer()
                Menu("Add app") {
                    ForEach(excludableApps, id: \.bundleId) { app in Button(app.name) { model.exclude(app.bundleId) } }
                }
                .fixedSize().disabled(excludableApps.isEmpty)
                .accessibilityIdentifier("onboarding.screen.addApp")
            }
            HStack(spacing: 6) {
                Label("Password managers (always)", systemImage: "lock.fill").font(.callout)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Color.primary.opacity(0.08), in: Capsule())
                ForEach(model.choices.excludedApps, id: \.self) { entry in
                    HStack(spacing: 4) {
                        Text(name(of: entry)).font(.callout)
                        Button { model.removeExcluded(entry) } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).help("Capture this app again")
                    }
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Color.primary.opacity(0.08), in: Capsule())
                }
            }
        }
        .padding(14)
    }

    private var excludableApps: [(bundleId: String, name: String)] {
        NSWorkspace.shared.runningApplications
            .compactMap { app -> (bundleId: String, name: String)? in
                guard app.activationPolicy == .regular, let id = app.bundleIdentifier, id != Bundle.main.bundleIdentifier,
                      !model.choices.excludedApps.contains(id) else { return nil }
                return (id, app.localizedName ?? id)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func name(of entry: String) -> String {
        NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == entry }?.localizedName ?? entry
    }

    private var permissions: some View {
        let walk = model.walk
        return VStack(alignment: .leading, spacing: 10) {
            PetBubble { Text("macOS needs your OK first. Switch me on in System Settings and I'll notice by myself.") }
            if let current = walk?.current {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Allow IronPet in System Settings").fontWeight(.semibold)
                            Text("Privacy & Security, \(current.title), then switch IronPet on.").font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Open System Settings") { model.reopen() }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("onboarding.screen.openSettings")
                    }
                    Divider()
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Waiting for permission…").foregroundStyle(.secondary)
                    }
                    .accessibilityIdentifier("onboarding.screen.waiting")
                }
                .padding(14)
                .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.accentColor, lineWidth: 1.5))
                .padding(.leading, 40)
            }
            VStack(spacing: 0) {
                ForEach(Array((walk?.permissions ?? []).enumerated()), id: \.element) { offset, permission in
                    if offset > 0 { Divider() }
                    permissionRow(permission, granted: walk?.granted.contains(permission) == true)
                }
            }
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.08)))
            .padding(.leading, 40)
        }
    }

    private func permissionRow(_ permission: ScreenPermission, granted: Bool) -> some View {
        HStack(spacing: 12) {
            if granted { Image(systemName: "checkmark").foregroundStyle(.green) } else { Image(systemName: "circle.dotted").foregroundStyle(.secondary) }
            VStack(alignment: .leading, spacing: 2) {
                Text(permission.title)
                Text(granted ? (permission == .accessibility ? "Granted. I can read window text now." : "Granted. I can read text from images now.")
                             : (permission == .accessibility ? "Needed to read the text of the window you're using."
                                                              : "Only for reading text from images. System Settings, Privacy & Security, Screen Recording."))
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Text(granted ? "Granted" : "Pending").font(.caption.weight(.semibold))
                .padding(.horizontal, 8).padding(.vertical, 2)
                .foregroundStyle(granted ? Color.green : Color.orange)
                .background((granted ? Color.green : Color.orange).opacity(0.15), in: RoundedRectangle(cornerRadius: 5))
        }
        .padding(14)
        .accessibilityIdentifier("onboarding.screen.permission.\(permission.rawValue)")
    }

    private func infoCard(_ title: String, icon: String, tint: Color, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label { Text(title).fontWeight(.semibold) } icon: { Image(systemName: icon).foregroundStyle(tint) }
            Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.08)))
    }

    private func toggleRow(_ title: String, _ detail: String, isOn: Binding<Bool>, id: String, bold: Bool) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(bold ? .semibold : .regular)
                Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Toggle(title, isOn: isOn).labelsHidden().toggleStyle(.switch)
                .accessibilityIdentifier("onboarding.screen.\(id)")
        }
        .padding(14)
    }
}
