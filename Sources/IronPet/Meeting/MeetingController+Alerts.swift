import AppKit
import IronPetMacServer

/// The Swift app's dialogs for the meeting engine, which lives in `IronPetMacServer` and has no window of its own.
extension MeetingController {
    /// Maps an alert response to the button. Buttons are added in the order Save, Continue Recording, Discard.
    static func endChoice(for response: NSApplication.ModalResponse) -> EndChoice {
        switch response {
        case .alertFirstButtonReturn: return .save
        case .alertThirdButtonReturn: return .discard
        default: return .continueRecording
        }
    }

    /// Puts the alerts and the file opener on the controller. `AppDelegate` calls it once.
    func useAppDialogs() {
        confirmConsent = { Self.askConsent() }
        openFile = { MeetingFileOpener.open($0) }
        requestScreenPermission = { ScreenCapture.requestPermission() }
        askDiscard = {
            let alert = NSAlert()
            alert.messageText = "Discard this meeting?"
            alert.informativeText = "The recording, the transcript and everything transcribed so far are deleted."
            alert.addButton(withTitle: "Discard")
            alert.addButton(withTitle: "Keep Recording")
            alert.buttons.first?.hasDestructiveAction = true
            return alert.runModal() == .alertFirstButtonReturn
        }
        askEnd = {
            let alert = NSAlert()
            alert.messageText = "End this recording?"
            alert.informativeText = "Save keeps the transcript and notes. Discard deletes the recording and everything transcribed so far."
            if let icon = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 40, weight: .regular)
                    .applying(.init(paletteColors: [.systemRed]))) {
                alert.icon = icon
            }
            alert.addButton(withTitle: "Save")
            let keep = alert.addButton(withTitle: "Continue Recording")
            keep.keyEquivalent = "\u{1b}"
            let discardButton = alert.addButton(withTitle: "Discard")
            discardButton.hasDestructiveAction = true
            return Self.endChoice(for: alert.runModal())
        }
    }

    /// The one-time notice before the first meeting.
    static func askConsent() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Tell the people on the call"
        alert.informativeText = """
            ironpet records your microphone and the audio of the app you pick, sends it to the transcription \\
            server from Settings → Voice, and writes a transcript to ~/.ironpet/meetings. The audio files stay \\
            there too.

            Recording other people without their consent is illegal in many places. Tell everyone on the call, or in \\
            the room, before you start. The meeting panel stays on screen for as long as ironpet is recording.
            """
        alert.addButton(withTitle: "I Will Tell Them")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }
}

/// Opens meeting markdown in TextEdit, because the system default for .md may be an app that shows nothing.
/// Falls back to revealing the file in Finder when TextEdit cannot open it.
enum MeetingFileOpener {
    static let textEditID = "com.apple.TextEdit"

    static func open(
        _ url: URL,
        appURL: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
        openWith: (URL, URL) -> Void = { file, app in
            NSWorkspace.shared.open([file], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        },
        reveal: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    ) {
        if let app = appURL(textEditID) { openWith(url, app) } else { reveal(url) }
    }
}
