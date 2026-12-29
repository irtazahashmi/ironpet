import Foundation
import IronPetCore
import IronPetKit

/// A device that asks to pair gets a bubble with Allow and Deny, and a device that paired with a code gets one with Remove, as the Swift app
/// shows them. A desktop app lists their buttons (`GET /v1/bubbles`) and presses them; a phone lists none, because the bubbles are Mac-only.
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
        // A device that paired with a code is in already. The notice names it and offers Remove.
        service.onDevicePaired = { [service] device, local in
            guard !local else { return }
            Task { @MainActor in
                store.show(BubbleBuilders.remotePairedBubble(device, machine: service.hostName(), remove: {
                    service.revoke(device.id)
                    store.dismiss(BubbleBuilders.remotePairedID(device.id))
                }))
            }
        }
        service.onPairingResolved = { id in
            Task { @MainActor in store.dismiss(BubbleBuilders.remotePairingID(id)) }
        }
    }
}
