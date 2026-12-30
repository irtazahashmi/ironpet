import Foundation

extension RemoteDesktopHost {
    /// `settings.desktopControl` for the desktop app's Desktop agent page: every field the Mac's page shows. `flameHome` is read only here; the flame moves through `POST /v1/desktop-agent/flame-home`.
    func desktopControlSection(_ d: Config.DesktopControl) -> [String: Any] {
        let speech = d.speech ?? DesktopSpeechChoice()
        let home: Any
        if let spot = d.flameHome { home = ["displayId": spot.displayID, "x": spot.x, "y": spot.y] } else { home = NSNull() }
        return [
            "enabled": d.enabled,
            "agentProvider": d.agentProvider.rawValue,
            "agentModel": d.agentModel,
            "companion": d.companion.rawValue,
            "elementList": d.elementList,
            "showStatusLabel": d.showStatusLabel,
            "showTaskTime": d.showTaskTime,
            "agentEffort": d.agentEffort.rawValue,
            "agentEffortMax": d.agentEffortMax.rawValue,
            "taskLimit": ["enabled": d.taskLimit.enabled, "dollars": d.taskLimit.dollars],
            "agentEndPauseSeconds": d.agentEndPauseSeconds,
            "saveFramesFolder": d.saveFramesFolder,
            "flameHome": home,
            "wakeWord": d.wakeWord,
            "speakReplies": d.speakReplies,
            "stopWords": d.stopWords,
            "waitWords": d.waitWords,
            "defaultModel": d.agentProvider.modelPlaceholder,
            // This server takes sentences heard while a task runs and speaks the helper's lines, and takes the three keys above.
            "talkDuringTask": true,
            // The agent's own speech to text choice and the start phrase page: older servers lack this flag, so the page shows a short line.
            "voiceSettings": true,
            "speech": ["provider": speech.provider.rawValue, "baseUrl": speech.baseUrl, "model": speech.model],
        ]
    }

    /// `POST /v1/desktop-agent/speech/:id`: the line the view asked the desktop app to read, spoken with the saved voice, as WAV chunks in
    /// base64 for the app to play. Nothing plays on the host. A line the view never had is 404, and a server that cannot speak answers
    /// `ok: false` with its message, as the voice preview does.
    package func agentSpeech(id: Int) async throws -> [String: Any] {
        try requireDesktop()
        guard let agent = api.desktopAgent, let text = agent.speechText(id: id) else {
            throw RemoteFailure(status: 404, code: "not_found", message: "no such line to speak")
        }
        do {
            var chunks: [String] = []
            for try await chunk in try api.voice.audio(SpeakRequest(text: text)) { chunks.append(chunk.audio.base64EncodedString()) }
            return ["ok": true, "chunks": chunks]
        } catch {
            // Nothing will play, so the echo guard does not wait for the end.
            agent.speechEnded(id: id)
            return ["ok": false, "message": (error as? APIError)?.message ?? error.localizedDescription, "chunks": [String]()]
        }
    }
}
