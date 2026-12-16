import AppKit
import IronPetCore
import SwiftUI

/// The Agent step's screens: the list of agents, optional Claude Code setup, optional built-in agent setup, and the two model pickers.
@MainActor
final class OnboardingAgentModel: ObservableObject {
    enum Screen { case pick, claude, builtin, models }

    @Published private(set) var screen = Screen.pick
    @Published private(set) var list: OnboardingAgentList?
    @Published var selected: ACPAgent?
    @Published private(set) var modelList = OnboardingModelList.loading
    @Published var choice: OnboardingAgentChoice?
    @Published private(set) var saveError: String?

    /// The setup controller used by the Claude onboarding screen. Overridden only by `--render-previews`.
    var claudeSetup: ClaudeAgentSetup = .shared

    /// The agents on this Mac, as `ACPProbe.installed` finds them.
    var installed: () async -> [ACPAgent] = { [] }
    /// The models an agent offers, read without a chat.
    var fetchModels: (ACPAgent) async -> [ChatModel]? = { _ in nil }
    var save: (OnboardingAgentChoice) async throws -> Void = { _ in }
    private var loadingModels: Task<Void, Never>?

    var isDetecting: Bool { list == nil }
    private var needsClaudeSetup: Bool { selected?.id == ClaudeAgent.id && list?.claudeInstallable != nil }

    /// A fixed state for `--render-previews`, so a screen renders without detecting or starting an agent.
    func loadPreview(installed: [ACPAgent], screen: Screen, models: OnboardingModelList = .loading,
                     chat: String? = nil, summary: String? = nil, hasClaudeDesktop: Bool = false,
                     claudeSetup: ClaudeAgentSetup? = nil) {
        let found = OnboardingAgentList(installed: installed, hasClaudeDesktop: hasClaudeDesktop)
        list = found
        selected = found.preselected
        self.screen = screen
        if let claudeSetup { self.claudeSetup = claudeSetup }
        modelList = models
        choice = OnboardingAgentChoice(agent: found.preselected, chatModel: chat, summaryModel: summary)
    }

    /// Looks for installed agents. Runs once, before the step shows its list.
    func detect() async {
        guard list == nil else { return }
        let found = OnboardingAgentList(installed: await installed())
        list = found
        if selected == nil { selected = found.preselected }
    }

    /// Continue on the list: built-in and uninstalled Claude Code have setup screens first; already-installed agents go straight to models.
    func confirmAgent() {
        guard let selected else { return }
        if selected.builtin { screen = .builtin }
        else if needsClaudeSetup { screen = .claude }
        else { showModels(of: selected) }
    }

    func showModels(of agent: ACPAgent) {
        screen = .models
        choice = OnboardingAgentChoice(agent: agent)
        modelList = .loading
        loadingModels?.cancel()
        loadingModels = Task { [weak self] in
            guard let self else { return }
            let result = await OnboardingModelList.load(for: agent, fetch: fetchModels)
            guard !Task.isCancelled else { return }
            modelList = result
            choice?.keep(only: result.models)
        }
    }

    /// Continue on whichever screen shows. Returns the line for the ready screen once the last screen has saved.
    func advance() async -> String? {
        switch screen {
        case .pick: confirmAgent(); return nil
        case .claude: if let selected { showModels(of: selected) }; return nil
        case .builtin: if let selected { showModels(of: selected) }; return nil
        case .models: return await finish()
        }
    }

    /// Back inside the step. False when the list is showing and Back leaves the step.
    func back() -> Bool {
        loadingModels?.cancel()
        switch screen {
        case .pick: return false
        case .claude, .builtin: screen = .pick
        case .models:
            if selected?.builtin == true { screen = .builtin }
            else if needsClaudeSetup { screen = .claude }
            else { screen = .pick }
        }
        return true
    }

    /// Saves the choice. Returns the line for the ready screen, or nil when saving failed and the error shows.
    func finish() async -> String? {
        guard let choice else { return nil }
        do {
            try await save(choice)
            saveError = nil
            return choice.answer(models: modelList.models)
        } catch {
            saveError = error.localizedDescription
            return nil
        }
    }
}

