import IronPetKit
import IronPetCore
import SwiftUI

/// The two ways to get voice in the onboarding step.
enum VoiceChoice: Equatable {
    case onDevice, api
}

extension OnDeviceVoiceModels {
    /// The two downloads as the one status the ready screen words.
    var onboardingStatus: OnDeviceVoiceStatus {
        if Kind.allCases.contains(where: { if case .failed = state($0) { return true } else { return false } }) { return .failed }
        if isReady { return .ready }
        return isDownloading ? .downloading(fraction: overallFraction) : .failed
    }
}

// MARK: - Actions

extension OnboardingModel {
    /// The choice the saved answer records, so Back and a restart show the step as the user left it.
    static func confirmedVoice(_ flow: OnboardingFlow) -> VoiceChoice? {
        let answer = flow.answer(for: .voice)
        if answer == OnboardingVoice.onDeviceAnswer { return .onDevice }
        return OnboardingVoice.isAPIAnswer(answer) ? .api : nil
    }

    var voiceConfirmed: VoiceChoice? { Self.confirmedVoice(flow) }

    /// The primary button of the first screen: starts the download, or checks the API and moves on.
    func confirmVoice() {
        switch voiceSelection {
        case .onDevice: startOnDeviceVoice()
        case .api: confirmAPI()
        case nil: break
        }
    }

    /// Records the choice and starts both downloads. The user stays on the step to watch them and may continue at any time.
    private func startOnDeviceVoice() {
        guard OnDeviceVoiceModels.isSupported else { return }
        if voiceBeforeChoice == nil { voiceBeforeChoice = SettingsAPI.live.config.voice }
        SettingsAPI.live.update {
            $0.voice.provider = .onDevice
            $0.voice.enabled = true
        }
        voiceModels.downloadAll()
        answer(OnboardingVoice.onDeviceAnswer)
    }

    /// Sends the API one quiet clip. Nothing is stored unless it accepts the clip, so a wrong key never reaches the Keychain.
    private func confirmAPI() {
        guard !apiChecking else { return }
        apiError = nil
        let text = apiURL
        let key = apiKey
        let url = OnboardingVoice.parseBaseURL(text)
        let known = url.flatMap(OnboardingVoice.models(for:))
        let transcriptionModel = known?.transcription ?? SettingsAPI.live.config.voice.model
        apiChecking = true
        Task { [weak self, voiceCheck] in
            let failure = await voiceCheck.run(baseURL: text, model: transcriptionModel, apiKey: key)
            guard let self else { return }
            apiChecking = false
            // The user may have pressed Skip or Back while the check ran. Then nothing is saved and the step does not move.
            guard flow.current == .voice else { return }
            if let failure { apiError = failure; return }
            guard let url else { return }
            let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedKey.isEmpty, !voiceKey.save(trimmedKey) {
                apiError = "Could not save the key to the Keychain."
                return
            }
            voiceModels.cancel()
            SettingsAPI.live.update {
                $0.voice.provider = .server
                $0.voice.enabled = true
                $0.voice.baseUrl = url.absoluteString
                if let known {
                    $0.voice.model = known.transcription
                    $0.speech.model = known.speech
                    $0.speech.voice = known.voice
                }
            }
            apiKey = ""
            answer(OnboardingVoice.apiAnswer(baseURL: url))
            next()
        }
    }

    /// "Not now" while downloading: stops the download and puts the voice settings back as they were.
    func declineOnDeviceVoice() {
        voiceModels.cancel()
        if let before = voiceBeforeChoice { SettingsAPI.live.update { $0.voice = before } }
        voiceBeforeChoice = nil
        voiceSelection = nil
        skip()
    }

    /// Plays one line with the downloaded voice.
    func tryVoice(name: String) {
        guard !tryingVoice else { return }
        tryingVoice = true
        tryError = nil
        Task { [weak self] in
            guard let self else { return }
            do {
                try await previewVoice("Hi, I'm \(name). This is my voice, and it runs on your Mac.")
            } catch is CancellationError {
            } catch {
                tryError = error.localizedDescription
            }
            tryingVoice = false
        }
    }
}

// MARK: - Views

struct OnboardingVoiceStep: View {
    @ObservedObject var model: OnboardingModel
    @ObservedObject var models: OnDeviceVoiceModels
    @ObservedObject private var settings = SettingsAPI.live
    @FocusState private var focus: Field?

    private enum Field { case url, key }

