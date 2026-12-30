import Foundation
import IronPetCore
import IronPetKit

/// Screen history on a server that does not read its own screen (Windows and Linux). Desktop apps read the focused window and send the
/// text and the active time to `POST /v1/screen/captures`. This builds `ClientCaptureService` on the host's database, attaches it as
/// `api.screen`, and connects the journal, the review and the writing style learning to what it stores. The Mac server does this in
/// `MacServerCapture`, with its own capture loop in front of the same store.
///
/// The server does no polling for this. It answers posts, and it deletes what is older than the retention setting once an hour.
@MainActor
package final class ClientHostCapture {
    /// The extension `main.swift` registers on a host that does not capture itself.
    package static func hostExtension() -> HostApp.Extension {
        let capture = ClientHostCapture()
        return HostApp.Extension(name: "client-capture", startup: { host in capture.start(on: host) }, shutdown: { _ in capture.stop() })
    }

    package private(set) var service: ClientCaptureService?
    package private(set) var history: HostScreenHistory?
    private var token: ChangeToken?
    private var applied = Config()
    private var pruneJob: RepeatingJob?

    package init() {}

    package func start(on host: HostApp) {
        guard service == nil else { return }
        let config = ConfigStore.shared
        let store = CaptureStore(database: host.database)
        CaptureStore.restrictPermissions(of: host.database)
        let service = ClientCaptureService(store: store, config: { config.config.screenCapture })
        service.projectRules = { config.config.review.projectRules }
        self.service = service
        host.api.attach(capture: service)
        // Reply drafts from a Windows desktop app read the voice and screen context here and keep their runs for style learning.
        host.replyComposer.capture = ReplyComposer.Capture(store: store, privacy: service.privacy)
        let history = HostScreenHistory(store: store, ledger: service.ledger, privacy: service.privacy)
        self.history = history
        history.attach(to: host)
        applied = config.config
        token = config.changes.observe { [weak self] in
            // `ConfigStore` publishes before it stores, so the new value is read on the next main-actor turn.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.configChanged() } }
        }
        service.prune()
        let job = RepeatingJob(every: 3600) { [weak service] in service?.prune() }
        job.start()
        pruneJob = job
        service.refreshModel()
    }

    package func stop() {
        pruneJob?.stop()
        pruneJob = nil
        history?.stop()
        token = nil
    }

    private func configChanged() {
        let new = ConfigStore.shared.config
        guard new != applied, let service else { return }
        let old = applied
        applied = new
        history?.configChanged(old: old, new: new)
        if new.screenCapture != old.screenCapture { service.apply(new.screenCapture) }
    }
}
