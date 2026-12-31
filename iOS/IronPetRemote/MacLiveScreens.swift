import IronPetKit
import SwiftUI

/// The paired Mac's own screens and its client. Screen text and the Mac's settings are read live, while that Mac answers. Every other
/// tab reads the phone's own database (`AppTabs`), and so does the Pet tab (#942): `pet` shows the state the Mac synced, and only its
/// tricks, bubble buttons and sheet downloads go to the Mac.
@MainActor
final class MacLiveScreens {
    let pairing: PairedDevice
    let client: IronPetClient
    let events: SharedEventSource
    let network: NetworkHealth
    let pet: PetModel
    let screen: ScreenModel
    /// The Mac's own settings, shown beside the phone's in Settings.
    let settings: PhoneSettingsModel
    let voice: VoiceModel
    /// Files shared from another app that wait for the server, and the recordings this phone made. They go out while the server answers.
    let uploads: MeetingUploadsModel
    private var reconnectTask: Task<Void, Never>?
    private let rediscoverer: MacRediscoverer
    /// A change event of this Mac asks its sync loop to run now.
    private let nudge: SyncNudge

    /// `network` is the phone's own health, the one the strip on the tabs follows, so a read that fails here and a sync that fails say the same thing.
    init(pairing: PairedDevice, model: AppModel, network: NetworkHealth, sync: StandaloneSync, database: StandaloneDatabase, recordings: MeetingRecordingQueue,
         node: @escaping () -> String?) {
        self.pairing = pairing
        self.network = network
        rediscoverer = MacRediscoverer(model: model)
        let backend = TabsBackend.paired(pairing, recordings: recordings)
        let client = backend.client
        self.client = client
        let events = backend.events
        self.events = events
        let unauthorized: () -> Void = { [weak model] in model?.handleUnauthorized() }
        // The pet reads the phone's database, which the sync of this Mac fills, so it has no event socket of its own.
        let pet = PetModel(client: client, events: NoEvents(), cache: AssetCache(directory: backend.assetsDirectory), network: network, onUnauthorized: unauthorized)
        pet.local = LocalPet(database: database, node: node)
        pet.localOnly = true
        // The Home Screen widget and the Live Activity show the real pet, from the synced state while the Mac is away.
        pet.publishesPresence = true
        self.pet = pet
        screen = ScreenModel(client: client, events: events, network: network, onUnauthorized: unauthorized)
        settings = PhoneSettingsModel(client: client, events: events, network: network, onUnauthorized: unauthorized)
        voice = backend.makeVoice()
        let deviceID = pairing.deviceID
        nudge = SyncNudge(events: events, nudge: { [weak sync] in sync?.syncNow(deviceID: deviceID) })
        // The Live Activity of a recording follows it to the server.
        let recorder = MeetingRecorder.shared(for: backend.recordings)
        let reported = MeetingProcessingReport(transport: client) { [weak recorder] id, stage, final in
            Task { @MainActor in recorder?.processing(id, stage, final: final) }
        }
        uploads = MeetingUploadsModel(queue: backend.uploads, transport: client, recordings: backend.recordings, recordingTransport: reported)
    }

    func start() {
        // Set here and not in `init`: SwiftUI builds and drops instances, and only the one that starts may own the shared health.
        network.onPathReturned = { [events] in events.reconnectNow() }
        network.startPathMonitor()
        let deviceID = pairing.deviceID
        network.onUnanswered = { [rediscoverer] in Task { await rediscoverer.macUnanswered(deviceID: deviceID) } }
        settings.start(); pet.start()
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
        network.onUnanswered = nil
        pet.stop(); screen.stop(); settings.stop()
    }

    /// The app came back to the front: reconnect the socket now instead of after the back-off.
    func becameActive() {
        events.reconnectNow()
        uploads.retryNow()
    }
}
