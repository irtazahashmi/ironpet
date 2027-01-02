import IronPetKit
import Observation

/// What the paired phone runs itself: its cache of the server's data, the run that sends its edits and pulls, and the tool channel the server calls. One
/// of it lives as long as the app, so the phone's sessions, inbox and memory are the same behind every tab.
@MainActor
final class PhoneCore {
    let cache: PhoneCache
    let sync: ServerSync
    /// The tool channel to the server. It can list and call the phone's tools only while one is open, which is while the app is in front.
    let toolLinks: PhoneToolLinks

    init(model: AppModel, cache: PhoneCache? = nil) {
        let cache = cache ?? PhoneCache()
        self.cache = cache
        let audio = MeetingAudioSync(storage: cache.meetingAudio)
        // Read at each pass, so a limit another device set reaches the next fetch.
        audio.limit = { [database = cache.database] in database.keepRecordings.maxAge }
        audio.onFetched = { [weak cache] in Task { @MainActor in cache?.meetingsModel.reload() } }
        sync = ServerSync(model: model, database: cache.database, directory: cache.directory, recordings: cache.recordings, audio: audio, applied: { [weak cache] in
            cache?.refreshSyncedSession()
            cache?.refreshPet()
            // A limit another device set applies to this phone's audio.
            cache?.removeExpiredAudio()
        })
        // A server that answers 401 to a chat has removed this phone. The pairing goes the way the sync run's own 401 sends it.
        cache.sessionChats.onUnauthorized = { [weak sync = self.sync] pairing in Task { @MainActor in sync?.revoked(deviceID: pairing.deviceID) } }
        // Local housekeeping: at launch, so meetings recorded before the setting existed are covered, and then once a day while the app runs.
        cache.removeExpiredAudio()
        Task { @MainActor [weak cache] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(86400))
                cache?.removeExpiredAudio()
            }
        }
        toolLinks = PhoneToolLinks(host: Self.toolHost(calendar: EventKitCalendar())) { device in
            IronPetClient(endpoint: device.endpoint, token: device.token).openToolChannel()
        }
        toolLinks.follow(model.server.map { [$0] } ?? [])
    }

    /// What the server can call on this phone: the calendar and reminders, and nothing else.
    static func toolHost(calendar: any DeviceCalendarHost) -> PhoneToolHost {
        PhoneToolHost(tools: { CalendarTools.all(calendar) })
    }
}
