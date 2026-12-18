import Foundation

extension DesktopService {
    /// `system_key`: one of the fixed system keys, posted to the whole system. No app receives it, so the per-app checks (privacy list,
    /// private window, password field) do not apply, and none of these keys types, sends, quits or deletes anything. No approval.
    package func systemKey(_ name: String, count: Int?) async -> Result<DesktopOutput, Failure> {
        guard deps.enabled() else {
            return .failure(Failure(message: "Desktop control is off. The user turns it on in ironpet Settings under Screen."))
        }
        if let failure = ready() { return .failure(failure) }
        let action: DesktopSystemKeyAction
        switch DesktopSystemKeyAction.parse(name) {
        case .failure(let error): return .failure(Failure(message: error.message))
        case .success(let value): action = value
        }
        guard let poster = deps.ax.systemKeyPoster else { return .failure(Failure(message: "This Mac cannot post system keys.")) }
        return await onQueue { self.postSystemKey(action, count: count, poster: poster) }
    }

    private func postSystemKey(_ action: DesktopSystemKeyAction, count: Int?, poster: DesktopSystemKeyPoster) -> Result<DesktopOutput, Failure> {
        let presses = action.presses(count: count)
        let reader = action.readsVolume ? deps.ax.volumeReader : nil
        let before = reader?.outputVolume()
        let label = "system_key \(action.rawValue) x\(presses)"
        func log(_ outcome: DesktopActionRecord.Outcome, _ note: String) {
            deps.record(DesktopActionRecord(at: deps.now(), app: "System", window: "", role: "Key", name: action.rawValue, action: label, outcome: outcome, note: note))
        }
        guard poster.post(action.events(count: count)) else {
            log(.failed, "the system key could not be posted")
            return .failure(Failure(message: "\(action.spoken) could not be sent to the system."))
        }
        if action.switchesFront { markSwitchPending() }
        guard action.readsVolume else {
            let text = action.doneText(presses: presses)
            log(.done, text)
            return .success(.value(["ok": true, "action": "system_key \(action.rawValue)", "text": text]))
        }
        // The level settles shortly after the last press: read every 50 ms for at most 0.6 s, and stop at the first read that moved.
        var after = reader?.outputVolume()
        var waited = 0.0
        while let was = before, let now = after, waited < 0.6, !Self.volumeMoved(action, was, now) {
            deps.settleWait(0.05)
            waited += 0.05
            after = reader?.outputVolume()
        }
        let report = DesktopVolumeReport.text(action: action, presses: presses, before: before, after: after)
        log(report.ok ? .done : .failed, report.text)
        guard report.ok else { return .failure(Failure(message: report.text)) }
        var result: [String: Any] = ["ok": true, "action": "system_key \(action.rawValue)", "text": report.text]
        if let after { result["level"] = DesktopVolumeReport.percent(after.level) }
        return .success(.value(result))
    }

    private static func volumeMoved(_ action: DesktopSystemKeyAction, _ before: DesktopOutputVolume, _ now: DesktopOutputVolume) -> Bool {
        action == .mute ? now.muted != before.muted : abs(now.level - before.level) > 0.0005
    }
}
