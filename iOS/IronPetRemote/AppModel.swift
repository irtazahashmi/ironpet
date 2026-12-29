import Foundation
import IronPetKit
import Observation

/// Paired or not. Every screen that gets a 401 calls `handleUnauthorized`, which deletes the token and shows pairing again.
@MainActor @Observable
final class AppModel {
    enum Phase: Equatable {
        /// No computer is paired. The tabs run on the phone's own data, and Settings pairs one at any time.
        case unpaired
        case paired(PairedDevice)
        /// The tabs run against `demo`, a sample Mac inside the app. It lives in memory only, so a relaunch shows the phone's own tabs again.
        case demo
    }

    private(set) var phase: Phase
    /// The sample Mac while the demo runs.
    private(set) var demo: DemoMac?
    /// The tab the user last chose. The phone's own tabs and a computer's tabs are two views of one app, so pairing keeps the user's place.
    @ObservationIgnored var lastTab: AppTab = .pet
    /// A line for the pairing screen, such as why the app is back there.
    var notice: String?
    /// Set when the Mac stopped accepting this phone. The pairing screen shows it once as a sheet with the one action that fixes it.
    var problem: NetworkHealth.Problem?
    @ObservationIgnored let store: CredentialStore
    /// Removed Macs still to be told to forget this phone, sent again every minute until each answers (decision 6 of sync step 3).
    @ObservationIgnored let forgets: PendingForgets
    /// Where the event socket keeps the last event it applied. Pairing or unpairing forgets it.
    @ObservationIgnored private let resumeDefaults: UserDefaults

    /// The Macs in the Keychain, read again after each change, so the Devices section and the sync loops follow them.
    private(set) var pairings: PairedDevices

    init(store: CredentialStore, resumeDefaults: UserDefaults = .standard,
         forget: @escaping PendingForgets.Forget = { try await IronPetClient(endpoint: $0, token: $1).revokeSelf() }) {
        self.store = store
        forgets = PendingForgets(storage: store, forget: forget)
        self.resumeDefaults = resumeDefaults
        let all = store.loadAll()
        pairings = all
        let device = all.current
        // The first-launch choice between a remote and a phone that runs on its own is gone. Any pairing in the Keychain shows the
        // Mac's tabs, and the phone's own data (the standalone database) is there whatever the old choice was.
        phase = device.map(Phase.paired) ?? .unpaired
        forgets.start()
    }

    /// The one computer this phone is paired with and syncs with: the current pairing. Nil in the demo and with none paired.
    var server: PairedDevice? {
        if phase == .demo { return nil }
        return pairings.current
    }

    /// The other pairings, left over from a phone that had several computers or from pairing a new one. Each gets this phone's last
    /// changes once and is then removed (`StandaloneSync`).
    var leaving: [PairedDevice] {
        guard let server else { return [] }
        return pairings.devices.filter { $0.deviceID != server.deviceID }
    }

    /// The computers that get a sync loop: the server and each leaving one. The demo's sample Mac syncs nothing.
    var syncDevices: [PairedDevice] {
        if phase == .demo { return [] }
        return pairings.devices
    }

    /// A computer paired from Settings ("Pair a computer"). It becomes the server, and the tabs switch to it. The computer before it
    /// stays in the list as leaving until its last run.
    func addPairing(_ device: PairedDevice) throws {
        var devices = store.loadAll()
        let before = devices.current?.deviceID
        devices.add(device, makeCurrent: true)
        try store.saveAll(devices)
        pairings = devices
        if before != devices.current?.deviceID, let current = devices.current { usePairing(current) }
    }

    /// Forgets one Mac on this phone: its token leaves the Keychain. Returns the pairing, so the caller can stop its loop and tell the
    /// Mac. Removing the Mac the phone talks to makes the next one current; with none left the phone shows its own tabs.
    @discardableResult
    func removePairing(deviceID: String) -> PairedDevice? {
        var devices = store.loadAll()
        guard let device = devices.devices.first(where: { $0.deviceID == deviceID }) else { return nil }
        let wasCurrent = devices.current?.deviceID == deviceID
        devices.remove(deviceID: deviceID)
        if devices.isEmpty { store.deleteAll() } else { try? store.saveAll(devices) }
        pairings = store.loadAll()
        if wasCurrent, case .paired = phase { usePairing(pairings.current) }
        return device
    }