struct OnboardingAgentStep: View {
    @ObservedObject var model: OnboardingAgentModel
    let openSettings: (String) -> Void
    @ObservedObject private var settings = SettingsAPI.live

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch model.screen {
            case .pick: pick
            case .claude: OnboardingClaudeAgent(setup: model.claudeSetup)
            case .builtin: OnboardingBuiltinAgent(settings: settings)
            case .models: models
            }
        }
        .task { await model.detect() }
    }

    // MARK: List

    @ViewBuilder private var pick: some View {
        if let list = model.list {
            PetBubble { Text(list.petLine) }
            if list.hasDetected {
                sectionLabel("On this Mac")
                ForEach(list.detected) { agent in
                    row(agent, detail: "Uses your existing \(agent.name) sign-in.", badge: "Detected")
                }
                if let claude = list.claudeInstallable {
                    row(claude,
                        detail: list.hasClaudeDesktop
                            ? "Uses the same Claude subscription as Claude Desktop — no API key needed."
                            : "Downloads Claude Code and signs in with your Claude subscription — no API key needed.",
                        badge: list.hasClaudeDesktop ? "Matches Claude Desktop" : "Claude subscription")
                }
                row(list.builtin, detail: "I download a small agent and you add an API key for the AI model.", badge: "Only if you have nothing else")
            } else {
                if let claude = list.claudeInstallable {
                    row(claude,
                        detail: list.hasClaudeDesktop
                            ? "Uses the same Claude subscription as Claude Desktop — no API key needed. I'll download Claude Code and sign you in through your browser."
                            : "Have a Claude Pro, Max or Team subscription? No API key needed. I'll download Claude Code and sign you in through your browser.",
                        badge: list.hasClaudeDesktop ? "Matches Claude Desktop" : "No API key needed",
                        title: "Claude Code (Claude subscription)")
                }
                row(list.builtin,
                    detail: "I download a small agent and you add an API key for the AI model. Nothing else to install.",
                    badge: list.hasClaudeDesktop ? "Bring your own API key" : "Selected for you",
                    title: list.hasClaudeDesktop ? "Built-in agent (API key)" : "Built-in agent, no setup needed")
            }
            if !list.missing.isEmpty {
                sectionLabel("Not installed")
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible())], spacing: 10) {
                    ForEach(list.missing) { missingRow($0, showsHint: list.hasDetected) }
                }
                .padding(.leading, 40)
            }
            HStack {
                Label(list.hasDetected ? "You can switch agents any time in Settings, and add more for background work."
                                       : "Install one later and I'll offer to switch.", systemImage: "info.circle")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer()
                Button("+ Another ACP agent") { openSettings("general") }
                    .buttonStyle(.link).font(.system(size: 12.5))
            }
            .padding(.top, 4)
            .padding(.leading, 40)
        } else {
            PetBubble { Text("Let me look for an AI agent on this Mac.") }
            ProgressView().controlSize(.small).padding(.leading, 40)
        }
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(.secondary).padding(.leading, 40).padding(.top, 4)
    }

    private func row(_ agent: ACPAgent, detail: String, badge: String, title: String? = nil) -> some View {
        let isSelected = model.selected?.id == agent.id
        return Button { model.selected = agent } label: {
            HStack(spacing: 12) {
                AgentIconTile(agent: agent, size: 34)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(title ?? agent.name).font(.system(size: 13.5, weight: .semibold))
                        Text(badge).font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background((agent.builtin ? Color.accentColor : Color.green).opacity(0.16), in: Capsule())
                            .foregroundStyle(agent.builtin ? Color.accentColor : Color.green)
                    }
                    Text(detail).font(.system(size: 12.5)).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                }
                Spacer(minLength: 12)
                HStack(spacing: 6) {
                    Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    Text(isSelected ? "Selected" : "Use this").font(.system(size: 13))
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .overlay(Capsule().stroke(isSelected ? Color.accentColor : Color.primary.opacity(0.2)))
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .background(isSelected ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(isSelected ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: isSelected ? 1.5 : 1))
        }
        .buttonStyle(.plain)
        .padding(.leading, 40)
        .accessibilityLabel("\(title ?? agent.name), \(badge)")
        .accessibilityValue(isSelected ? "Selected" : "")
        .accessibilityIdentifier("onboarding.agent.\(agent.id)")
    }

    private func missingRow(_ agent: ACPAgent, showsHint: Bool) -> some View {
        HStack(spacing: 12) {
            AgentIconTile(agent: agent, size: 34)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(agent.name).font(.system(size: 13.5, weight: .semibold))
                    if showsHint { Text("Not installed").font(.system(size: 11)).padding(.horizontal, 7).padding(.vertical, 2).background(Color.primary.opacity(0.08), in: Capsule()) }
                }
                Text(showsHint ? "Install it, then pick it here or in Settings." : "Not installed").font(.system(size: 12.5))
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.06)))
        .opacity(0.55)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(agent.name), not installed")
        .accessibilityIdentifier("onboarding.agent.\(agent.id)")
    }

    // MARK: Models

    @ViewBuilder private var models: some View {
        if let choice = model.choice {
            let agent = choice.agent
            PetBubble { Text(modelsLine(agent)) }
            VStack(spacing: 0) {
                modelRow(agent, title: "Chat", detail: "The model for our conversations. Faster models reply sooner; stronger ones handle bigger tasks.",
                         selection: Binding(get: { model.choice?.chatModel }, set: { model.choice?.chatModel = $0 }), identifier: "onboarding.model.chat")
                Divider()
                modelRow(agent, title: "Meeting summaries",
                         detail: "Summarises meeting transcripts. Runs after each meeting; a smaller model is usually enough.",
                         selection: Binding(get: { model.choice?.summaryModel }, set: { model.choice?.summaryModel = $0 }), identifier: "onboarding.model.summary")
            }
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.08)))
            .padding(.leading, 40)
            HStack {
                Label(model.modelList == .unavailable ? "I couldn't read \(agent.name)'s model list. The list fills in after your first chat."
                                                      : "Change either one later in Settings.", systemImage: "info.circle")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer()
                Button("Use the agent's default for both") { model.choice?.useDefaults() }
                    .buttonStyle(.link).font(.system(size: 12.5))
                    .accessibilityIdentifier("onboarding.model.defaults")
            }
            .padding(.leading, 40)
            if let error = model.saveError {
                Text(error).font(.system(size: 12)).foregroundStyle(.red).padding(.leading, 40)
            }
        }
    }

    private func modelsLine(_ agent: ACPAgent) -> String {
        switch model.modelList {
        case .loading: "Let me ask \(agent.name) which models it offers."
        case .unavailable: "Which models should I use? I'll use \(agent.name)'s default for now."
        case .loaded(let list):
            "Which models should I use? \(agent.name) offers \(list.prefix(3).map(\.name).joined(separator: ", "))" + (list.count > 3 ? " and more." : ".")
        }
    }

    private func modelRow(_ agent: ACPAgent, title: String, detail: String, selection: Binding<String?>, identifier: String) -> some View {
        HStack(spacing: 14) {
            AgentIconTile(agent: agent, size: 34)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13.5, weight: .semibold))
                Text(detail).font(.system(size: 12.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            switch model.modelList {
            case .loading:
                ProgressView().controlSize(.small).frame(width: 190)
            case .unavailable, .loaded:
                Picker(title, selection: selection) {
                    Text("Default").tag(String?.none)
                    ForEach(model.modelList.models) { Text($0.name).tag(String?.some($0.id)) }
                }
                .labelsHidden().frame(width: 190)
                .accessibilityIdentifier(identifier)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 14)
    }
}

