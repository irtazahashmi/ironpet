import Foundation
import WatchConnectivity

/// Receives pairing handoff messages from the companion iPhone over WatchConnectivity.
/// Never logs message contents or device tokens.
final class WatchConnectivityReceiver: NSObject, WCSessionDelegate {
    private let onMessage: @MainActor ([String: Any]) -> Bool

    init(onMessage: @escaping @MainActor ([String: Any]) -> Bool) {
        self.onMessage = onMessage
        super.init()
    }

    func start() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        if session.activationState != .activated {
            session.activate()
        }
    }

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {}

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        Task { @MainActor [onMessage] in
            _ = onMessage(message)
        }
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        Task { @MainActor [onMessage] in
            let ok = onMessage(message)
            replyHandler(["ok": ok])
        }
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor [onMessage] in
            _ = onMessage(applicationContext)
        }
    }
}
