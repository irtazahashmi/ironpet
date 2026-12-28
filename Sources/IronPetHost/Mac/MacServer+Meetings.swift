import IronPetCore
import IronPetHostKit
import IronPetKit

/// Meetings on the Mac server: the speaker recognition of FluidAudio and the audio codec the Mac and the phone exchange. The server
/// transcribes an uploaded recording with the speech engine of `MacServerSpeech`, finds the speakers, names them from the voice
/// store and has the host's agent write the summary, as the Swift app does for a meeting.
package enum MacServerMeetings {
    /// The call monitor while the host runs. One host runs per process.
    private static var running: MacServerCalls?

    package static var extensionItem: HostApp.Extension {
        .init(name: "meetings", startup: { host in
            attach(to: host.api, database: host.database)
            let recorder = host.api.meetings
            let calls = MacServerCalls(
                bubbles: host.api.bubbles, config: .shared,
                recorder: .init(canRecord: { recorder.recordingSupported }, isBusy: { !["idle", "done"].contains(recorder.status.phase) },
                                isRecording: { recorder.status.phase == "recording" }, record: { _, _ in }, stop: { try? recorder.stopRecording() }))
            calls.start(settings: host.api.settings)
            running = calls
        }, shutdown: { _ in running?.stop(); running = nil })
    }

    /// Sets the Mac diarizer, the audio decoder and encoder, and starts the pass over the meetings designated to this Mac.
    @MainActor
    package static func attach(to api: IronPetAPI, database: Database, models: SpeakerModels = .shared) {
        let regenerator = api.meetings.regenerator
        regenerator.diarizer = FluidDiarizer()
        regenerator.speakerModelsReady = { MainActor.assumeIsolated { models.isReady } }
        api.meetings.importer.transcoder = MacAudioTranscoder()
        // `startSync` attached the sync clients with no encoder, so the audio of a meeting could not be compressed.
        api.meetings.audio.encoder = AACMeetingAudio()
        api.attach(meetingProcessing: database, decode: { try AACMeetingAudio.decode($0) })
    }
}