    /// Removes the pairing on this phone and then asks the Mac to forget the phone (`DELETE /v1/devices/me`). A Mac that cannot be
    /// reached is asked again every minute and at each launch until it answers (`forgets`). Data already synced stays.
    func forget(deviceID: String) {
        guard let device = removePairing(deviceID: deviceID) else { return }
        forgets.add(device)
    }

    /// Shows the tabs for another Mac, or the phone's own when there is none. The resume point, the chat cache and the pet's widget and Live
    /// Activity belong to the Mac before.
    private func usePairing(_ device: PairedDevice?) {
        DefaultsResumeStore.clearAll(defaults: resumeDefaults)
        FileChatCache.clearAll()
        forgetPresence()
        phase = device.map(Phase.paired) ?? .unpaired
    }

    /// The Mac paired as `deviceID` was found at `baseURL` with its node id and certificate. Only its address changes in the Keychain.
    /// The sync loops and the tabs read the new address from `pairings`.
    @discardableResult
    func moveEndpoint(deviceID: String, to baseURL: URL) -> Bool {
        var devices = store.loadAll()
        guard devices.moveEndpoint(deviceID: deviceID, to: baseURL), (try? store.saveAll(devices)) != nil else { return false }
        pairings = devices
        if case .paired(let current) = phase, current.deviceID == deviceID, let moved = devices.devices.first(where: { $0.deviceID == deviceID }) { phase = .paired(moved) }
        return true
    }

    /// A sync named the node id of the Mac paired as `deviceID`, which a pairing made before node ids were exchanged lacks. It is kept
    /// with the pairing in the Keychain.
    func learnedNode(_ nodeID: String, deviceID: String) {
        guard var device = store.loadAll().devices.first(where: { $0.deviceID == deviceID }), device.nodeID != nodeID else { return }
        device.nodeID = nodeID
        store.update(device)
        pairings = store.loadAll()
    }

    var device: PairedDevice? {
        if case .paired(let device) = phase { return device }
        return nil
    }

    func completePairing(_ device: PairedDevice) {
        do {
            try store.save(device)
            pairings = store.loadAll()
            notice = nil
            // A resume point, chat cache or pet from the Mac used before (paired from the Device sheet) is no use with this one.
            usePairing(device)
        } catch {
            notice = error.localizedDescription
        }
    }

    func handleUnauthorized() {
        guard device != nil else { return }
        store.delete()
        pairings = store.loadAll()
        DefaultsResumeStore.clearAll(defaults: resumeDefaults)
        FileChatCache.clearAll()
        forgetPresence()
        notice = "The Mac no longer accepts this device. Pair it again."
        problem = .pairingExpired
        phase = .unpaired
    }

    /// Tells the Mac to forget this device, then forgets the token whatever the Mac answered. A Mac that cannot be reached is asked
    /// again later (`forgets`). The tabs move on to the next paired Mac, or to the phone's own when there is none.
    func unpair() async {
        if let device {
            do { try await IronPetClient(endpoint: device.endpoint, token: device.token).revokeSelf() } catch ClientError.unauthorized {} catch {
                forgets.add(device)
            }
        }
        store.delete()
        pairings = store.loadAll()
        notice = nil
        usePairing(pairings.current)
    }

    /// Opens the tabs with sample data, for someone without a Mac (and App Review). Settings → Devices has the row. It reads and writes no credential, outbox, chat cache
    /// or resume point, so pairing afterwards starts exactly as it would have.
    func startDemo() {
        guard phase == .unpaired else { return }
        notice = nil
        problem = nil
        demo = DemoMac()
        // The demo is a separate place, so it opens on the first tab, as it did when it started from the pairing screen.
        lastTab = .pet
        phase = .demo
    }

    func exitDemo() {
        guard phase == .demo else { return }
        lastTab = .pet
        phase = .unpaired
        demo?.shutdown()
        demo = nil
    }

    /// Drops the Home Screen widget snapshot and any Live Activity so an unpaired phone shows nothing private.
    private func forgetPresence() {
        PetSnapshotStore.clear()
        PetPresence.endAll()
    }
}