/// One-click Claude Code download and Claude subscription sign-in inside onboarding. Asks before downloading.
private struct OnboardingClaudeAgent: View {
    @ObservedObject var setup: ClaudeAgentSetup

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PetBubble { Text("Claude Code it is. Download it once, then sign in with your Claude subscription — no API key needed.") }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("1. Download Claude Code").font(.system(size: 13, weight: .semibold))
                    if setup.isReady {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                }
                ClaudeAgentStatus(setup: setup, idleText: downloadIntro)
                if !setup.isReady {
                    HStack(spacing: 10) {
                        Button(downloadButtonTitle) { Task { await setup.install() } }
                            .buttonStyle(.borderedProminent)
                            .pointerCursor()
                            .disabled(setup.isInstalling)
                            .accessibilityIdentifier("onboarding.claude.download")
                        if case .notInstalled = setup.state, let offer = setup.offer {
                            Text(offer.sizeDescription).font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.08)))
            .padding(.leading, 40)

            VStack(alignment: .leading, spacing: 8) {
                Text("2. Sign in with your Claude subscription").font(.system(size: 13, weight: .semibold))
                if setup.isReady {
                    ClaudeAuthControls(setup: setup, prominent: true, allowSignOut: false)
                } else {
                    Text("Finish the download above, then sign in with the same account you use for Claude Desktop or claude.ai.")
                        .font(.system(size: 12.5)).foregroundStyle(.secondary)
                }
                Label("Sign-in happens in your browser on claude.ai. ironpet never sees or stores your credentials.", systemImage: "lock")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.08)))
            .opacity(setup.isReady ? 1 : 0.7)
            .padding(.leading, 40)
        }
        .task {
            await setup.refresh()
            if setup.isReady {
                if case .unknown = setup.authState { await setup.refreshAuth() }
            } else if setup.offer == nil, case .notInstalled = setup.state {
                await setup.loadOffer()
            }
        }
    }

    private var downloadIntro: String {
        let size = setup.offer.map { " (\($0.sizeDescription))" } ?? ""
        return "Downloads Anthropic's official Claude Code binary\(size) from downloads.claude.ai, verifies its SHA-256 checksum and keeps it in ~/.ironpet/agents/claude."
    }

    private var downloadButtonTitle: String {
        if setup.isInstalling { return "Downloading…" }
        if case .failed = setup.state { return "Try again" }
        return "Download Claude Code"
    }
}

