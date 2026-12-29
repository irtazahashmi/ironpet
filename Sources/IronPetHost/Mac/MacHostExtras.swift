import IronPetCore
import IronPetHostKit

/// The services only a Mac server has. `IronPetHost` calls `install` on macOS before it starts the host.
///
/// A task that moves a Mac service into the server writes its code in a file of its own and adds one line to `attachments`, or to
/// `extensions` when the service needs the listeners to be up or something to stop at shutdown. `main.swift` and `HostApp` stay as they are.
@MainActor
package enum MacHostExtras {
    /// A service that only needs the API: it sets an adapter on it, such as `api.voice.transcoder` or `api.attach(speechModels:)`.
    package struct Attachment {
        package init(_ name: String, _ attach: @escaping @MainActor (IronPetAPI) -> Void) {
            self.name = name
            self.attach = attach
        }

        package let name: String
        package let attach: @MainActor (IronPetAPI) -> Void
    }

    /// Runs before the host listens, in this order. One line each, for example `.init("speech", MacServerSpeech.attach(to:))`.
    package static var attachments: [Attachment] {
        [
            .init("speech", MacServerSpeech.attach(to:)),
        ]
    }

    /// Runs in `HostApp.start` after the listeners are up, and stops in `HostApp.stop`. One line each.
    package static var extensions: [HostApp.Extension] {
        let capture = MacServerCapture()
        return [
            MacServerMeetings.extensionItem,
            MacServerTerminal.extensionItem,
            capture.hostExtension(),
            MacServerDesktopAgent.hostExtension(capture: capture),
            MacServerWispr.hostExtension,
            MacServerReplyDraft.hostExtension(),
        ]
    }

    package static func install(on host: HostApp) {
        for item in attachments { item.attach(host.api) }
        for item in extensions { host.add(item) }
    }
}
