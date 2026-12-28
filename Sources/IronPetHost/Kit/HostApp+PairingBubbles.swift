import Foundation
import IronPetCore
import IronPetKit

/// A device that asks to pair gets a bubble with Allow and Deny, as the Swift app shows one. The app on this computer lists its buttons
/// (`GET /v1/bubbles`) and presses them; a device on another computer lists none, because the bubble is Mac-only.
extension HostApp {
    /// The bubble for a pairing request. The text follows the Swift app's own bubble (`Announcer.remotePairingBubble`).
    static func pairingBubble(_ request: RemotePairingRequest, machine: String, allow: @escaping () -> Void, deny: @escaping () -> Void) -> BubbleDraft {
        let mac = request.kind == .mac
        let lifetime = request.comparison == nil ? RemoteService.codeLifetime : RemoteService.askLifetime
        let body: String
        if let digits = request.comparison {
            body = "Code \(digits). Allow only if this phone shows the same six digits and you just asked to pair it yourself. Allow gives it a token that reads and changes tasks on this Mac."
        } else if mac {
            body = "This Mac asked to pair and sync with this one. It gets the same access as a paired phone. Only allow it if you just pasted the pairing link into it yourself."
        } else {
            body = "This device asked to pair with the remote API. Only allow it if you just scanned the pairing code yourself."
        }
        return BubbleDraft(id: pairingBubbleID(request.id), symbol: request.kind == .windows ? SharedSymbols.sourceComputer : mac ? "laptopcomputer" : SharedSymbols.sourceIPhone,
                           tint: .blue, title: "Allow \(request.deviceName) to connect to \(machine)?", body: body,
                           actions: [.init("allow", "Allow", style: .primary, run: allow), .init("deny", "Deny", style: .destructive, run: deny)],
                           expires: request.created.addingTimeInterval(lifetime), macOnly: true)
    }

    static func pairingBubbleID(_ id: String) -> String { "remote-pairing:\(id)" }

    /// Shows the bubble on `store` when a request arrives and takes it down when the request is answered or runs out. `previous` is called too, so
    /// the standard input prompt of a host started by hand still works.
    func showPairingBubbles(on store: BubbleStore, previous: (@Sendable (RemotePairingRequest) -> Void)? = nil) {
        let service = service
        service.onPairingRequest = { [service] request in
            previous?(request)
            Task { @MainActor in
                store.show(Self.pairingBubble(request, machine: service.hostName(), allow: { service.decide(request.id, allow: true) },
                                              deny: { service.decide(request.id, allow: false) }))
            }
        }
        service.onPairingResolved = { id in
            Task { @MainActor in store.dismiss(Self.pairingBubbleID(id)) }
        }
    }
}
