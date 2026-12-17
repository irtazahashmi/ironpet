import Foundation

/// `capture` with `seconds`: a short video of a window, an element or a region. It posts no key, press or mouse event, and it sends nothing.
/// The checks of a picture run before it starts. Then every 0.5 s the privacy rules are read again with cheap reads (the privacy state, the
/// window list, the recorded window's title and the focused element), and a rule that no longer holds stops the recording and deletes the file.
extension DesktopService {
    /// What a recording in progress needs for its checks.
    private struct Running {
        var aim: CaptureAim
        var output: URL
        var app: CaptureApp?
        var windowID: UInt32?
        var displayID: UInt32?
        var region: DesktopRect
    }

    /// Ends a recording under way. Safe from any thread. The loop of the recording notices within one check, and a cancelled task ends it at once.
    package func cancelRecording() {
        recordingLock.lock()
        recordingCancelled = true
        recordingLock.unlock()
    }

    private func isCancelled() -> Bool {
        recordingLock.lock()
        defer { recordingLock.unlock() }
        return recordingCancelled || Task.isCancelled
    }

    func record(_ request: DesktopCaptureRequest, seconds: Int) async -> Result<DesktopCaptured, DesktopCaptureFailure> {
        recordingLock.lock()
        recordingCancelled = false
        recordingLock.unlock()
        let started = await onQueue { self.startRecording(request) }
        let running: Running
        switch started {
        case .failure(let failure): return .failure(failure)
        case .success(let value): running = value
        }
        let begin = deps.now()
        var stopReason: String?
        while deps.now().timeIntervalSince(begin) < Double(seconds) {
            if isCancelled() { break }
            await deps.recordingSleep(min(desktopRecordingCheckInterval, max(0.01, Double(seconds) - deps.now().timeIntervalSince(begin))))
            if isCancelled() { break }
            stopReason = await onQueue { self.recordingStopReason(running) }
            if stopReason != nil { break }
        }
        if isCancelled() || stopReason != nil {
            return await onQueue { self.abandon(running, reason: stopReason) }
        }
        return await onQueue { self.finishRecording(running, request: request, seconds: seconds) }
    }

    private func recordNote(_ outcome: DesktopActionRecord.Outcome, _ run: Running?, _ note: String) {
        deps.record(DesktopActionRecord(at: deps.now(), app: run?.aim.appName ?? "", window: run?.aim.windowTitle ?? "", role: "", name: "",
                                        action: "capture", outcome: outcome, note: note))
    }

    private func startRecording(_ request: DesktopCaptureRequest) -> Result<Running, DesktopCaptureFailure> {
        if let failure = ready() { return .failure(DesktopCaptureFailure(failure.message)) }
        if let failure = blockedFailure() {
            recordNote(.refused, nil, failure.message)
            return .failure(failure)
        }
        let aim: CaptureAim
        switch resolve(request) {
        case .failure(let failure):
            recordNote(failure.refused ? .refused : .failed, nil, failure.message)
            return .failure(failure)
        case .success(let found): aim = found
        }
        guard deps.ax.screenRecordingGranted else {
            return .failure(DesktopCaptureFailure("ironpet has no Screen Recording access. The user allows it in System Settings > Privacy & Security > Screen Recording."))
        }
        // A password field cannot be painted over a moving picture, so a recording that would show one is not started.
        guard aim.plan.blanking.isEmpty else {
            let message = "a password field is inside that area, so nothing was recorded."
            recordNote(.refused, nil, message)
            return .failure(DesktopCaptureFailure(message, refused: true))
        }
        let output: URL
        do { output = try deps.captureFiles.reserve(label: aim.label, extension: "mp4", at: deps.now()) } catch {
            return .failure(DesktopCaptureFailure("could not make a temporary file for the recording."))
        }
        var job = DesktopRecordingJob(source: .display(id: 0), plan: aim.plan, output: output)
        var run = Running(aim: aim, output: output, app: nil, windowID: nil, displayID: nil, region: aim.plan.crop)
        switch aim.source {
        case .window(let id, let pid):
            job.source = .window(id: id, pid: pid)
            run.windowID = id
            run.app = deps.ax.runningApps().first { $0.pid == pid }
        case .display(let id):
            job.source = .display(id: id)
            run.displayID = id
            job.refusedWindows = deps.ax.screenWindows()
                .filter { $0.displayID == id && $0.app.bundleId != deps.ownBundleId && !windowAllowed($0) }
                .map(\.windowID)
        }
        guard deps.recorder.start(job) else {
            try? FileManager.default.removeItem(at: output)
            let message = "the recording could not be started."
            recordNote(.failed, run, message)
            return .failure(DesktopCaptureFailure(message))
        }
        return .success(run)
    }

