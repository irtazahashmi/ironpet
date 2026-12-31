import IronPetKit
import Observation

/// What the paired phone runs itself: its database, the sync loops with each paired computer, and the tool channel the server calls. One
/// of it lives as long as the app, so the phone's sessions, inbox and memory are the same behind every tab.
@MainActor
final class PhoneCore {
    let agent: StandaloneAgentModel
    let sync: StandaloneSync
    /// The tool channels to the paired Macs. A Mac can list and call the phone's tools only while one is open, which is while the app is in front.
    let toolLinks: PhoneToolLinks

    init(model: AppModel, agent: StandaloneAgentModel? = nil) {
        let agent = agent ?? StandaloneAgentModel()
        self.agent = agent
        // The tool channel reaches the server only. A leaving computer syncs and goes.
        agent.macDevices = { [weak model] in model?.server.map { [$0] } ?? [] }
        let audio = MeetingAudioSync(storage: agent.meetingAudio)
        // Read at each pass, so a limit another device set reaches the next fetch.
        audio.limit = { [database = agent.database] in database.keepRecordings.maxAge }
        audio.onFetched = { [weak agent] in Task { @MainActor in agent?.meetingsModel.reload() } }
        sync = StandaloneSync(model: model, database: agent.database, audio: audio,
                              waitingScopes: { [weak agent] in agent?.sessionChats.waitingScopes($0) ?? [] }, applied: { [weak agent] in
            agent?.refreshSyncedSession()
            agent?.mergeLegacyPet()
            // A limit another device set applies to this phone's audio.
            agent?.removeExpiredAudio()
        })
        // A Mac that answers 401 to a chat has removed this phone. The pairing goes the way the sync loop's own 401 sends it.
        agent.sessionChats.onUnauthorized = { [weak sync = self.sync] pairing in Task { await sync?.revoked(deviceID: pairing.deviceID) } }
        // Local housekeeping: at launch, so meetings recorded before the setting existed are covered, and then once a day while the app runs.
        agent.removeExpiredAudio()
        Task { @MainActor [weak agent] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(86400))
                agent?.removeExpiredAudio()
            }
        }
        let nodeID = agent.database.nodeID
        toolLinks = PhoneToolLinks(host: Self.toolHost(calendar: EventKitCalendar())) { device in
            IronPetClient(endpoint: device.endpoint, token: device.token, node: nodeID).openToolChannel()
        }
        toolLinks.follow(model.server.map { [$0] } ?? [])
    }

    /// What the server can call on this phone: the calendar and reminders, and nothing else.
    static func toolHost(calendar: any DeviceCalendarHost) -> PhoneToolHost {
        PhoneToolHost(tools: { CalendarTools.all(calendar) })
    }
}
