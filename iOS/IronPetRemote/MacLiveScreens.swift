import IronPetKit
import SwiftUI

/// The screens of the paired Mac that the phone still reads live, while that Mac answers. Each waits for the sync of its data:
/// Agents #939, Alerts #940, Today #941, the live Pet #942. Screen text has no issue yet and is undecided. Every other tab reads the
/// phone's own database (`AppTabs`).
@MainActor
final class MacLiveScreens {
    let pairing: PairedDevice
    let client: IronPetClient
    let events: SharedEventSource
    let network: NetworkHealth
    let pet: PetModel
    let today: TodayModel
    let agents: AgentsModel
    let alerts: AlertsModel
    let screen: ScreenModel
    /// The Mac's own settings, shown beside the phone's in Settings.
    let settings: PhoneSettingsModel
    let voice: VoiceModel
    /// Files shared from another app that wait for the Mac, and recordings an earlier version left in the queue. They go out while the Mac answers.
    let uploads: MeetingUploadsModel
    private var reconnectTask: Task<Void, Never>?
    /// A change event of this Mac asks its sync loop to run now.
    private let nudge: SyncNudge

    /// `network` is the phone's own health, the one the strip on the tabs follows, so a read that fails here and a sync that fails say the same thing.
    init(pairing: PairedDevice, model: AppModel, network: NetworkHealth, sync: StandaloneSync) {
        self.pairing = pairing
        self.network = network
        let backend = TabsBackend.paired(pairing)
        let client = backend.client
        self.client = client
        let events = backend.events
        self.events = events
        let unauthorized: () -> Void = { [weak model] in model?.handleUnauthorized() }
        let pet = PetModel(client: client, events: events, cache: AssetCache(directory: backend.assetsDirectory), network: network, onUnauthorized: unauthorized)
        // The Home Screen widget and the Live Activity show the real pet.
        pet.publishesPresence = true
        self.pet = pet
        today = TodayModel(client: client, events: events, network: network, onUnauthorized: unauthorized)
        agents = AgentsModel(client: client, events: events, network: network, onUnauthorized: unauthorized)
        alerts = AlertsModel(client: client, events: events, network: network, onUnauthorized: unauthorized)
        screen = ScreenModel(client: client, events: events, gate: TranscriptGate(authenticator: backend.authenticator, reason: "Show screen text"),
                             network: network, onUnauthorized: unauthorized)
        settings = PhoneSettingsModel(client: client, events: events, network: network, onUnauthorized: unauthorized)
        voice = backend.makeVoice()
        let deviceID = pairing.deviceID
        nudge = SyncNudge(events: events, nudge: { [weak sync] in sync?.syncNow(deviceID: deviceID) })
        uploads = MeetingUploadsModel(queue: backend.uploads, transport: client, recordings: backend.recordings, recordingTransport: client)
    }

    func start() {
        // Set here and not in `init`: SwiftUI builds and drops instances, and only the one that starts may own the shared health.
        network.onPathReturned = { [events] in events.reconnectNow() }
        network.startPathMonitor()
        settings.start(); alerts.start(); pet.start()
        nudge.start()
        uploads.kick()
        let reconnects = network.reconnects()
        reconnectTask = Task { [uploads] in
            for await _ in reconnects { uploads.retryNow() }
        }
    }

    func stop() {
        reconnectTask?.cancel()
        nudge.stop()
        uploads.stop()
        voice.stop()
        network.stopPathMonitor()
        pet.stop(); today.stop(); agents.stop(); alerts.stop(); screen.stop(); settings.stop()
        screen.gate.lock()
    }

    /// The app came back to the front: reconnect the socket now instead of after the back-off.
    func becameActive() {
        events.reconnectNow()
        uploads.retryNow()
    }
}
