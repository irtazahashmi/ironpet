import Foundation
import IronPetKit

/// The pet, bubbles, agents, alerts, today and asset routes, as calls on `IronPetAPI`. Like `RemoteTasks` they answer with the
/// `IronPetKit` types the phone decodes, and they never reach into a store: everything goes through the API namespaces.
@MainActor
package struct RemoteResources {
    /// `sender` is the calling device's kind and name, stamped on the chat messages it sends (sync step 4), so a message from another
    /// Mac does not show as an iPhone's. Nil stamps it as from an iPhone with no name, as before.
    package init(api: IronPetAPI, device: String, sender: ChatSender? = nil) {
        self.api = api
        self.device = device
        self.sender = sender
    }

    package let sender: ChatSender?

    private var origin: ChatOrigin {
        sender.map { ChatOrigin.paired(device: device, kind: $0.kind, name: $0.name) } ?? ChatOrigin.ios(device: device)
    }

    package let api: IronPetAPI
    /// The device that calls. Its id names the origin of a chat message.
    package let device: String

    // MARK: Pet

    package func pet() async -> [String: Any] { RemoteWire.object(await petDTO().pet) }

    /// The pet as the phone draws it, with the hashes of its sheet and custom background, which the Pet sync logs (`PetStateLog`).
    package func petDTO() async -> (pet: RemotePet, spriteHash: String?, backgroundHash: String?) {
        let state = api.pet.state()
        let assets = await api.pet.manifest().assets
        let config = api.settings.config
        let accent = api.pet.accent()
        let sprite = assets.first { $0.id == "pet.sprite" }, background = assets.first { $0.id == "chat.background" }
        let pet = RemotePet(name: config.pet.name, mood: state.mood, badge: state.badge, tricks: api.pet.tricks(),
                            background: config.chat.background, sprite: sprite == nil ? nil : "pet.sprite",
                            backgroundAsset: background == nil ? nil : "chat.background", accent: accent?.light, accentDark: accent?.dark)
        return (pet, sprite?.sha256, background?.sha256)
    }

    package func trick(_ name: String, agentId: String? = nil) throws -> [String: Any] {
        do {
            try api.pet.perform(PerformTrickRequest(name: name, agentId: agentId))
        } catch let error as PetAPI.NoPetShown {
            throw RemoteFailure(status: 409, code: "no_pet_shown", message: error.localizedDescription)
        }
        return RemoteWire.object(RemoteTrickResult(performed: name))
    }

    /// The desktop app says it shows the pet, or that it does not (`POST /v1/pet/shown`). The server plays a trick on a pet only when
    /// an app shows it.
    package func petShown(_ shown: Bool, agents: [String]?) -> [String: Any] {
        api.pet.setShown(device: device, agents: agents?.isEmpty == false ? agents! : [AgentOwner.defaultID], shown: shown)
        return ["shown": shown]
    }

    // MARK: Bubbles

    /// A bubble with a Mac-only decision keeps its text but loses its buttons, and says so, so the phone shows "Answer on the Mac".
    /// A desktop app answers every one of them (`RemoteDesktopHost.isLocalDesktop`): the one on the server's own computer and one that holds
    /// Full control. That covers a pairing request, an automation's Approve and Reject, a chat tool or desktop control approval and Telegram.
    /// It is where the Mac's own window would be. A phone never does.
    private static func answerable(_ bubble: BubbleInfo, desktop: Bool) -> Bool {
        !bubble.macOnly || desktop
    }

    package func bubbles(desktop: Bool = false) -> [String: Any] { RemoteWire.object(BubbleListResponse(bubbles: bubbleDTOs(desktop: desktop))) }

    /// The bubbles beside the pet as the phone draws them. The Pet sync logs the same list (`PetStateLog`).
    package func bubbleDTOs(desktop: Bool = false) -> [RemoteBubble] {
        api.bubbles.list().map { bubble in
            let answerable = Self.answerable(bubble, desktop: desktop)
            return RemoteBubble(id: bubble.id, symbol: bubble.symbol, title: bubble.title, subtitle: bubble.subtitle, body: bubble.body,
                                lines: bubble.lines.map(\.text),
                                actions: answerable ? bubble.actions.map { RemoteBubbleAction(id: $0.id, title: $0.title, style: $0.style) } : [],
                                macOnly: !answerable, expires: bubble.expires, notificationID: bubble.notificationID,
                                agentID: bubble.agentID)
        }
    }

    /// Presses a button. The action id is the one `bubbles()` listed, so an id that is unknown, belongs to a bubble that is gone or to a
    /// Mac-only bubble is a 404. Pressing runs the button's closure once and closes the bubble, as a click on the Mac does.
    package func press(bubble: String, action: String, desktop: Bool = false) throws -> [String: Any] {
        guard let info = api.bubbles.list().first(where: { $0.id == bubble }), Self.answerable(info, desktop: desktop) else {
            throw RemoteFailure(status: 404, code: "not_found", message: "no bubble with id \"\(bubble)\"")
        }
        try api.bubbles.press(PressBubbleRequest(bubble: bubble, action: action, line: nil))
        return RemoteWire.object(RemoteBubblePress(pressed: action))
    }

    // MARK: Agents

    package static func dto(_ session: AgentSession, detail: Bool) -> RemoteAgent {
        RemoteAgent(id: session.id, source: session.source.rawValue, sourceName: session.source.displayName, status: Self.name(session.status),
                    statusLabel: session.status.label, workspace: session.workspaceName, prompt: session.prompt, detail: session.detail,
                    summary: session.summary, editedFiles: session.editedFiles, updated: session.updatedAt,
                    lastResponse: detail ? session.lastResponse : nil)
    }

    private static func name(_ status: AgentStatus) -> AgentStatusName {
        switch status {
        case .idle: return .idle
        case .running: return .running
        case .done: return .done
        case .failed: return .failed
        case .needsInput: return .needsInput
        }
    }

    /// Sessions that are not idle, the ones that need the user first.
    package func agents() -> [String: Any] { RemoteWire.object(AgentListResponse(agents: api.agents.list().map { Self.dto($0, detail: false) })) }

    /// The sessions one agent owns. Nil is agent 1.
    package func agents(agentId: String?) throws -> [String: Any] {
        RemoteWire.object(AgentListResponse(agents: try api.agents.list(agentId: agentId).map { Self.dto($0, detail: false) }))
    }

    package func agent(_ id: String) throws -> [String: Any] { RemoteWire.object(Self.dto(try api.agents.get(id), detail: true)) }

    /// The agents as records. The sessions above are what the agents are doing; these are the agents themselves.
    package func agentRecords() throws -> [String: Any] {
        guard let records = api.agentRecords else { throw APIError.unavailable("this host has no agent records") }
        return RemoteWire.object(AgentRecordListResponse(agents: records.list()))
    }

    package func agentRecord(_ id: String) throws -> [String: Any] {
        guard let records = api.agentRecords else { throw APIError.unavailable("this host has no agent records") }
        return RemoteWire.object(try records.get(id))
    }

    /// `{name, agentCli, pet?, model?, instructions?}`. The new agent starts enabled.
    package func createAgentRecord(_ body: [String: Any]) throws -> [String: Any] {
        guard let records = api.agentRecords else { throw APIError.unavailable("this host has no agent records") }
        guard let name = body["name"] as? String, let cli = body["agentCli"] as? String else { throw RemoteFailure.invalid("name and agentCli are required") }
        return RemoteWire.object(try records.create(CreateAgentRequest(name: name, agentCli: cli, pet: body["pet"] as? String, model: body["model"] as? String,
                                                                      instructions: body["instructions"] as? String)))
    }

    /// Any of `{name, agentCli, pet, model, instructions, enabled}`. An empty `pet` or `model` clears it.
    package func updateAgentRecord(_ id: String, _ body: [String: Any]) throws -> [String: Any] {
        guard let records = api.agentRecords else { throw APIError.unavailable("this host has no agent records") }
        return RemoteWire.object(try records.update(UpdateAgentRequest(id: id, name: body["name"] as? String, pet: body["pet"] as? String,
                                                                      agentCli: body["agentCli"] as? String, model: body["model"] as? String,
                                                                      instructions: body["instructions"] as? String, enabled: body["enabled"] as? Bool)))
    }

    /// `PUT /v1/devices/me/agent`: `{name, provider, model?}`. Registers the agent loop of this phone as an agent of the Mac, or updates
    /// the one it registered before. The record belongs to the calling device and is removed when the device is unpaired.
    package func registerPhoneAgent(_ body: [String: Any]) throws -> [String: Any] {
        guard let records = api.agentRecords else { throw APIError.unavailable("this host has no agent records") }
        guard let name = body["name"] as? String, let provider = body["provider"] as? String else { throw RemoteFailure.invalid("name and provider are required") }
        guard ["anthropic", "openai"].contains(provider) else { throw RemoteFailure.invalid("provider must be anthropic or openai") }
        return RemoteWire.object(try records.registry.registerDevice(device, name: name, provider: provider, model: body["model"] as? String))
    }

    package func deleteAgentRecord(_ id: String) throws -> [String: Any] {
        guard let records = api.agentRecords else { throw APIError.unavailable("this host has no agent records") }
        try records.delete(id)
        return ["deleted": id]
    }

    package func acknowledge(_ id: String) throws -> [String: Any] {
        try api.agents.acknowledge(id)
        return RemoteWire.object(RemoteAcknowledged(acknowledged: id))
    }

    package func askAboutAgent(_ id: String) async throws -> [String: Any] {
        let session = try api.agents.get(id)
        var text = AgentsAPI.prompt(for: session)
        if let summary = session.summary { text += " Its summary: \(summary)" }
        return try await ask(text)
    }

    /// One chat message from this device. It goes into the chat that is open, like any other client's, and is not read aloud.
    private func ask(_ text: String) async throws -> [String: Any] {
        let result = try await api.chat.send(SendChatRequest(text: text, origin: origin))
        return RemoteWire.object(RemoteSendResult(outcome: result.outcome.rawValue))
    }

    // MARK: Alerts

    package func alerts() -> [String: Any] {
        RemoteWire.object(AlertListResponse(alerts: api.alerts.list().map { alert in
            RemoteAlert(id: alert.id, title: alert.title, subtitle: alert.subtitle, label: alert.label, symbol: alert.symbol, mood: alert.mood.rawValue,
                        date: alert.date, canAsk: alert.ask != nil, url: alert.url?.absoluteString, detail: alert.detail)
        }))
    }

    package func dismissAlert(_ id: String) throws -> [String: Any] {
        try api.alerts.dismiss(id)
        return RemoteWire.object(RemoteDismissed(dismissed: id))
    }

    package func dismissAllAlerts() -> [String: Any] {
        let count = api.alerts.list().count
        api.alerts.dismissAll()
        return RemoteWire.object(RemoteDismissedCount(dismissed: count))
    }

    package func askAboutAlert(_ id: String) async throws -> [String: Any] {
        guard let prompt = try api.alerts.get(id).ask else { throw RemoteFailure.invalid("this alert has nothing to ask about") }
        return try await ask(prompt)
    }

    // MARK: Today

    package func today(kind: String?) throws -> [String: Any] {
        guard let kind = Brief.Kind(rawValue: kind ?? "brief") else { throw RemoteFailure.invalid("kind must be one of \(Brief.Kind.allCases.map(\.rawValue).joined(separator: ", "))") }
        let brief = api.today.brief(BriefRequest(kind: kind))
        return RemoteWire.object(Self.todayDTO(brief))
    }

    /// A brief as the phone draws it. The Today sync logs the same value (`TodayLog`).
    package static func todayDTO(_ brief: Brief) -> RemoteToday {
        RemoteToday(kind: brief.kind.rawValue, title: brief.kind.title, lines: brief.lines, sections: brief.sections.map { section in
            TodaySection(id: section.id, title: section.title, items: section.items.map {
                TodayItem(id: $0.id, symbol: $0.symbol, title: $0.title, subtitle: $0.subtitle, target: target($0.target))
            })
        })
    }

    /// What a Today item opens, with the alert's `url` when it has one. The app maps the type to a tab.
    package static func target(_ target: Brief.Target) -> TodayTarget {
        switch target {
        case .session(let id, _, _, _): return TodayTarget(type: .session, id: id)
        case .alert(let id, let url): return TodayTarget(type: .alert, id: id, url: url?.absoluteString)
        case .meeting(let id): return TodayTarget(type: .meeting, id: id)
        }
    }

    // MARK: Assets

    /// What a phone may download, by content hash. Sprite sheets and the custom chat background hold no personal data.
    package func manifest() async -> [String: Any] {
        RemoteWire.object(AssetManifestResponse(assets: await api.pet.manifest().assets.map { entry in
            RemoteAsset(id: entry.id, kind: entry.kind == .sprite ? "spritesheet" : "image", name: entry.name, sha256: entry.sha256, bytes: entry.bytes,
                        contentType: Self.contentType(entry.name), width: entry.width, height: entry.height)
        }))
    }

    package func asset(sha256: String) async throws -> (data: Data, contentType: String) {
        guard sha256.count == 64, sha256.allSatisfy({ $0.isHexDigit }) else { throw RemoteFailure(status: 404, code: "not_found", message: "no asset with this hash") }
        let found = try await api.pet.assetData(sha256: sha256.lowercased())
        return (found.data, Self.contentType(found.entry.name))
    }

    package nonisolated static func contentType(_ name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "png": return "image/png"
        case "webp": return "image/webp"
        case "jpg", "jpeg": return "image/jpeg"
        case "heic", "heif": return "image/heic"
        case "gif": return "image/gif"
        case "tif", "tiff": return "image/tiff"
        case "bmp": return "image/bmp"
        default: return "application/octet-stream"
        }
    }
}