/// The built-in agent: its download starts at once and goes on while the user picks a provider and pastes a key or signs in with ChatGPT.
private struct OnboardingBuiltinAgent: View {
    @ObservedObject var settings: SettingsAPI
    @ObservedObject private var setup = BuiltinAgentSetup.shared
    @ObservedObject private var chatGPT = ChatGPTAccount.shared

    private var provider: BuiltinAgentProvider { BuiltinAgentProvider.resolve(settings.config.chat.builtinProvider) }
    private var openAIAuth: BuiltinOpenAIAuth { BuiltinOpenAIAuth.resolve(settings.config.chat.builtinOpenAIAuth) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PetBubble { Text("Built-in it is. I'm fetching it now, you can keep going while it downloads.") }
            BuiltinAgentStatus(setup: setup, idleText: "Waiting to start.")
                .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
                .padding(.leading, 40)
            PetBubble { Text("Which AI model should I use? Bring an API key, or sign in with your ChatGPT Plus or Pro subscription under OpenAI.") }
            Picker("Provider", selection: Binding(get: { provider }, set: { value in
                settings.update { $0.chat.builtinProvider = value.rawValue }
            })) {
                ForEach(BuiltinAgentProvider.allCases) { Text($0.displayName).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 360).padding(.leading, 40)
            if provider == .openai {
                Picker("OpenAI authentication", selection: Binding(get: { openAIAuth }, set: { value in
                    settings.update { $0.chat.builtinOpenAIAuth = value.rawValue }
                })) {
                    ForEach(BuiltinOpenAIAuth.allCases) { Text($0.displayName).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 360).padding(.leading, 40)
                .accessibilityIdentifier("onboarding.builtin.openaiAuth")
            }
            VStack(alignment: .leading, spacing: 8) {
                if provider == .openai && openAIAuth == .chatGPT {
                    Text("ChatGPT subscription (Plus or Pro)").font(.system(size: 12)).foregroundStyle(.secondary)
                    BuiltinChatGPTAuthControls(account: chatGPT, prominent: true, allowSignOut: true)
                    Label("Sign-in happens in your browser on openai.com. I keep your OAuth tokens in your macOS Keychain, never in a file.", systemImage: "lock")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                } else {
                    Text("\(provider.displayName) API key").font(.system(size: 12)).foregroundStyle(.secondary)
                    BuiltinKeyField(provider: provider)
                    if provider == .anthropic {
                        BuiltinAnthropicCreditsNote()
                    }
                    Label("I keep the key in your macOS Keychain, not in a file. Only the model provider ever sees it.", systemImage: "lock")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
            .padding(.leading, 40)
        }
        .task {
            setup.refresh()
            await setup.loadOffer()
            await chatGPT.loadCredential()
            if !setup.isReady, !setup.isInstalling { _ = await setup.install() }
        }
    }
}

/// A coloured tile with the agent's own mark. Agents without a mark of their own get the first letter.
struct AgentIconTile: View {
    let agent: ACPAgent
    var size: CGFloat = 34

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.26)
            .fill(AgentIcons.background(for: agent.id))
            .frame(width: size, height: size)
            .overlay {
                if agent.builtin {
                    Image(systemName: "sparkle").font(.system(size: size * 0.42, weight: .semibold)).foregroundStyle(.white)
                } else if let image = AgentIcons.image(for: agent.id) {
                    Image(nsImage: image).resizable().scaledToFit().padding(size * 0.2)
                } else {
                    Text(String(agent.name.prefix(1))).font(.system(size: size * 0.45, weight: .bold)).foregroundStyle(.white)
                }
            }
            .accessibilityHidden(true)
    }
}

/// The marks the Agent step shows, white on a coloured tile, kept in code so they need no bundle resource.
enum AgentIcons {
    static func background(for id: String) -> AnyShapeStyle {
        if id == BuiltinAgent.agent.id {
            return AnyShapeStyle(LinearGradient(colors: [.blue, .purple], startPoint: .topLeading, endPoint: .bottomTrailing))
        }
        switch id {
        case "claude": return AnyShapeStyle(Color(red: 0.85, green: 0.47, blue: 0.34))
        case "codex", "cursor": return AnyShapeStyle(Color(red: 0.07, green: 0.07, blue: 0.08))
        case "gemini": return AnyShapeStyle(Color(red: 0.36, green: 0.30, blue: 0.55))
        default: return AnyShapeStyle(Color.gray)
        }
    }

