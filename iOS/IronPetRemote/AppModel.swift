import Foundation
import IronPetKit
import Observation

/// Paired or not. Every screen that gets a 401 calls `handleUnauthorized`, which deletes the token and shows pairing again.
@MainActor @Observable
final class AppModel {
    enum Phase: Equatable {
        /// No server is paired. The app shows the pairing screen and "Try the demo", nothing else.
        case unpaired
        case paired(PairedDevice)
        /// The tabs run against `demo`, a sample Mac inside the app. It lives in memory only, so a relaunch shows the pairing screen again.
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
    /// Where the event socket keeps the last event it applied. Pairing or unpairing forgets it.
    @ObservationIgnored private let resumeDefaults: UserDefaults

    /// The pairing in the Keychain, read again after each change. It holds the one server this phone is paired with.
    private(set) var pairings: PairedDevices

    init(store: CredentialStore, resumeDefaults: UserDefaults = .standard) {
        self.store = store
        self.resumeDefaults = resumeDefaults
        var all = store.loadAll()
        // A phone that was paired with several computers keeps the current one, and drops the others from the Keychain.
        if let current = all.current, all.devices.count > 1 {
            all = PairedDevices([current], currentID: current.deviceID)
            try? store.saveAll(all)
        }
        pairings = all
        let device = all.current
        // The first-launch choice between a remote and a phone that runs on its own is gone. Any pairing in the Keychain shows the
        // Mac's tabs, and the phone's own data (the standalone database) is there whatever the old choice was.
        phase = device.map(Phase.paired) ?? .unpaired
    }

    /// The one computer this phone is paired with and syncs with: the current pairing. Nil in the demo and with none paired.
    var server: PairedDevice? {
        if phase == .demo { return nil }
        return pairings.current
    }

    /// A computer paired from Settings ("Pair a computer"). It replaces the server, and the tabs switch to it. What was pulled from the
    /// server before stays in the cache until the pull of the new one has replaced it.
    func addPairing(_ device: PairedDevice) throws {
        let before = store.loadAll().current?.deviceID
        let devices = PairedDevices([device], currentID: device.deviceID)
        try store.saveAll(devices)
        pairings = devices
        if before != device.deviceID { usePairing(device) }
    }

    /// Forgets the pairing on this phone: its token leaves the Keychain. Returns the pairing, so the caller can tell the server. With
    /// none left the phone shows the pairing screen.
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

    /// Removes the pairing on this phone and then asks the server to forget the phone (`DELETE /v1/devices/me`) once. A server that
    /// cannot be reached keeps the row until the user removes it there. Data already synced stays.
    func forget(deviceID: String) {
        guard let device = removePairing(deviceID: deviceID) else { return }
        Task { try? await IronPetClient(endpoint: device.endpoint, token: device.token).revokeSelf() }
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
            // The phone has one server, so a new pairing replaces the others.
            let devices = PairedDevices([device], currentID: device.deviceID)
            try store.saveAll(devices)
            pairings = devices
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

    /// Tells the server to forget this device, then forgets the token whatever the server answered.
    func unpair() async {
        if let device { try? await IronPetClient(endpoint: device.endpoint, token: device.token).revokeSelf() }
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
