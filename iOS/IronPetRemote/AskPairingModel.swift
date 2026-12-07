import Foundation
import IronPetKit
import Observation

/// Pairing that starts on the phone (issue 704): the phone asks a Mac, shows six digits, and the user presses Allow on the Mac after
/// checking that both screens show the same digits. With an address typed in (the fallback), the phone also shows a short code and a link
/// that go into "Pair with a code" on the Mac.
@MainActor @Observable
final class AskPairingModel {
    enum State: Equatable {
        case idle
        case asking
        /// The Mac has the request. `digits` must match the Mac's screen.
        case comparing(digits: String)
        case denied
        case failed(String)
    }

    private(set) var state: State = .idle
    /// The fallback's code and link, set while it runs.
    private(set) var shortCode: String?
    private(set) var link: String?
    @ObservationIgnored let deviceName: String
    @ObservationIgnored let nodeID: () -> String?
    @ObservationIgnored var onPaired: (PairedDevice) -> Void
    @ObservationIgnored var pollInterval: Duration = .seconds(1)
    @ObservationIgnored private var task: Task<Void, Never>?

    init(deviceName: String, nodeID: @escaping () -> String? = { nil }, onPaired: @escaping (PairedDevice) -> Void) {
        self.deviceName = deviceName
        self.nodeID = nodeID
        self.onPaired = onPaired
    }

    var isBusy: Bool {
        switch state { case .asking, .comparing: true; default: false }
    }

    /// Asks a Mac the phone found on the network. The Mac shows Allow at once.
    func ask(_ baseURL: URL) { start(baseURL, shortCode: nil) }

    /// Asks the Mac at a typed address. The Mac waits for the code to be typed on it before it shows Allow.
    func ask(address: String) {
        guard let url = MacAddress.baseURL(address) else {
            state = .failed("That is not an address. Type the name or number of the Mac and its port, for example my-mac.tailnet.ts.net:47380.")
            return
        }
        let code = ShortPairingCode.generate()
        shortCode = ShortPairingCode.display(code)
        link = ShortPairingCode.link(address: MacAddress.display(url), code: code)
        start(url, shortCode: code)
    }

    private func start(_ baseURL: URL, shortCode code: String?) {
        guard !isBusy else { return }
        state = .asking
        let flow = AskPairingFlow(baseURL: baseURL, deviceName: deviceName, nodeID: nodeID(), shortCode: code, pollInterval: pollInterval)
        task = Task { [weak self] in
            do {
                let device = try await flow.run { digits in Task { @MainActor in self?.showDigits(digits) } }
                self?.finish(device)
            } catch is CancellationError {
                self?.reset()
            } catch ClientError.pairingDenied {
                self?.state = .denied
            } catch ClientError.pairingExpired {
                self?.state = .failed("The Mac did not answer in time. Ask again.")
            } catch {
                self?.state = .failed(error.localizedDescription)
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        reset()
    }

    private func reset() {
        state = .idle
        shortCode = nil
        link = nil
    }

    private func showDigits(_ digits: String) {
        if state == .asking { state = .comparing(digits: digits) }
    }

    private func finish(_ device: PairedDevice) {
        task = nil
        reset()
        onPaired(device)
    }
}
