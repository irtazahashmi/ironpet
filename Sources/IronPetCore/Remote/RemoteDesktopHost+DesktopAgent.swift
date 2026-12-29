import Foundation

extension RemoteDesktopHost {
    /// `settings.desktopControl` for the desktop app's Desktop agent page: every field the Mac's page shows. `flameHome` and the words that
    /// stop and pause a task are read only here; the flame moves through `POST /v1/desktop-agent/flame-home`.
    func desktopControlSection(_ d: Config.DesktopControl) -> [String: Any] {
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
        ]
    }
}
