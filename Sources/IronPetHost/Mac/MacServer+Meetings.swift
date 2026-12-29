import AppKit
import Foundation
import IronPetCore
import IronPetHostKit
import IronPetKit

/// Opens meeting markdown in TextEdit, because the system default for .md may be an app that shows nothing.
/// Falls back to revealing the file in Finder when TextEdit cannot open it.
package enum MeetingFileOpener {
    package static let textEditID = "com.apple.TextEdit"

    package static func open(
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

/// Meetings on the Mac server: the recorder of the Swift app (`MeetingController`), the speaker recognition of FluidAudio, the audio
/// codec the Mac and the phone exchange, and the call monitor. The server records the microphone and the call audio, transcribes the
/// chunks, finds the speakers, names them from the call window and the voice store, and has the host's agent write the summary, as
/// the Swift app does. The desktop app draws the views from `/v1/meetings/state` and starts a recording with `POST /v1/meetings/start`.
package enum MacServerMeetings {
    /// The call monitor while the host runs. One host runs per process.
    private static var running: MacServerCalls?
    /// The recorder of the running host, for tests.
    package private(set) static var recorder: MeetingController?

    package static var extensionItem: HostApp.Extension {
        .init(name: "meetings", startup: { host in
            attach(to: host.api, database: host.database)
            let controller = makeRecorder(api: host.api, spawner: host.spawner)
            host.api.meetings.attach(recorder: controller, events: host.api.events)
            recorder = controller
            let meetings = host.api.meetings
            let calls = MacServerCalls(
                bubbles: host.api.bubbles, config: .shared,
                recorder: .init(canRecord: { meetings.recordingSupported }, isBusy: { controller.isBusy },
                                isRecording: { controller.phase == .recording },
                                record: { id, _ in try? meetings.startRecording(app: id) }, stop: { controller.stop() }))
            calls.start(settings: host.api.settings)
            running = calls
        }, shutdown: { _ in
            running?.stop()
            running = nil
            recorder = nil
        })
    }

    /// The Mac recorder with what `AppDelegate` gives its own: the summary agent, the key, the voice store, the diarizer and the hooks
    /// that file a finished meeting into memory.
    @MainActor
    package static func makeRecorder(api: IronPetAPI, spawner: ProcessSpawner, models: SpeakerModels = .shared) -> MeetingController {
        let controller = MeetingController()
        let regenerator = api.meetings.regenerator
        controller.spawner = spawner
        controller.keyCache = regenerator.keyCache
        controller.voiceStore = regenerator.voiceStore
        controller.diarizer = regenerator.diarizer
        controller.speakerModelsReady = { MainActor.assumeIsolated { models.isReady } }
        controller.events = api.events
        controller.processesHere = { [weak api] in api?.runsJobs ?? true }
        // The desktop app shows its own notice before the first recording. The server has no window to ask in.
        controller.confirmConsent = { true }
        controller.openFile = { MeetingFileOpener.open($0) }
        controller.regenerateSummaryOf = { [weak regenerator] folder in
            guard let regenerator, let record = MeetingLibrary.record(folder) else { return false }
            return await regenerator.regenerate(record, mode: .summaryOnly)
        }
        controller.onSpeakerNamed = { name, folder in
            _ = EntityMemoryStore.shared.noteMention(EntityMemoryStore.SeenEntity(name: name, type: .person), source: "meeting:" + folder.lastPathComponent)
        }
        controller.onSummaryReady = { [weak controller, weak api] url in
            let folder = url.deletingLastPathComponent()
            if let controller, controller.isRoom {
                api?.meetings.regenerator.rememberVoices(meetingID: folder.lastPathComponent, controller.speakerTable.speakers)
            }
            EntityMemoryStore.shared.index.indexMeeting(folder)
            api?.meetings.reload()
            api?.bubbles.show(BubbleBuilders.meetingSummaryBubble(url, open: { controller?.openFile(url) }))
        }
        return controller
    }

    /// Sets the Mac diarizer, the audio decoder and encoder, and starts the pass over the meetings designated to this Mac.
    @MainActor
    package static func attach(to api: IronPetAPI, database: Database, models: SpeakerModels = .shared) {
        let regenerator = api.meetings.regenerator
        regenerator.diarizer = TrackedDiarizer(FluidDiarizer())
        regenerator.trace = { GraphicsFootprint.start($0) }
        regenerator.speakerModelsReady = { MainActor.assumeIsolated { models.isReady } }
        api.meetings.importer.transcoder = MacAudioTranscoder()
        // `startSync` attached the sync clients with no encoder, so the audio of a meeting could not be compressed.
        api.meetings.audio.encoder = AACMeetingAudio()
        regenerator.decodeAudio = { try AACMeetingAudio.writeChunks(from: $0, into: $1) }
        api.meetings.compactAudio()
        api.attach(meetingProcessing: database, decode: { try AACMeetingAudio.decode($0) })
        // Meetings the last run left unfinished. Only the job host makes meeting text; another Mac leaves it to the host.
        if api.runsJobs { Task { await api.meetings.finishUnfinished() } }
    }
}
