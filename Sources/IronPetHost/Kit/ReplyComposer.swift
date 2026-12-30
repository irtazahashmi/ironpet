import Foundation
import IronPetCore
import IronPetKit
import IronPetServer

/// Reply drafts for a window that another process read: the part of `ReplyDraftController.run()` that does not touch a screen. The
/// desktop app on Windows reads the focused field and the window around it with UI Automation and sends them to
/// `POST /v1/reply-draft/compose`. This runs the privacy checks again, reads the conversation, builds the prompt, asks the agent and
/// answers with the cleaned draft and the mode (`ReplyDraft.mode`: a reply, an instruction or a rewrite of the selection). The desktop app
/// writes the draft into its field and reports what happened (`.../result`), so the run is recorded as the Mac records it.
///
/// There is no OCR here. When the tree holds too little text, the desktop app may send the lines it read from a picture of the window
/// (`picture_lines`, taken only after its own privacy checks), and the draft reads them as the Mac reads its own screenshot: secrets
/// redacted, the field's own text left out. Without them the window is answered with what the tree has, or `noConversation`.
@MainActor
package final class ReplyComposer: ReplyComposing {
    /// What a draft needs. `init(api:spawner:)` fills it from the host, and tests replace each one.
    @MainActor
    package struct Dependencies {
        package init() {}

        package var privacy: () -> CapturePrivacy = { CapturePrivacy() }
        /// What ironpet knows about the user and the people named in the conversation.
        package var context: (String) -> String = { _ in "" }
        package var petName: () -> String = { "ironpet" }
        package var identity: () -> UserIdentity = { UserIdentity() }
        package var userNames: (UserIdentity) -> [String] = { _ in [] }
        /// The text of a kind's tone prompt, from Settings → Prompts.
        package var tone: (ReplyKind) -> String = { _ in "" }
        /// The user's writing rules and own sent messages for this app or website. Arguments: kind, app, window title, address, conversation.
        package var voice: (ReplyKind, CaptureApp, String?, String?, String) -> String = { _, _, _, _, _ in "" }
        /// The active agent's answer to the prompt. Cancelling the task stops the run.
        package var draft: (String) async -> Result<String, ReflectionError> = { _ in .failure(ReflectionError("no agent is set up to fill fields")) }
        /// Keeps a draft that landed in a field, so capture can pair it with what the user sends. The host keeps it only with screen capture on.
        package var recordDraft: (WrittenReplyDraft) -> Void = { _ in }
        /// Keeps the run for Settings → Writing style → Recent drafts. The host keeps it only with screen capture on.
        package var recordRun: (ReplyRun) -> Void = { _ in }
        package var now: () -> Date = { Date() }
    }

    /// The capture store of a host that has one (the Mac server). Without it the voice block and the screen context are empty and no run
    /// is kept.
    package struct Capture {
        package init(store: CaptureStore, privacy: CapturePrivacy) {
            self.store = store
            self.privacy = privacy
        }

        package var store: CaptureStore
        package var privacy: CapturePrivacy
    }

    /// How long a draft waits for the desktop app to report what it did with it.
    package static let resultSeconds: TimeInterval = 600
    /// The most elements of a window that count. A client sends at most this many, and a longer tree is cut here too.
    package static let maxNodes = 6_000
    /// Deepest nesting that is kept, so a crafted tree cannot overflow the stack.
    package static let maxDepth = 80
    /// Most lines of a picture, and most characters of one, that count.
    package static let maxPictureLines = 400
    package static let maxPictureLineCharacters = 500

    package var dependencies: Dependencies
    package var capture: Capture?

    private struct Running {
        var id: String
        var task: Task<Result<Composed, RemoteFailure>, Never>
    }

    private struct Waiting {
        var deviceID: String
        var deviceName: String
        var run: ReplyRun
        var mode: ReplyDraft.Mode
        var expires: Date
    }

    private var running: [String: Running] = [:]
    private var waiting: [String: Waiting] = [:]

    package init(dependencies: Dependencies? = nil) {
        self.dependencies = dependencies ?? Dependencies()
    }

    /// The engine of a host: its agents, prompts, writing rules and memory. `capture` is read at call time, so the Mac's capture extension
    /// can set it after this exists.
    package convenience init(api: IronPetAPI, spawner: ProcessSpawner) {
        self.init()
        let fallback = CapturePrivacy()
        var deps = Dependencies()
        deps.privacy = { [weak self] in
            let privacy = self?.capture?.privacy ?? fallback
            privacy.setExcluded(ConfigStore.shared.config.screenCapture.excludedApps)
            return privacy
        }
        deps.context = { [weak self, weak api] in ReplyDraftSupport.context(for: $0, api: api, store: self?.capture?.store) }
        deps.petName = { ConfigStore.shared.config.pet.name }
        deps.identity = { [weak api] in api?.memory?.userIdentity() ?? UserIdentity() }
        deps.userNames = { ReplyDraft.userNames(fullName: NSFullUserName(), configured: ConfigStore.shared.config.replyDraft.myNames, identity: $0) }
        deps.tone = { [weak api] kind in (try? api?.prompts.get(kind.promptId))?.text ?? "" }
        deps.voice = { [weak self, weak api] kind, app, title, url, conversation in
            guard let self else { return "" }
            return ReplyVoice.block(store: self.capture?.store, captureEnabled: ConfigStore.shared.config.screenCapture.enabled,
                                    privacy: self.dependencies.privacy(), app: app, windowTitle: title, url: url, conversation: conversation,
                                    kind: kind, rules: api?.writingStyle.list() ?? [])
        }
        deps.draft = { [weak api] prompt in
            guard let api else { return .failure(ReflectionError("ironpet is closing")) }
            return await ReplyDraftSupport.draft(prompt, api: api, spawner: spawner)
        }
        deps.recordDraft = { [weak self] draft in
            guard let self, ConfigStore.shared.config.screenCapture.enabled, let store = self.capture?.store else { return }
            // The agent took a while: capture may have been paused, the screen locked or the app excluded since the checks ran.
            let privacy = self.dependencies.privacy()
            guard privacy.checkApp(draft.app) == nil, !privacy.isPrivateWindow(app: draft.app, title: draft.title) else { return }
            Task.detached(priority: .utility) { store.recordReplyDraft(draft) }
        }
        deps.recordRun = { [weak self] run in
            guard let self, let store = self.capture?.store else { return }
            let enabled = ConfigStore.shared.config.screenCapture.enabled, privacy = self.dependencies.privacy()
            Task.detached(priority: .utility) { store.keepReplyRun(run, captureEnabled: enabled, privacy: privacy) }
        }
        dependencies = deps
    }

    // MARK: The request

    /// The window and field of one press, as the desktop app sends them.
    package struct Input: Equatable, Sendable {
        package var id: String
        package var app: CaptureApp
        package var title: String?
        package var url: String?
        package var root: AXNode
        package var fieldText: String?
        package var selection: String?
        package var field: FieldDescription?
        /// Lines read from a picture of the window, by a client whose tree gave too little text. Nil when it sent none.
        package var pictureLines: [String]?
    }

    /// Reads `body`: `{id, app_id, app_name, title?, url?, field: {text?, selection?, role?, subrole?, label?, placeholder?, title?, help?}, tree}`.
    /// A tree node is `{role, subrole?, title?, value?, description?, url?, dom_id?, hidden?, focused?, expanded?, has_popup?, aria_live?, children?}`
    /// with the AX role names `CaptureText` knows (`TextArea`, `StaticText`, `WebArea`, `SecureTextField`).
    package static func input(from body: [String: Any]) throws -> Input {
        guard let id = body["id"] as? String, !id.isEmpty, id.count <= 80 else { throw RemoteFailure.invalid("id is required") }
        guard let appId = body["app_id"] as? String, !appId.isEmpty else { throw RemoteFailure.invalid("app_id is required") }
        guard let tree = body["tree"] as? [String: Any] else { throw RemoteFailure.invalid("tree is required") }
        let name = (body["app_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? appId
        var budget = maxNodes
        guard let root = node(from: tree, depth: 0, budget: &budget) else { throw RemoteFailure.invalid("tree needs a role") }
        let fields = body["field"] as? [String: Any] ?? [:]
        func text(_ key: String) -> String? { (fields[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        var description: FieldDescription?
        if let role = text("role") {
            description = FieldDescription(role: role, subrole: text("subrole"), label: text("label"), placeholder: text("placeholder"),
                                           title: text("title"), help: text("help"), text: text("text"), selection: text("selection"))
        }
        return Input(id: id, app: CaptureApp(bundleId: appId, name: name), title: body["title"] as? String, url: body["url"] as? String,
                     root: root, fieldText: fields["text"] as? String, selection: fields["selection"] as? String, field: description,
                     pictureLines: (body["picture_lines"] as? [String]).map { Array($0.prefix(maxPictureLines).map { String($0.prefix(maxPictureLineCharacters)) }) })
    }

    private static func node(from object: [String: Any], depth: Int, budget: inout Int) -> AXNode? {
        guard budget > 0, let role = object["role"] as? String, !role.isEmpty else { return nil }
        budget -= 1
        var node = AXNode(role: role, subrole: object["subrole"] as? String, title: object["title"] as? String, value: object["value"] as? String,
                          description: object["description"] as? String, url: object["url"] as? String, domId: object["dom_id"] as? String,
                          hidden: object["hidden"] as? Bool ?? false, ariaLive: object["aria_live"] as? String, focused: object["focused"] as? Bool ?? false,
                          expanded: object["expanded"] as? Bool, hasPopup: object["has_popup"] as? Bool ?? false)
        if depth < maxDepth, let children = object["children"] as? [[String: Any]] {
            for child in children {
                guard let built = Self.node(from: child, depth: depth + 1, budget: &budget) else { continue }
                node.children.append(built)
            }
        }
        return node
    }

    // MARK: The engine

    /// What one draft came to. `run` is the record of what the agent got and said, kept once the desktop app reports what it did.
    package struct Composed: Equatable {
        package enum Outcome: Equatable {
            case draft(String, ReplyDraft.Mode)
            case noReply
            case message(String)
        }

        package var outcome: Outcome
        package var run: ReplyRun?
    }

    /// Runs the checks, the read and the agent for `input`. The same decisions as the Mac's `ReplyDraftController.run()`, minus the reading
    /// of the screen and the write-back. Throws `denied` when the server's own check refuses the app, the window or the address.
    package func compose(_ input: Input) async throws -> Composed {
        let privacy = dependencies.privacy()
        // A password field is never read. The client leaves it out, and a focused one in the tree is refused here as well.
        if Self.hasFocusedSecureField(input.root) { throw Self.denied(.secureField) }
        if let skip = ReplyDraft.checkBeforeReading(app: input.app, focusIsSecure: false, privacy: privacy, now: dependencies.now()) { throw Self.denied(skip) }
        var window = WindowRead(app: input.app, title: input.title, url: input.url, root: input.root)
        // The address is in the page's web area, not on the window. Without it a browser window fails closed, as the capture does.
        window.url = window.url ?? CaptureText.pageURL(in: window.root)
        if let skip = ReplyDraft.checkAfterReading(window, privacy: privacy, now: dependencies.now()) { throw Self.denied(skip) }
        var found = ReplyDraft.conversation(in: window)
        if ReplyDraft.isThin(found), let lines = input.pictureLines {
            // The picture was taken after the app's own checks, and the server's checks above passed too. As on the Mac, a picture with no
            // messages in it is not a conversation to answer.
            guard let text = ReplyDraft.conversation(fromOCR: lines, excluding: [input.fieldText, input.selection].compactMap { $0 }) else {
                return Composed(outcome: .message(ReplyDraftSkip.noConversation.message))
            }
            if text.count > (found?.count ?? 0) { found = text }
        }
        guard let conversation = found else { return Composed(outcome: .message(ReplyDraftSkip.noConversation.message)) }
        let mode = ReplyDraft.mode(fieldText: input.fieldText, selection: input.selection)
        // A long selection in an app that is not named as chat or email reads as a document being edited.
        let selected = input.selection?.isEmpty == false ? input.selection : nil
        let kind = ReplyKind.detect(bundleId: input.app.bundleId, title: window.title, url: window.url, selection: selected)
        var description = input.field
        description?.nearby = ReplyDraft.nearbyText(in: window.root)
        let identity = dependencies.identity()
        let prompt = ReplyDraft.prompt(conversation: conversation, appName: input.app.name, windowTitle: window.title,
                                       context: dependencies.context(conversation), mode: mode, petName: dependencies.petName(),
                                       tone: dependencies.tone(kind), voice: dependencies.voice(kind, input.app, window.title, window.url, conversation),
                                       kind: kind, field: description, userNames: dependencies.userNames(identity), userAddresses: identity.identifiers)
        let answer = await dependencies.draft(prompt)
        var run = ReplyRun(app: input.app, title: window.title, url: window.url, prompt: prompt, answer: nil, outcome: .error)
        switch answer {
        case .failure(let failure):
            run.detail = failure.message
            return Composed(outcome: .message("No draft: \(failure.message)"), run: run)
        case .success(let reply):
            run.answer = reply
            let cleaned = ReplyDraft.cleaned(reply, short: description?.isShort == true)
            // The agent's own "nothing to fill in" never lands in the field.
            if mode == .reply, ReplyDraft.isNoReply(reply) {
                run.outcome = .noReply
                return Composed(outcome: .noReply, run: run)
            }
            guard !cleaned.isEmpty else {
                run.detail = "The agent returned an empty draft."
                return Composed(outcome: .message("The agent returned an empty draft."), run: run)
            }
            run.draft = cleaned
            return Composed(outcome: .draft(cleaned, mode), run: run)
        }
    }

    private static func denied(_ skip: ReplyDraftSkip) -> RemoteFailure {
        RemoteFailure(status: 403, code: "denied", message: skip.message)
    }

    private static func hasFocusedSecureField(_ node: AXNode) -> Bool {
        if node.focused && node.isSecure { return true }
        return node.children.contains { hasFocusedSecureField($0) }
    }

    package static func name(of mode: ReplyDraft.Mode) -> String {
        switch mode {
        case .reply: return "reply"
        case .instruction: return "instruction"
        case .rewrite: return "rewrite"
        }
    }

    // MARK: ReplyComposing

    package func compose(deviceID: String, deviceName: String, body: [String: Any]) async throws -> [String: Any] {
        let input = try Self.input(from: body)
        prune()
        // One draft per computer: a new press cancels the one that is still running.
        running[deviceID]?.task.cancel()
        let task = Task { @MainActor [self] () -> Result<Composed, RemoteFailure> in
            do { return .success(try await compose(input)) } catch let failure as RemoteFailure {
                return .failure(failure)
            } catch { return .failure(RemoteFailure(status: 500, code: "failed", message: "ironpet could not write a draft.")) }
        }
        running[deviceID] = Running(id: input.id, task: task)
        let finished = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        if running[deviceID]?.id == input.id { running[deviceID] = nil }
        // A cancelled draft writes nothing and records nothing, whatever the agent said on its way out.
        guard !task.isCancelled else { return ["id": input.id, "outcome": "cancelled"] }
        let composed = try finished.get()
        var reply: [String: Any] = ["id": input.id]
        switch composed.outcome {
        case .draft(let text, let mode):
            reply["outcome"] = "draft"
            reply["text"] = text
            reply["mode"] = Self.name(of: mode)
            if let run = composed.run {
                waiting[input.id] = Waiting(deviceID: deviceID, deviceName: deviceName, run: run, mode: mode, expires: dependencies.now().addingTimeInterval(Self.resultSeconds))
            }
        case .noReply:
            reply["outcome"] = "no_reply"
            reply["message"] = ReplyDraftSkip.noReplyNeeded.message
            if let run = composed.run { dependencies.recordRun(run) }
        case .message(let text):
            reply["outcome"] = "message"
            reply["message"] = text
            if let run = composed.run { dependencies.recordRun(run) }
        }
        return reply
    }

    package func cancel(id: String, deviceID: String) -> [String: Any] {
        var cancelled = false
        if let current = running[deviceID], current.id == id {
            current.task.cancel()
            cancelled = true
        }
        if let entry = waiting[id], entry.deviceID == deviceID {
            waiting[id] = nil
            cancelled = true
        }
        return ["cancelled": cancelled]
    }

    package func result(id: String, deviceID: String, body: [String: Any]) throws -> [String: Any] {
        prune()
        guard let entry = waiting[id], entry.deviceID == deviceID else {
            throw RemoteFailure(status: 404, code: APIError.Code.notFound.rawValue, message: "no draft with id \"\(id)\" is waiting")
        }
        guard let state = body["state"] as? String, ["written", "copied", "skipped"].contains(state) else {
            throw RemoteFailure.invalid("state must be written, copied or skipped")
        }
        waiting[id] = nil
        var run = entry.run
        let detail = (body["detail"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(500)) }
        switch state {
        case "written":
            run.outcome = .written
            // A rewrite changes part of the field, so the field's sent text is not this draft.
            if !entry.mode.replacesSelection, let text = run.draft {
                dependencies.recordDraft(WrittenReplyDraft(app: run.app, title: run.title, url: run.url, text: text,
                                                         device: CaptureStore.deviceLabel(entry.deviceName)))
            }
        case "copied":
            // The Mac keeps a copied draft as written, without the pairing with a sent message.
            run.outcome = .written
            run.detail = detail
        default:
            run.outcome = .error
            run.draft = nil
            run.detail = detail ?? "The draft was not written."
        }
        dependencies.recordRun(run)
        return ["recorded": true]
    }

    private func prune() {
        let now = dependencies.now()
        waiting = waiting.filter { $0.value.expires > now }
    }
}
