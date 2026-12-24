import Foundation
import IronPetKit
import Observation

@MainActor @Observable
final class PairingModel {
    enum State: Equatable {
        case idle
        case connecting
        /// The Mac shows "Allow <device>?".
        case waiting
        case denied
        case failed(String)
    }

    /// What the pairing screen says when the Mac's owner pressed Deny.
    static let deniedMessage = "The Mac denied this device."

    /// What the pairing screen says for an http link to a Tailscale host. The Tailscale exception in Info.plist would let it through.
    static let unencryptedMessage = "That link is not encrypted. On your Mac, set an https address in Settings › Devices, then make a new code."

    var linkText = ""
    private(set) var state: State = .idle
    @ObservationIgnored var pollInterval: Duration = .seconds(1)
    @ObservationIgnored let deviceName: String
    /// The phone's node id, sent so the Mac lists it as a sync peer. Read when pairing starts.
    @ObservationIgnored let nodeID: () -> String?
    /// Called with the new pairing. A sheet that owns the model sets it once it is on screen.
    @ObservationIgnored var onPaired: (PairedDevice) -> Void
    @ObservationIgnored private var task: Task<Void, Never>?

    init(deviceName: String, nodeID: @escaping () -> String? = { nil }, onPaired: @escaping (PairedDevice) -> Void) {
        self.deviceName = deviceName
        self.nodeID = nodeID
        self.onPaired = onPaired
    }

    var isBusy: Bool { state == .connecting || state == .waiting }

    func submit(_ text: String) {
        guard !isBusy else { return }
        let link: PairingLink
        do { link = try PairingLink(parsing: text) } catch {
            state = .failed("This is not an IronPet pairing link. It starts with ironpet://pair.")
            return
        }
        if link.baseURL.scheme?.lowercased() == "http", TailnetHost.contains(link.baseURL.host ?? "") {
            state = .failed(Self.unencryptedMessage)
            return
        }
        state = .connecting
        let flow = PairingFlow(link: link, deviceName: deviceName, nodeID: nodeID(), kind: .phone, pollInterval: pollInterval)
        task = Task { [weak self] in
            do {
                let device = try await flow.run { Task { @MainActor in self?.markWaiting() } }
                self?.finish(device)
            } catch is CancellationError {
                self?.state = .idle
            } catch ClientError.pairingDenied {
                self?.state = .denied
            } catch {
                self?.state = .failed(error.localizedDescription)
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        state = .idle
    }

    private func markWaiting() { if state == .connecting { state = .waiting } }

    private func finish(_ device: PairedDevice) {
        task = nil
        state = .idle
        linkText = ""
        onPaired(device)
    }
}
