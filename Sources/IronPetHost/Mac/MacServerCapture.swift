import Foundation
import IronPetCore
import IronPetHostKit
import IronPetKit

/// Screen history on the Mac server. The capture loop reads the focused window through Accessibility (and Vision OCR where it gives
/// nothing), keeps the redacted text in `CaptureStore`, and feeds the time ledger. The journal reads both, the weekly review reads the
/// ledger, and the daily writing style learning reads the sent messages.
///
/// The Swift app builds the same pieces in `AppDelegate.setUpScreenCapture`, `setUpReview`, `setUpJournal` and
/// `runWritingStyleLearningIfDue`. Nothing here starts a source while `screenCapture.enabled` is off.
@MainActor
package final class MacServerCapture {
    /// The extension `MacHostExtras` registers. `dependencies` is what tests replace with a fake source and fake permissions.
    package static func hostExtension(dependencies: CaptureService.Dependencies = CaptureService.Dependencies()) -> HostApp.Extension {
        MacServerCapture(dependencies: dependencies).hostExtension()
    }

    /// The same extension for an instance another extension reads, such as the desktop agent, which takes its privacy rules from `service`.
    package func hostExtension() -> HostApp.Extension {
        HostApp.Extension(name: "capture", startup: { [self] host in start(on: host) }, shutdown: { [self] _ in stop() })
    }

    /// The capture of the running host, for the services that read what it stored (reply drafts).
    package private(set) static weak var current: MacServerCapture?
    package private(set) var service: CaptureService?
    private let dependencies: CaptureService.Dependencies
    private var token: ChangeToken?
    private var applied = Config()
    private var history: HostScreenHistory?

    package init(dependencies: CaptureService.Dependencies = CaptureService.Dependencies()) {
        self.dependencies = dependencies
    }

    /// Builds the service on the host's database and applies the switch. With the switch off nothing starts.
    package func start(on host: HostApp) {
        guard service == nil else { return }
        Self.current = self
        let config = ConfigStore.shared
        let store = CaptureStore(database: host.database)
        CaptureStore.restrictPermissions(of: host.database)
        let service = CaptureService(store: store, config: { config.config.screenCapture }, dependencies: dependencies)
        service.projectRules = { config.config.review.projectRules }
        self.service = service
        host.api.attach(capture: service)
        host.replyComposer.capture = ReplyComposer.Capture(store: store, privacy: service.privacy)
        let history = HostScreenHistory(store: store, ledger: service.ledger, privacy: service.privacy)
        self.history = history
        applied = config.config
        token = config.changes.observe { [weak self] in
            // `ConfigStore` publishes before it stores, so the new value is read on the next main-actor turn.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.configChanged() } }
        }
        history.attach(to: host)
        service.refreshModel()
        service.apply()
    }

    package func stop() {
        history?.stop()
        token = nil
        service?.apply(Config.ScreenCapture())
    }

    private func configChanged() {
        let new = ConfigStore.shared.config
        guard new != applied, let service else { return }
        let old = applied
        applied = new
        history?.configChanged(old: old, new: new)
        if new.screenCapture != old.screenCapture { service.apply(new.screenCapture) }
    }

    /// What the journal reads from capture, for a test that checks it against a service.
    package static func journalSources(_ service: CaptureService, into sources: inout JournalSources) {
        HostScreenHistory.journalSources(store: service.store, ledger: service.ledger, into: &sources)
    }

    /// Runs the daily writing style learning when it is due. A test calls it directly.
    package func runWritingStyleLearningIfDue(_ host: HostApp, _ service: CaptureService) {
        history?.runWritingStyleLearningIfDue(host)
    }
}