    var body: some View {
        content.onAppear { models.refresh() }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            PetBubble { Text("Want to talk to me? I can listen when you hold a shortcut and answer out loud.") }
            if model.voiceConfirmed == .onDevice {
                HStack { Spacer(); OnboardingUserBubble(text: "On this Mac (private, works offline)") }
                PetBubble { Text("Downloading my ears and my voice. This runs in the background, so feel free to continue.") }
                downloads.padding(.leading, 40)
            } else {
                HStack(alignment: .top, spacing: 10) {
                    onDeviceCard
                    apiCard
                }
                .padding(.leading, 40)
            }
        }
    }

    private static func size(_ bytes: Int64) -> String { OnDeviceVoiceSection.sizeText(bytes) }

    private var totalBytes: Int64 { OnDeviceVoiceModels.Kind.allCases.reduce(0) { $0 + OnDeviceVoiceModels.estimatedBytes($1) } }

    private func icon(_ kind: OnDeviceVoiceModels.Kind) -> String { kind == .transcription ? "mic" : "sparkle" }

    // MARK: Choosing

    private var onDeviceCard: some View {
        let selected = model.voiceSelection == .onDevice
        let supported = OnDeviceVoiceModels.isSupported
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "desktopcomputer").foregroundStyle(selected ? Color.accentColor : .secondary)
                Text("On this Mac").font(.system(size: 13.5, weight: .semibold))
                Text("Private").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.green)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Color.green.opacity(0.15), in: RoundedRectangle(cornerRadius: 6))
            }
            Text("Works offline. Nothing you say leaves this Mac.").font(.system(size: 12)).foregroundStyle(.secondary)
            VStack(spacing: 7) {
                ForEach(OnDeviceVoiceModels.Kind.allCases) { kind in
                    HStack(spacing: 10) {
                        Image(systemName: icon(kind)).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(kind.title)
                            Text(kind.modelName).font(.system(size: 11)).foregroundStyle(.tertiary)
                        }
                        Spacer()
                        Text(Self.size(OnDeviceVoiceModels.estimatedBytes(kind))).foregroundStyle(.secondary)
                    }
                }
                Divider()
                HStack {
                    Text("Total download").fontWeight(.semibold)
                    Spacer()
                    Text("about \(Self.size(totalBytes))").fontWeight(.semibold)
                }
            }
            .font(.system(size: 12))
            .padding(.top, 8)
            if !supported {
                Text(OnDeviceVoiceModels.unsupportedMessage).font(.system(size: 11)).foregroundStyle(.orange).padding(.top, 4)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .choiceCard(selected: selected)
        .opacity(supported ? 1 : 0.5)
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onTapGesture { if supported { model.voiceSelection = .onDevice } }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("onboarding.voice.onDevice")
    }

    private var apiCard: some View {
        let selected = model.voiceSelection == .api
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "cloud").foregroundStyle(selected ? Color.accentColor : .secondary)
                Text("Use an API").font(.system(size: 13.5, weight: .semibold))
            }
            Text("Any OpenAI-compatible speech API. Faster to set up, but audio goes to that provider.")
                .font(.system(size: 12)).foregroundStyle(.secondary)
            field("Base URL") {
                TextField("https://api.openai.com/v1", text: $model.apiURL)
                    .focused($focus, equals: .url)
                    .accessibilityIdentifier("onboarding.voice.url")
            }
            .padding(.top, 8)
            field("API key") {
                SecureField("sk-…", text: $model.apiKey)
                    .focused($focus, equals: .key)
                    .accessibilityIdentifier("onboarding.voice.key")
            }
            .padding(.top, 5)
            Label("Kept in the Keychain.", systemImage: "lock").font(.system(size: 11)).foregroundStyle(.secondary).padding(.top, 5)
            if model.apiChecking {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Checking…").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                .padding(.top, 2)
            }
            if let error = model.apiError {
                Text(error).font(.system(size: 11)).foregroundStyle(.red).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
                    .accessibilityIdentifier("onboarding.voice.error")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .choiceCard(selected: selected)
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onTapGesture { model.voiceSelection = .api }
        .onChange(of: focus) { if focus != nil { model.voiceSelection = .api } }
        .accessibilityIdentifier("onboarding.voice.api")
    }

    private func field<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
            content()
                .textFieldStyle(.plain)
                .font(.system(size: 12, design: .monospaced))
                .padding(.horizontal, 10).frame(height: 30)
                .background(Color.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.primary.opacity(0.15)))
        }
    }

    // MARK: Downloading

    private var downloads: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(OnDeviceVoiceModels.Kind.allCases) { kind in row(kind) }
            Divider()
            HStack(spacing: 10) {
                Button { model.tryVoice(name: settings.config.pet.name) } label: {
                    HStack(spacing: 8) {
                        if model.tryingVoice { ProgressView().controlSize(.small) } else { Image(systemName: "play.fill") }
                        Text("Try my voice")
                    }
                }
                .disabled(!models.isReady || model.tryingVoice)
                .accessibilityIdentifier("onboarding.voice.try")
                if let error = model.tryError {
                    Text(error).font(.system(size: 11)).foregroundStyle(.red).lineLimit(2).textSelection(.enabled)
                } else if !models.isReady {
                    Text("Available when both downloads finish").font(.system(size: 11)).foregroundStyle(.tertiary)
                }
                Spacer()
                if let keys = Shortcut.display(settings.config.hotkeys.voice) {
                    Text("Talk to me with \(keys)").font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            if !models.isDownloading, !models.isReady {
                Button("Retry download") { models.downloadAll() }.accessibilityIdentifier("onboarding.voice.retry")
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .cardBackground()
        .accessibilityIdentifier("onboarding.voice.downloads")
    }

    @ViewBuilder
    private func row(_ kind: OnDeviceVoiceModels.Kind) -> some View {
        let estimate = OnDeviceVoiceModels.estimatedBytes(kind)
        let state = models.state(kind)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: icon(kind)).foregroundStyle(.secondary)
                Text("\(kind.title) · \(kind.modelName)")
                Spacer()
                switch state {
                case .notDownloaded:
                    Text("Waiting").foregroundStyle(.secondary)
                case .downloading(let fraction):
                    Text("\(Self.size(Int64(fraction * Double(estimate)))) of \(Self.size(estimate))").foregroundStyle(.secondary)
                case .ready:
                    Label("\(Self.size(estimate)), done", systemImage: "checkmark").foregroundStyle(.green)
                case .failed(let message):
                    Text(message).foregroundStyle(.red).lineLimit(2).textSelection(.enabled)
                }
            }
            .font(.system(size: 12.5))
            ProgressBar(fraction: progress(state), color: state == .ready ? .green : .accentColor)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("onboarding.voice.row.\(kind.rawValue)")
    }

    private func progress(_ state: OnDeviceVoiceModels.State) -> Double {
        switch state {
        case .ready: 1
        case .downloading(let fraction): fraction
        case .notDownloaded, .failed: 0
        }
    }
}

