import Foundation
import IronPetCore
import IronPetKit

/// A device that asks to pair gets a bubble with Allow and Deny, as the Swift app shows one. The app on this computer lists its buttons
/// (`GET /v1/bubbles`) and presses them; a device on another computer lists none, because the bubble is Mac-only.
extension HostApp {
    /// Shows the bubble on `store` when a request arrives and takes it down when the request is answered or runs out. `previous` is called too, so
    /// the standard input prompt of a host started by hand still works.
    func showPairingBubbles(on store: BubbleStore, previous: (@Sendable (RemotePairingRequest) -> Void)? = nil) {
        let service = service
        service.onPairingRequest = { [service] request in
            previous?(request)
            Task { @MainActor in
                store.show(BubbleBuilders.remotePairingBubble(request, machine: service.hostName(), allow: { service.decide(request.id, allow: true) },
                                              deny: { service.decide(request.id, allow: false) }))
            }
        }
        service.onPairingResolved = { id in
            Task { @MainActor in store.dismiss(BubbleBuilders.remotePairingID(id)) }
        }
    }
}
