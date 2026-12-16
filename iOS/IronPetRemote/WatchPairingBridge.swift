import Foundation
import IronPetKit
import SwiftUI
import WatchConnectivity

/// Wraps `WCSession` on the iPhone to send the watch pairing handoff payload. Never logs the payload or its token.
final class WatchPairingBridge: NSObject, WatchHandoffSession, WCSessionDelegate {
    static let shared = WatchPairingBridge()

    private override init() {
        super.init()
        activate()
    }

    func activate() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        if session.delegate == nil {
            session.delegate = self
        }
        if session.activationState != .activated {
            session.activate()
        }
    }

    var isReachable: Bool {
        guard WCSession.isSupported() else { return false }
        let session = WCSession.default
        if session.activationState != .activated {
            activate()
        }
        return session.isReachable
    }

    func sendPairingMessage(_ message: [String: Any]) async throws {
        guard WCSession.isSupported() else {
            throw WatchPairingError.watchNotReachable
        }
        let session = WCSession.default
        guard session.isReachable else {
            throw WatchPairingError.watchNotReachable
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            session.sendMessage(
                message,
                replyHandler: { _ in
                    continuation.resume(returning: ())
                },
                errorHandler: { error in
                    continuation.resume(throwing: WatchPairingError.handoffFailed(error.localizedDescription))
                }
            )
        }
    }

    // MARK: WCSessionDelegate

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {}

    func sessionDidBecomeInactive(_ session: WCSession) {}

    func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }
}

/// Settings section shown on a paired iPhone to mint a separate watch token on the Mac and hand it off to Apple Watch.
struct WatchPairingSection: View {
    let device: PairedDevice
    @State private var model: WatchPairingModel

    init(device: PairedDevice, session: any WatchHandoffSession = WatchPairingBridge.shared) {
        self.device = device
        _model = State(initialValue: WatchPairingModel(pairedDevice: device, session: session))
    }

    var body: some View {
        Section {
            Button {
                Task { await model.pairWatch() }
            } label: {
                HStack {
                    Label("Pair Apple Watch", systemImage: "applewatch")
                    Spacer()
                    if model.status == .pairing {
                        ProgressView()
                    }
                }
            }
            .disabled(model.status == .pairing)
            .accessibilityIdentifier("pair-apple-watch")

            switch model.status {
            case .idle, .pairing:
                EmptyView()
            case .paired(let name):
                Label("\(name) paired.", systemImage: SharedSymbols.allow)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("pair-apple-watch-success")
            case .failed(let message):
                Label(message, systemImage: SharedSymbols.warning)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("pair-apple-watch-error")
            }
        } header: {
            Text("Apple Watch")
        } footer: {
            Text("Issues a separate device token on your Mac and sends it to your Apple Watch.")
        }
        .onAppear { WatchPairingBridge.shared.activate() }
    }
}
