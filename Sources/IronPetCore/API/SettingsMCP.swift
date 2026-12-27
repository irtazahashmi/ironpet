import Foundation
import IronPetKit

/// The `settings_*` MCP tools: inspect and change IronPet's own settings (`settings_list`, `settings_get`, `settings_set`)
/// and manage known speakers (`settings_speakers_list`, `settings_speakers_rename`, `settings_speakers_forget`).
///
/// Reads and writes go through the same `IronPetAPI` models the Settings window uses, so changes apply live without a restart.
/// Secrets and biometric voiceprints never leave their stores. Sensitive changes wait for user approval in a bubble.
@MainActor
package enum SettingsMCP {
    package nonisolated static let guide = """
        Read and change ironpet's own settings. Changes apply live without a restart. \
        Secret values (API keys, tokens, passwords) and biometric voiceprints are never returned. \
        Sensitive changes (forgetting a voice, turning on capture/control/network/credential switches, or weakening privacy guards) \
        wait for the user's approval in a bubble and fail if declined.
        """

    package nonisolated static var tools: [[String: Any]] {
        let text = { (what: String) -> [String: Any] in ["type": "string", "description": what] }
        return [
            [
                "name": "settings_list",
                "description": "List every section and setting in ironpet Settings, with its current value, type, allowed values or range, and a one-line description. "
                    + "Includes config.json sections and read-only sections (speakers, apiKeys, permissions, connections, writingStyle, prompts, desktopTriggers). "
                    + "Secrets show only whether they are set, never their value.\n\n" + guide,
                "inputSchema": [
                    "type": "object",
                    "properties": [String: Any](),
                ],
            ],
            [
                "name": "settings_get",
                "description": "Read one section (such as \"desktopControl\", \"speakers\", \"apiKeys\", \"permissions\") or one setting by dotted key "
                    + "(such as \"desktopControl.agentEndPauseSeconds\" or \"window.appearance\"). "
                    + "Returns current value, type, allowed values or range, and description. Secrets show only whether they are set.\n\n" + guide,
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "key": text("A section name (e.g. \"desktopControl\", \"speakers\", \"apiKeys\") or dotted setting key (e.g. \"desktopControl.agentEndPauseSeconds\")"),
                    ],
                    "required": ["key"],
                ],
            ],
            [
                "name": "settings_set",
                "description": "Change one setting in ironpet's config.json by dotted key (such as \"desktopControl.agentEndPauseSeconds\"). "
                    + "Validated strictly against the same constraints Settings uses; invalid values return an error and change nothing. "
                    + "Applies live without a restart. Pass null to clear an optional setting or restore a default. "
                    + "Enabling capture/control/network/credential switches or weakening privacy guards waits for the user's approval in a bubble.\n\n" + guide,
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "key": text("The dotted setting key (e.g. \"desktopControl.agentEndPauseSeconds\", \"window.appearance\")"),
                        "value": ["description": "The new JSON value for the setting (boolean, number, string, array, object, or null)"],
                    ],
                    "required": ["key", "value"],
                ],
            ],
            [
                "name": "settings_speakers_list",
                "description": "List known speakers stored for meeting speaker recognition: each speaker's id, name, minutes of speech, and confirmed meetings. "
                    + "Biometric voiceprints never leave the encrypted store and are never returned.\n\n" + guide,
                "inputSchema": [
                    "type": "object",
                    "properties": [String: Any](),
                ],
            ],
            [
                "name": "settings_speakers_rename",
                "description": "Rename a known speaker (and update their name in past meetings). Identify the speaker by id or current name. "
                    + "Validated the same way Settings → Meetings validates it.\n\n" + guide,
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "id": text("The speaker's id from settings_speakers_list (optional if name is given)"),
                        "name": text("The speaker's current name (optional if id is given)"),
                        "new_name": text("The new display name for the speaker"),
                    ],
                    "required": ["new_name"],
                ],
            ],
            [
                "name": "settings_speakers_forget",
                "description": "Forget one known speaker (by id or name) or all known speakers (all: true). "
                    + "Always waits for the user's approval in a bubble first; if declined, nothing is forgotten.\n\n" + guide,
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "id": text("The speaker's id from settings_speakers_list"),
                        "name": text("The speaker's current name"),
                        "all": ["type": "boolean", "description": "Set to true to forget all known speakers"],
                    ],
                ],
            ],
        ]
    }

    package nonisolated static let readOnlyNames: Set<String> = [
        "settings_list",
        "settings_get",
        "settings_speakers_list",
    ]

    package nonisolated static let names: Set<String> = [
        "settings_list",
        "settings_get",
        "settings_set",
        "settings_speakers_list",
        "settings_speakers_rename",
        "settings_speakers_forget",
    ]

    package nonisolated static let mutatingNames: Set<String> = names.subtracting(readOnlyNames)

    package struct Failure: Error {
        package let message: String
        package init(message: String) { self.message = message }
    }

    /// The API namespaces the settings tools read and write. Never holds store types directly.
    @MainActor
    package struct Services {
        package var settings: SettingsAPI
        package var meetings: MeetingsAPI?
        package var apiKeys: APIKeys
        package var permissions: PermissionsAPI?
        package var composio: ComposioAPI?
        package var writingStyle: WritingStyleAPI?
        package var prompts: PromptsAPI?
        package var desktop: DesktopAPI?
        /// Asks the user to approve a sensitive settings change. Default denies when no approver is wired.
        package var approve: @MainActor (DesktopApproval) async -> Bool

        package init(
            settings: SettingsAPI,
            meetings: MeetingsAPI? = nil,
            apiKeys: APIKeys? = nil,
            permissions: PermissionsAPI? = nil,
            composio: ComposioAPI? = nil,
            writingStyle: WritingStyleAPI? = nil,
            prompts: PromptsAPI? = nil,
            desktop: DesktopAPI? = nil,
            approve: @escaping @MainActor (DesktopApproval) async -> Bool = { _ in false }
        ) {
            self.settings = settings
            self.meetings = meetings
            if let apiKeys {
                self.apiKeys = apiKeys
            } else {
                self.apiKeys = .unsupported
            }
            self.permissions = permissions
            self.composio = composio
            self.writingStyle = writingStyle
            self.prompts = prompts
            self.desktop = desktop
            self.approve = approve
        }

        package init(
            api: IronPetAPI,
            composio: ComposioAPI? = nil,
            approve: @escaping @MainActor (DesktopApproval) async -> Bool = { _ in false }
        ) {
            self.init(
                settings: api.settings,
                meetings: api.meetings,
                apiKeys: api.apiKeys,
                permissions: api.permissions,
                composio: composio,
                writingStyle: api.writingStyle,
                prompts: api.prompts,
                desktop: api.desktop,
                approve: approve
            )
        }
    }

    /// Runs one `settings_*` tool call.
    package static func call(_ name: String, _ arguments: [String: Any], services: Services) async -> Result<Any, Failure> {
        switch name {
        case "settings_list":
            return .success(await listAll(services: services))
        case "settings_get":
            return await getOne(arguments, services: services)
        case "settings_set":
            return await setOne(arguments, services: services)
        case "settings_speakers_list":
            return .success(speakersPayload(services: services))
        case "settings_speakers_rename":
            return await renameSpeaker(arguments, services: services)
        case "settings_speakers_forget":
            return await forgetSpeaker(arguments, services: services)
        default:
            return .failure(Failure(message: "unknown tool \(name)"))
        }
    }

    // MARK: - settings_list / settings_get

    private static func listAll(services: Services) async -> [String: Any] {
        let config = services.settings.get()
        let currentLeaves = SettingsCatalog.flatten(config)
        let defaultLeaves = SettingsCatalog.flatten(Config())

        var bySection: [String: [[String: Any]]] = [:]
        for key in currentLeaves.keys.sorted() {
            let section = SettingsCatalog.section(for: key)
            let desc = SettingsCatalog.describeSetting(
                key: key,
                value: currentLeaves[key] ?? NSNull(),
                defaultValue: defaultLeaves[key] ?? NSNull()
            )
            bySection[section, default: []].append(desc)
        }

        var sections: [[String: Any]] = []
        for section in bySection.keys.sorted() {
            sections.append([
                "section": section,
                "description": SettingsCatalog.sectionDescriptions[section] ?? "Settings in \(section).",
                "settings": bySection[section] ?? [],
            ])
        }

        for section in SettingsCatalog.nonConfigSections {
            sections.append(await nonConfigSection(section, services: services, detailed: false))
        }

        return ["sections": sections]
    }

    private static func getOne(_ arguments: [String: Any], services: Services) async -> Result<Any, Failure> {
        guard let rawKey = arguments["key"] as? String else {
            return .failure(Failure(message: "key is required."))
        }
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            return .failure(Failure(message: "key is required."))
        }

        if SettingsCatalog.nonConfigSections.contains(key) {
            return .success(await nonConfigSection(key, services: services, detailed: true))
        }

        let config = services.settings.get()
        let currentLeaves = SettingsCatalog.flatten(config)
        let defaultLeaves = SettingsCatalog.flatten(Config())

        // Exact setting match
        if let currentValue = currentLeaves[key] {
            return .success(SettingsCatalog.describeSetting(
                key: key,
                value: currentValue,
                defaultValue: defaultLeaves[key] ?? NSNull()
            ))
        }

        // Section match (e.g. "desktopControl" or "general")
        let matchingKeys = currentLeaves.keys.filter { SettingsCatalog.section(for: $0) == key }.sorted()
        if !matchingKeys.isEmpty {
            let items = matchingKeys.map { k in
                SettingsCatalog.describeSetting(
                    key: k,
                    value: currentLeaves[k] ?? NSNull(),
                    defaultValue: defaultLeaves[k] ?? NSNull()
                )
            }
            return .success([
                "section": key,
                "description": SettingsCatalog.sectionDescriptions[key] ?? "Settings in \(key).",
                "settings": items,
            ])
        }

        return .failure(Failure(message: "\"\(key)\" is not a setting or section."))
    }

    // MARK: - settings_set

    private static func setOne(_ arguments: [String: Any], services: Services) async -> Result<Any, Failure> {
        guard let rawKey = arguments["key"] as? String else {
            return .failure(Failure(message: "key is required."))
        }
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            return .failure(Failure(message: "key is required."))
        }
        guard arguments.keys.contains("value"), let proposedValue = arguments["value"] else {
            return .failure(Failure(message: "value is required."))
        }

        let current = services.settings.get()
        let next: Config
        do {
            next = try SettingsCatalog.validate(key: key, value: proposedValue, current: current)
        } catch let error as APIError {
            return .failure(Failure(message: error.message))
        } catch {
            return .failure(Failure(message: error.localizedDescription))
        }

        let previousLeaves = SettingsCatalog.flatten(current)
        let previousValue = previousLeaves[key] ?? NSNull()

        if let approval = SettingsCatalog.approvalNeeded(key: key, current: current, next: next) {
            let approved = await services.approve(approval)
            guard approved else {
                return .failure(Failure(message: "The user declined changing \(key). Nothing was changed."))
            }
            // Re-read after awaiting user approval so a concurrent edit to this key is never silently overwritten.
            let latest = services.settings.get()
            let latestLeaves = SettingsCatalog.flatten(latest)
            let latestValue = latestLeaves[key] ?? NSNull()
            let beforeData = try? JSONSerialization.data(withJSONObject: ["v": previousValue], options: [.sortedKeys])
            let latestData = try? JSONSerialization.data(withJSONObject: ["v": latestValue], options: [.sortedKeys])
            if beforeData != latestData {
                return .failure(Failure(message: "\(key) changed while waiting for approval. Read the latest value and try again."))
            }
        }

        let liveBefore = services.settings.get()
        do {
            let updated = try services.settings.set(key: key, value: proposedValue)
            let updatedLeaves = SettingsCatalog.flatten(updated)
            let newValue = updatedLeaves[key] ?? NSNull()
            return .success([
                "key": key,
                "previousValue": previousValue,
                "value": newValue,
                "changed": updated != liveBefore,
            ])
        } catch let error as APIError {
            return .failure(Failure(message: error.message))
        } catch {
            return .failure(Failure(message: error.localizedDescription))
        }
    }

    // MARK: - Known speakers

    private static func speakersPayload(services: Services) -> [String: Any] {
        let config = services.settings.get()
        guard let meetings = services.meetings else {
            return [
                "recogniseSpeakers": config.meetings.recogniseSpeakers,
                "locked": false,
                "hasVoiceStore": false,
                "speakers": [[String: Any]](),
            ]
        }
        let locked = meetings.voicesLocked
        let voices = locked ? [] : meetings.voiceprints()
        let iso = ISO8601DateFormatter()
        let items: [[String: Any]] = voices.map { voice in
            [
                "id": voice.id,
                "name": voice.name,
                "minutesOfSpeech": (voice.seconds / 6.0).rounded() / 10.0,
                "secondsOfSpeech": Int(voice.seconds.rounded()),
                "confirmedMeetings": voice.confirmedMeetings,
                "updatedAt": iso.string(from: voice.updated),
            ]
        }
        return [
            "recogniseSpeakers": config.meetings.recogniseSpeakers,
            "locked": locked,
            "hasVoiceStore": meetings.hasVoiceFile,
            "speakers": items,
        ]
    }

    private static func resolveSpeaker(_ arguments: [String: Any], meetings: MeetingsAPI) -> Result<StoredVoice, Failure> {
        let voices = meetings.voiceprints()
        if let id = (arguments["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
            guard let found = voices.first(where: { $0.id == id }) else {
                return .failure(Failure(message: "no stored voice with id \"\(id)\""))
            }
            return .success(found)
        }
        if let name = (arguments["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            let matches = voices.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            guard let found = matches.first else {
                return .failure(Failure(message: "no stored voice named \"\(name)\""))
            }
            guard matches.count == 1 else {
                return .failure(Failure(message: "multiple voices match \"\(name)\"; pass id instead"))
            }
            return .success(found)
        }
        return .failure(Failure(message: "id or name is required."))
    }

    private static func renameSpeaker(_ arguments: [String: Any], services: Services) async -> Result<Any, Failure> {
        guard let meetings = services.meetings else {
            return .failure(Failure(message: "Known speakers are not available right now."))
        }
        if meetings.voicesLocked {
            return .failure(Failure(message: "Voices are locked waiting for Keychain access."))
        }
        guard let newName = arguments["new_name"] as? String else {
            return .failure(Failure(message: "new_name is required."))
        }
        let target: StoredVoice
        switch resolveSpeaker(arguments, meetings: meetings) {
        case .success(let voice): target = voice
        case .failure(let error): return .failure(error)
        }
        do {
            try await meetings.renameVoice(target.id, to: newName)
            let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
            return .success([
                "id": target.id,
                "previousName": target.name,
                "name": trimmed,
                "minutesOfSpeech": (target.seconds / 6.0).rounded() / 10.0,
                "confirmedMeetings": target.confirmedMeetings,
            ])
        } catch let error as APIError {
            return .failure(Failure(message: error.message))
        } catch {
            return .failure(Failure(message: error.localizedDescription))
        }
    }

    private static func forgetSpeaker(_ arguments: [String: Any], services: Services) async -> Result<Any, Failure> {
        guard let meetings = services.meetings else {
            return .failure(Failure(message: "Known speakers are not available right now."))
        }
        let forgetAll = (arguments["all"] as? Bool) == true
        if forgetAll {
            let voices = meetings.voicesLocked ? [] : meetings.voiceprints()
            guard !voices.isEmpty || meetings.hasVoiceFile else {
                return .failure(Failure(message: "There are no stored voices to forget."))
            }
            let detail = meetings.voicesLocked
                ? "An agent wants to permanently delete the locked speaker voiceprint store."
                : "An agent wants to permanently delete all stored speaker voiceprints (\(voices.count) known)."
            let approval = DesktopApproval(
                title: "Forget all known voices?",
                detail: detail
            )
            let approved = await services.approve(approval)
            guard approved else {
                return .failure(Failure(message: "The user declined forgetting all voices. Nothing was changed."))
            }
            meetings.forgetAllVoices()
            return .success(["forgottenAll": true, "count": voices.count])
        }

        if meetings.voicesLocked {
            return .failure(Failure(message: "Voices are locked waiting for Keychain access."))
        }
        let target: StoredVoice
        switch resolveSpeaker(arguments, meetings: meetings) {
        case .success(let voice): target = voice
        case .failure(let error): return .failure(error)
        }
        let minutes = Int((target.seconds / 60.0).rounded())
        let approval = DesktopApproval(
            title: "Forget voice \"\(target.name)\"?",
            detail: "An agent wants to permanently forget the stored voiceprint for \"\(target.name)\" (\(minutes) min of speech)."
        )
        let approved = await services.approve(approval)
        guard approved else {
            return .failure(Failure(message: "The user declined forgetting \"\(target.name)\". Nothing was changed."))
        }
        do {
            try meetings.forgetVoice(target.id)
            return .success(["forgotten": true, "id": target.id, "name": target.name])
        } catch let error as APIError {
            return .failure(Failure(message: error.message))
        } catch {
            return .failure(Failure(message: error.localizedDescription))
        }
    }

    // MARK: - Non-Config Read-Only Sections

    private static func nonConfigSection(_ section: String, services: Services, detailed: Bool) async -> [String: Any] {
        let description = SettingsCatalog.sectionDescriptions[section] ?? section
        switch section {
        case "speakers":
            var payload = speakersPayload(services: services)
            payload["section"] = section
            payload["description"] = description
            payload["readOnly"] = false
            payload["tools"] = ["settings_speakers_list", "settings_speakers_rename", "settings_speakers_forget"]
            return payload

        case "apiKeys":
            // Secrets never leave Keychain: return only titles, ids, feature assignments, and boolean isSet.
            let keys = services.apiKeys.keys.map { entry -> [String: Any] in
                [
                    "id": entry.id,
                    "title": entry.title,
                    "isSet": true,
                    "usedBy": services.apiKeys.uses(of: entry.id).map(\.featureName),
                ]
            }
            let features = APIKeyUse.allCases.map { use -> [String: Any] in
                let title = services.apiKeys.selectedTitle(for: use)
                var row: [String: Any] = [
                    "feature": use.rawValue,
                    "displayName": use.featureName,
                    "isSet": title != nil,
                ]
                if let title { row["keyTitle"] = title }
                return row
            }
            return [
                "section": section,
                "description": description,
                "readOnly": true,
                "keys": keys,
                "features": features,
            ]

        case "permissions":
            let rows = await services.permissions?.refresh() ?? []
            let items: [[String: Any]] = rows.map { row in
                [
                    "permission": row.permission.rawValue,
                    "title": row.title,
                    "status": row.statusText,
                    "granted": row.status == .granted,
                ]
            }
            return [
                "section": section,
                "description": description,
                "readOnly": true,
                "permissions": items,
            ]

        case "connections":
            let signedIn = services.composio?.isSignedIn ?? false
            let usesKey = services.composio?.usesAPIKey ?? false
            let apps: [[String: Any]] = (services.composio?.apps ?? []).map { app in
                var entry: [String: Any] = ["slug": app.slug, "name": app.name, "connected": app.connected]
                if let account = app.account { entry["account"] = account }
                return entry
            }
            return [
                "section": section,
                "description": description,
                "readOnly": true,
                "composioSignedIn": signedIn,
                "composioUsesAPIKey": usesKey,
                "apps": apps,
            ]

        case "writingStyle":
            let rules: [[String: Any]] = (services.writingStyle?.list() ?? []).map { rule in
                var entry: [String: Any] = [
                    "id": rule.id,
                    "text": rule.text,
                    "scope": rule.scope.description,
                    "enabled": rule.enabled,
                    "source": rule.source.rawValue,
                ]
                if let scopeName = rule.scopeName { entry["scopeName"] = scopeName }
                return entry
            }
            return [
                "section": section,
                "description": description,
                "readOnly": true,
                "rules": rules,
            ]

        case "prompts":
            let list: [[String: Any]] = (services.prompts?.list() ?? []).map { prompt in
                var entry: [String: Any] = [
                    "id": prompt.id,
                    "title": prompt.title,
                    "state": "\(prompt.state)",
                    "placeholders": prompt.placeholders,
                    "required": prompt.required,
                ]
                if detailed {
                    entry["text"] = prompt.text
                    entry["defaultText"] = prompt.defaultText
                }
                return entry
            }
            return [
                "section": section,
                "description": description,
                "readOnly": true,
                "prompts": list,
            ]

        case "desktopTriggers":
            let rows: [[String: Any]] = (services.desktop?.triggerRows ?? []).map { row in
                [
                    "id": row.id.uuidString,
                    "line": row.line,
                    "enabled": row.rule.enabled,
                ]
            }
            return [
                "section": section,
                "description": description,
                "readOnly": true,
                "triggers": rows,
            ]

        default:
            return ["section": section, "description": description, "readOnly": true]
        }
    }
}