    /// Why the recording must stop now, or nil. Reads the privacy state, the window list, the recorded window's title and the focus.
    private func recordingStopReason(_ run: Running) -> String? {
        var inputs = DesktopRecordingInputs(region: run.region)
        if deps.privacy.isBlocked(now: deps.now()) {
            inputs.block = deps.privacy.checkApp(CaptureApp(bundleId: "", name: "", pid: 0), now: deps.now()) == .locked ? .locked : .paused
        }
        if let displayID = run.displayID {
            inputs.windows = deps.ax.screenWindows()
                .filter { $0.displayID == displayID && $0.app.bundleId != deps.ownBundleId }
                .map { DesktopRecordingInputs.Window(frame: $0.frame, refused: !windowAllowed($0)) }
        }
        var focusApp = deps.ax.frontmostApp()
        if let id = run.windowID {
            focusApp = run.app
            guard let app = run.app, let window = deps.ax.windows(of: app).first(where: { $0.windowID == id }) else {
                inputs.recordedWindowRefused = true
                return DesktopRecordingGuard.reason(inputs)
            }
            inputs.recordedWindowRefused = checkApp(app) != nil || deps.privacy.isPrivateWindow(app: app, title: window.title)
        }
        if let focusApp, let focused = deps.ax.focusedElement(of: focusApp), let node = deps.ax.attributes(of: focused) {
            inputs.focusIsSecure = node.isSecure
        }
        return DesktopRecordingGuard.reason(inputs)
    }

    /// Stops the recorder and deletes the partial file.
    private func abandon(_ run: Running, reason: String?) -> Result<DesktopCaptured, DesktopCaptureFailure> {
        deps.recorder.cancel()
        try? FileManager.default.removeItem(at: run.output)
        guard let reason else {
            recordNote(.failed, run, "stopped")
            return .failure(DesktopCaptureFailure("the recording was stopped, so nothing was recorded and the file was deleted."))
        }
        let message = "the recording stopped because \(reason). The partial file was deleted, so nothing was recorded."
        recordNote(.refused, run, message)
        return .failure(DesktopCaptureFailure(message, refused: true))
    }

    private func finishRecording(_ run: Running, request: DesktopCaptureRequest, seconds: Int) -> Result<DesktopCaptured, DesktopCaptureFailure> {
        // One last look, so a change in the final half second does not slip into the file.
        if let reason = recordingStopReason(run) { return abandon(run, reason: reason) }
        guard let first = deps.recorder.stop() else {
            try? FileManager.default.removeItem(at: run.output)
            let message = "the recording could not be finished, so nothing was recorded."
            recordNote(.failed, run, message)
            return .failure(DesktopCaptureFailure(message))
        }
        var onClipboard = false
        if request.destination == .clipboard {
            guard deps.clipboard.put(file: run.output) else {
                recordNote(.failed, run, "the clipboard did not take the video")
                return .failure(DesktopCaptureFailure("the video could not be put on the clipboard. It is saved at \(run.output.path)."))
            }
            onClipboard = true
        }
        recordNote(.done, run, "\(seconds) s, \(first.pixelWidth)x\(first.pixelHeight), \(onClipboard ? "clipboard and file" : "file")")
        return .success(DesktopCaptured(image: first, path: run.output.path, onClipboard: onClipboard, source: run.aim.what, label: run.aim.label, seconds: seconds))
    }
}