    private static let cache = NSCache<NSString, NSImage>()

    static func image(for id: String) -> NSImage? {
        if let cached = cache.object(forKey: id as NSString) { return cached }
        guard let svg = svgs[id], let image = NSImage(data: Data(svg.utf8)) else { return nil }
        cache.setObject(image, forKey: id as NSString)
        return image
    }

    private static let svgs: [String: String] = [
        "claude": ##"<svg fill="#ffffff" viewBox="0 0 24 24" xmlns="http://www.w3.org/2000/svg"><path d="m4.7144 15.9555 4.7174-2.6471.079-.2307-.079-.1275h-.2307l-.7893-.0486-2.6956-.0729-2.3375-.0971-2.2646-.1214-.5707-.1215-.5343-.7042.0546-.3522.4797-.3218.686.0608 1.5179.1032 2.2767.1578 1.6514.0972 2.4468.255h.3886l.0546-.1579-.1336-.0971-.1032-.0972L6.973 9.8356l-2.55-1.6879-1.3356-.9714-.7225-.4918-.3643-.4614-.1578-1.0078.6557-.7225.8803.0607.2246.0607.8925.686 1.9064 1.4754 2.4893 1.8336.3643.3035.1457-.1032.0182-.0728-.164-.2733-1.3539-2.4467-1.445-2.4893-.6435-1.032-.17-.6194c-.0607-.255-.1032-.4674-.1032-.7285L6.287.1335 6.6997 0l.9957.1336.419.3642.6192 1.4147 1.0018 2.2282 1.5543 3.0296.4553.8985.2429.8318.091.255h.1579v-.1457l.1275-1.706.2368-2.0947.2307-2.6957.0789-.7589.3764-.9107.7468-.4918.5828.2793.4797.686-.0668.4433-.2853 1.8517-.5586 2.9021-.3643 1.9429h.2125l.2429-.2429.9835-1.3053 1.6514-2.0643.7286-.8196.85-.9046.5464-.4311h1.0321l.759 1.1293-.34 1.1657-1.0625 1.3478-.8804 1.1414-1.2628 1.7-.7893 1.36.0729.1093.1882-.0183 2.8535-.607 1.5421-.2794 1.8396-.3157.8318.3886.091.3946-.3278.8075-1.967.4857-2.3072.4614-3.4364.8136-.0425.0304.0486.0607 1.5482.1457.6618.0364h1.621l3.0175.2247.7892.522.4736.6376-.079.4857-1.2142.6193-1.6393-.3886-3.825-.9107-1.3113-.3279h-.1822v.1093l1.0929 1.0686 2.0035 1.8092 2.5075 2.3314.1275.5768-.3218.4554-.34-.0486-2.2039-1.6575-.85-.7468-1.9246-1.621h-.1275v.17l.4432.6496 2.3436 3.5214.1214 1.0807-.17.3521-.6071.2125-.6679-.1214-1.3721-1.9246L14.38 17.959l-1.1414-1.9428-.1397.079-.674 7.2552-.3156.3703-.7286.2793-.6071-.4614-.3218-.7468.3218-1.4753.3886-1.9246.3157-1.53.2853-1.9004.17-.6314-.0121-.0425-.1397.0182-1.4328 1.9672-2.1796 2.9446-1.7243 1.8456-.4128.164-.7164-.3704.0667-.6618.4008-.5889 2.386-3.0357 1.4389-1.882.929-1.0868-.0062-.1579h-.0546l-6.3385 4.1164-1.1293.1457-.4857-.4554.0608-.7467.2307-.2429 1.9064-1.3114Z"/></svg>"##,
        "cursor": ##"<svg fill="#ffffff" viewBox="0 0 24 24" xmlns="http://www.w3.org/2000/svg"><path d="M11.503.131 1.891 5.678a.84.84 0 0 0-.42.726v11.188c0 .3.162.575.42.724l9.609 5.55a1 1 0 0 0 .998 0l9.61-5.55a.84.84 0 0 0 .42-.724V6.404a.84.84 0 0 0-.42-.726L12.497.131a1.01 1.01 0 0 0-.996 0M2.657 6.338h18.55c.263 0 .43.287.297.515L12.23 22.918c-.062.107-.229.064-.229-.06V12.335a.59.59 0 0 0-.295-.51l-9.11-5.257c-.109-.063-.064-.23.061-.23"/></svg>"##,
        "gemini": ##"<svg fill="#ffffff" viewBox="0 0 24 24" xmlns="http://www.w3.org/2000/svg"><path d="M11.04 19.32Q12 21.51 12 24q0-2.49.93-4.68.96-2.19 2.58-3.81t3.81-2.55Q21.51 12 24 12q-2.49 0-4.68-.93a12.3 12.3 0 0 1-3.81-2.58 12.3 12.3 0 0 1-2.58-3.81Q12 2.49 12 0q0 2.49-.96 4.68-.93 2.19-2.55 3.81a12.3 12.3 0 0 1-3.81 2.58Q2.49 12 0 12q2.49 0 4.68.96 2.19.93 3.81 2.55t2.55 3.81"/></svg>"##,
        "codex": ##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="29.487 29.964 121.035 119.954"><path fill="#ffffff" d="M75.91 73.628V62.232c0-.96.36-1.68 1.199-2.16l22.912-13.194c3.119-1.8 6.838-2.639 10.676-2.639 14.394 0 23.511 11.157 23.511 23.032 0 .839 0 1.799-.12 2.758l-23.752-13.914c-1.439-.84-2.879-.84-4.318 0L75.91 73.627Zm53.499 44.383v-27.23c0-1.68-.72-2.88-2.159-3.719L97.142 69.55l9.836-5.638c.839-.48 1.559-.48 2.399 0l22.912 13.195c6.598 3.839 11.035 11.995 11.035 19.912 0 9.116-5.397 17.513-13.915 20.992v.001Zm-60.577-23.99-9.836-5.758c-.84-.48-1.2-1.2-1.2-2.16v-26.39c0-12.834 9.837-22.55 23.152-22.55 5.039 0 9.716 1.679 13.676 4.678L70.993 55.516c-1.44.84-2.16 2.039-2.16 3.719v34.787-.002Zm21.173 12.234L75.91 98.339V81.546l14.095-7.917 14.094 7.917v16.793l-14.094 7.916Zm9.056 36.467c-5.038 0-9.716-1.68-13.675-4.678l23.631-13.676c1.439-.839 2.159-2.038 2.159-3.718V85.863l9.956 5.757c.84.48 1.2 1.2 1.2 2.16v26.389c0 12.835-9.957 22.552-23.27 22.552v.001Zm-28.43-26.75L47.72 102.778c-6.599-3.84-11.036-11.996-11.036-19.913 0-9.236 5.518-17.513 14.034-20.992v27.35c0 1.68.72 2.879 2.16 3.718l29.989 17.393-9.837 5.638c-.84.48-1.56.48-2.399 0Zm-1.318 19.673c-13.555 0-23.512-10.196-23.512-22.792 0-.959.12-1.919.24-2.879l23.63 13.675c1.44.84 2.88.84 4.32 0l30.108-17.392v11.395c0 .96-.361 1.68-1.2 2.16l-22.912 13.194c-3.119 1.8-6.837 2.639-10.675 2.639Zm29.748 14.274c14.515 0 26.63-10.316 29.39-23.991 13.434-3.479 22.071-16.074 22.071-28.91 0-8.396-3.598-16.553-10.076-22.43.6-2.52.96-5.039.96-7.557 0-17.153-13.915-29.99-29.989-29.99-3.239 0-6.358.48-9.477 1.56-5.398-5.278-12.835-8.637-20.992-8.637-14.515 0-26.63 10.316-29.39 23.991-13.434 3.48-22.07 16.074-22.07 28.91 0 8.396 3.598 16.553 10.075 22.431-.6 2.519-.96 5.038-.96 7.556 0 17.154 13.915 29.989 29.99 29.989 3.238 0 6.357-.479 9.476-1.559 5.397 5.278 12.835 8.637 20.992 8.637Z"/></svg>"##,
    ]
}