/// The buttons under the Voice step. They change with what the user has done on it.
struct OnboardingVoiceFooter: View {
    @ObservedObject var model: OnboardingModel

    var body: some View {
        if model.voiceConfirmed == .onDevice {
            Button("Not now") { model.declineOnDeviceVoice() }.accessibilityIdentifier("onboarding.skip")
            Button("Continue") { model.next() }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("onboarding.next")
        } else {
            Button { model.skip() } label: { Label("Skip voice", systemImage: "forward.end") }
                .accessibilityIdentifier("onboarding.skip")
            Button(model.voiceSelection == .api ? "Check and continue" : "Download and continue") { model.confirmVoice() }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(model.voiceSelection == nil || model.apiChecking)
                .accessibilityIdentifier("onboarding.next")
        }
    }
}

/// A 6 pt bar. Drawn by hand because `ProgressView` is AppKit-backed and does not appear in rendered previews.
private struct ProgressBar: View {
    let fraction: Double
    let color: Color

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule().fill(color).frame(width: proxy.size.width * min(1, max(0, fraction)))
            }
        }
        .frame(height: 6)
        .accessibilityElement()
        .accessibilityValue("\(Int(min(1, max(0, fraction)) * 100)) percent")
    }
}

/// One answer from the user, on the right.
struct OnboardingUserBubble: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 13.5)).foregroundStyle(.white)
            .padding(.horizontal, 13).padding(.vertical, 8)
            .background(Color.accentColor, in: UnevenRoundedRectangle(topLeadingRadius: 16, bottomLeadingRadius: 16, bottomTrailingRadius: 5, topTrailingRadius: 16))
            .frame(maxWidth: 460, alignment: .trailing)
    }
}

private extension View {
    func choiceCard(selected: Bool) -> some View {
        background(selected ? Color.accentColor.opacity(0.1) : Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(selected ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: selected ? 1.5 : 1))
    }
}
