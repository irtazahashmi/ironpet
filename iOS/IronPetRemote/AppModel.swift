import Foundation
import IronPetKit
import Observation

/// Paired or not. Every screen that gets a 401 calls `handleUnauthorized`, which deletes the token and shows pairing again.
@MainActor @Observable
final class AppModel {
    enum Phase: Equatable {
        /// A fresh install: the user has not yet chosen between a remote for a Mac and running on the phone.
        case choosing
        case standalone
        case unpaired
        case paired(PairedDevice)
        /// The tabs run against `demo`, a sample Mac inside the app. It lives in memory only, so a relaunch shows pairing again.
        case demo
    }

    private(set) var phase: Phase
    /// The sample Mac while the demo runs.
    private(set) var demo: DemoMac?
    /// A line for the pairing screen, such as why the app is back there.
    var notice: String?
    /// Set when the Mac stopped accepting this phone. The pairing screen shows it once as a sheet with the one action that fixes it.
    var problem: NetworkHealth.Problem?
    @ObservationIgnored let store: CredentialStore
    /// Where the event socket keeps the last event it applied. Pairing or unpairing forgets it.
    @ObservationIgnored private let resumeDefaults: UserDefaults

    @ObservationIgnored let modeStore: UsageModeStore

    init(store: CredentialStore, resumeDefaults: UserDefaults = .standard, modeStore: UsageModeStore = UsageModeStore()) {
        self.store = store
        self.resumeDefaults = resumeDefaults
        self.modeStore = modeStore
        let device = store.load()
        switch modeStore.startingMode(hasPairedDevice: device != nil) {
        case .none: phase = .choosing
        case .standalone: phase = .standalone
        case .remote: phase = device.map(Phase.paired) ?? .unpaired
        }
        // A phone paired before the choice existed counts as a remote from now on.
        if modeStore.mode == nil, device != nil { modeStore.mode = .remote }
    }

    var mode: UsageMode? {
        switch phase {
        case .choosing: return nil
        case .standalone: return .standalone
        case .unpaired, .paired, .demo: return .remote
        }
    }

    /// Saves the choice and shows its first screen. Credentials, chats, memory and connections are never deleted by a switch, so going
    /// back later finds them.
    func choose(_ mode: UsageMode) {
        modeStore.mode = mode
        switch mode {
        case .standalone: phase = .standalone
        case .remote: phase = store.load().map(Phase.paired) ?? .unpaired
        }
    }

    /// The Mac the standalone phone syncs its data with: the current one of its pairings, if any. Nil in remote mode, which keeps no
    /// data and runs no sync. A loop per Mac comes with sync step 3c.
    var syncDevice: PairedDevice? {
        guard phase == .standalone else { return nil }
        return store.load()
    }

    /// A sync named the node id of the Mac paired as `deviceID`, which a pairing made before node ids were exchanged lacks. It is kept
    /// with the pairing in the Keychain.
    func learnedNode(_ nodeID: String, deviceID: String) {
        guard var device = store.loadAll().devices.first(where: { $0.deviceID == deviceID }), device.nodeID != nodeID else { return }
        device.nodeID = nodeID
        store.update(device)
    }

    var device: PairedDevice? {
        if case .paired(let device) = phase { return device }
        return nil
    }

    func completePairing(_ device: PairedDevice) {
        do {
            // A resume point from the Mac paired before is no use to this one.
            DefaultsResumeStore.clearAll(defaults: resumeDefaults)
            try store.save(device)
            notice = nil
            phase = .paired(device)
        } catch {
            notice = error.localizedDescription
        }
    }

    func handleUnauthorized() {
        guard device != nil else { return }
        store.delete()
        DefaultsResumeStore.clearAll(defaults: resumeDefaults)
        FileChatCache.clearAll()
        forgetPresence()
        notice = "The Mac no longer accepts this device. Pair it again."
        problem = .pairingExpired
        phase = .unpaired
    }

    /// Tells the Mac to forget this device, then forgets the token whatever the Mac answered.
    func unpair() async {
        if let device {
            try? await IronPetClient(endpoint: device.endpoint, token: device.token).revokeSelf()
        }
        store.delete()
        DefaultsResumeStore.clearAll(defaults: resumeDefaults)
        FileChatCache.clearAll()
        forgetPresence()
        notice = nil
        phase = .unpaired
    }

    /// Opens the tabs with sample data, for someone without a Mac (and App Review). It reads and writes no credential, outbox, chat cache
    /// or resume point, so pairing afterwards starts exactly as it would have.
    func startDemo() {
        guard phase == .unpaired else { return }
        notice = nil
        problem = nil
        demo = DemoMac()
        phase = .demo
    }

    func exitDemo() {
        guard phase == .demo else { return }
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
