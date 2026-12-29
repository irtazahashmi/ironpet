import AppKit
import Foundation
import IOKit.pwr_mgt
import IronPetCore

/// A source that reports nothing and reads nothing. Test mode uses it, so an automated run never touches the real screen.
package final class IdleCaptureSource: CaptureSource {
    package init() {}
    package func start(onSignal: @escaping (CaptureSignal) -> Void) {}
    package func stop() {}
    package var isTrusted: Bool { false }
    package func frontmostApp() -> CaptureApp? { nil }
    package func readFocusedWindow(of app: CaptureApp, budget: CaptureReadBudget) -> WindowRead? { nil }
    package func recognizeFocusedWindow(of app: CaptureApp, windowID: UInt32?) -> [String]? { nil }
}

/// Runs the capture loop and owns the master switch. With the switch off nothing here starts: no source, no timer, no accessibility or
/// screen-recording request.
package final class CaptureService: @unchecked Sendable {
    package struct Dependencies {
        package init() {}

        package var makeSource: () -> CaptureSource = { AXCaptureSource() }
        /// Asks macOS for Accessibility access. Called only when the feature is on.
        package var requestAccessibility: () -> Bool = {
            AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        }
        /// Asks macOS for Screen Recording access. Called only when the screenshot fallback is turned on.
        package var requestScreenRecording: () -> Bool = { CGRequestScreenCaptureAccess() }
        package var accessibilityGranted: () -> Bool = { AXIsProcessTrusted() }
        package var screenRecordingGranted: () -> Bool = { CGPreflightScreenCaptureAccess() }
        package var now: () -> Date = { Date() }
        /// Seconds from a clock that does not jump, for the scheduler.
        package var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        /// Whether the screen is locked right now. The lock notifications only report changes.
        package var screenLocked: () -> Bool = {
            (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true
        }
        /// The power state the idle gap stretches with. Nil is `PowerState.shared`.
        package var power: PowerState?
        /// Whether an app holds a "keep the display awake" assertion: a call, a recording or a playing video. Time keeps counting
        /// without input while one is held. This reads the power state once per capture and adds no monitor.
        package var keepsDisplayAwake: () -> Bool = {
            var status: Unmanaged<CFDictionary>?
            guard IOPMCopyAssertionsStatus(&status) == kIOReturnSuccess, let dictionary = status?.takeRetainedValue() as? [String: Int] else { return false }
            return (dictionary["PreventUserIdleDisplaySleep"] ?? 0) > 0
        }
    }

    package let store: CaptureStore
    package let privacy: CapturePrivacy
    package let pipeline: CapturePipeline
    /// Active time, counted from the same signals and the same privacy gates as the captures.
    package let ledger: TimeLedger
    package let clock: ActiveClock
    @MainActor package let model = CaptureStatusModel()

    /// The current capture settings, read on each call so a change in Settings applies at once.
    package let live: () -> Config.ScreenCapture
    /// The user's project rules, read when `time_report` runs so an edit in Settings applies at once.
    package var projectRules: () -> [Config.Review.ProjectRule] = { [] }
    /// The longest sleep between two wakes, the old idle capture interval.
    package static let ledgerTick: TimeInterval = 10
    private let deps: Dependencies
    package let queue = DispatchQueue(label: "ironpet.capture", qos: .utility)
    private var config: Config.ScreenCapture
    private var source: CaptureSource?
    private var scheduler = CaptureScheduler()
    private var wake: DispatchSourceTimer?
    /// Held on the main queue only.
    private var powerToken: ChangeToken?
    private var permissionTimer: DispatchSourceTimer?
    private var started = false
    private var lockObservers: [NSObjectProtocol] = []
    private var lastPrune: Date?
    private var askedForScreenRecording = false

    package init(store: CaptureStore, config: @escaping () -> Config.ScreenCapture, privacy: CapturePrivacy = CapturePrivacy(),
         dependencies: Dependencies = Dependencies()) {
        self.store = store
        self.live = config
        self.config = config()
        self.privacy = privacy
        self.deps = dependencies
        self.pipeline = CapturePipeline(privacy: privacy, store: store)
        let ledger = TimeLedger(database: store.database)
        self.ledger = ledger
        self.clock = ActiveClock(sink: { ledger.record($0) })
        pipeline.onWindow = { [weak self] window, at in self?.clock.focus(window, at: at) }
        privacy.onBlockedChange = { [weak self] in
            self?.queue.async { [weak self] in
                guard let self else { return }
                self.clock.setBlocked(self.privacy.isBlocked(now: self.deps.now()), at: self.deps.now())
            }
        }
    }

    package var isRunning: Bool { queue.sync { started } }

    // MARK: Master switch

    /// Starts or stops everything to match the setting. Safe to call whenever the config changes. Pass the new value when called from a
    /// change notification: `ConfigStore` publishes before it stores, so reading the live config there still gives the old one.
    package func apply(_ new: Config.ScreenCapture? = nil) {
        let c = new ?? live()
        privacy.setExcluded(c.excludedApps)
        queue.async { [self] in
            config = c
            if c.enabled { start() } else { stop() }
            // The prompt belongs to turning the fallback on, so a user who never does never sees it.
            if c.enabled, c.ocr, !askedForScreenRecording, !deps.screenRecordingGranted() {
                askedForScreenRecording = true
                _ = deps.requestScreenRecording()
            }
            if !c.ocr { askedForScreenRecording = false }
            refreshModel()
        }
    }

    private func start() {
        guard !started else { return }
        started = true
        if !deps.accessibilityGranted() { _ = deps.requestAccessibility() }
        let source = deps.makeSource()
        self.source = source
        scheduler.reset()
        watchPower()
        watchScreenLock()
        if source.isTrusted { begin(source) } else { waitForPermission() }
        prune()
    }

    private func begin(_ source: CaptureSource) {
        permissionTimer?.cancel()
        permissionTimer = nil
        source.start { [weak self] signal in
            self?.queue.async { [weak self] in self?.receive(signal) }
        }
        reschedule()
    }

    /// Follows `PowerState`, so the idle gap stretches on battery and in Low Power Mode and shrinks again on AC.
    private func watchPower() {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let power = self.deps.power ?? .shared
                let send = { [weak self] in
                    let multiplier = power.multiplier
                    self?.queue.async { [weak self] in self?.setPowerMultiplier(multiplier) }
                }
                self.powerToken = power.changes.observe(send)
                send()
            }
        }
    }

    /// Must run on `queue`. Tests call it directly.
    package func setPowerMultiplier(_ multiplier: Double) {
        guard started, scheduler.multiplier != multiplier else { return }
        scheduler.multiplier = multiplier
        reschedule()
    }

    /// Accessibility access does not announce itself, so while it is missing the service looks again every few seconds.
    private func waitForPermission() {
        permissionTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 3, repeating: 3)
        timer.setEventHandler { [weak self] in
            guard let self, self.started, let source = self.source else { return }
            if source.isTrusted {
                self.begin(source)
                self.refreshModel()
            }
        }
        permissionTimer = timer
        timer.resume()
    }

    private func stop() {
        guard started else { return }
        started = false
        wake?.cancel()
        wake = nil
        permissionTimer?.cancel()
        permissionTimer = nil
        source?.stop()
        source = nil
        clock.stop(at: deps.now())
        scheduler.reset()
        DispatchQueue.main.async { [weak self] in self?.powerToken = nil }
        for observer in lockObservers { DistributedNotificationCenter.default().removeObserver(observer) }
        lockObservers = []
        privacy.setScreenLocked(false)
    }

    // MARK: Loop

    /// Records a signal. Must run on `queue`.
    package func receive(_ signal: CaptureSignal, at uptime: TimeInterval? = nil) {
        guard started else { return }
        switch signal {
        case .key, .scroll, .click: clock.input(at: deps.now())
        case .appSwitch, .windowFocus: break
        }
        scheduler.signal(signal, at: uptime ?? deps.uptime())
        reschedule()
    }

    /// Sleeps until the next capture is due. Nothing polls faster than that.
    private func reschedule() {
        guard started else { return }
        // The idle gap can reach minutes, but the time ledger reads the display-awake assertion and grows its open span on each wake.
        // Wake at least every `ledgerTick` seconds so a video or a call counts as before. That wake takes no capture.
        let delay = max(0.02, min(scheduler.nextDue(now: deps.uptime()) - deps.uptime(), Self.ledgerTick))
        wake?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + delay)
        timer.setEventHandler { [weak self] in self?.runDue() }
        wake = timer
        timer.resume()
    }

    /// Takes the capture that is due, if any. Must run on `queue`. Tests call it with their own clock.
    package func runDue(at uptime: TimeInterval? = nil) {
        guard started, let source else { return }
        defer { reschedule() }
        let now = deps.now()
        // A pause that ran out, or a call that ended, shows up here and not as an event.
        clock.setBlocked(privacy.isBlocked(now: now), at: now)
        clock.setKeepAwake(deps.keepsDisplayAwake(), at: now)
        clock.tick(at: now)
        guard let trigger = scheduler.poll(now: uptime ?? deps.uptime()) else { return }
        guard let app = source.frontmostApp(), app.bundleId != AXCaptureSource.ownBundleId else { return }
        switch pipeline.capture(app: app, trigger: trigger, source: source, ocr: config.ocr && deps.screenRecordingGranted(), now: deps.now()) {
        case .stored:
            scheduler.captured(changed: true)
            refreshModel(captured: true)
        case .unchanged:
            scheduler.captured(changed: false)
        case .skipped(let skip):
            noteSkip(skip)
        }
        prune()
    }

    private func noteSkip(_ skip: CaptureSkip) {
        let text = skip.description
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.model.lastSkip = text } }
    }

    /// Deletes captures older than the retention setting, at most every few hours.
    private func prune() {
        let now = deps.now()
        if let last = lastPrune, now.timeIntervalSince(last) < 6 * 3600 { return }
        lastPrune = now
        let days = config.retentionDays
        Task.detached(priority: .background) { [store, ledger] in
            store.prune(olderThanDays: days, now: now)
            ledger.prune(olderThanDays: days, now: now)
        }
    }

    // MARK: Screen lock

    private func watchScreenLock() {
        guard lockObservers.isEmpty else { return }
        let center = DistributedNotificationCenter.default()
        // The notifications only report changes, so read the state the Mac is in now.
        if deps.screenLocked() { privacy.setScreenLocked(true) }
        for (name, locked) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false), ("com.apple.screensaver.didstart", true),
                               ("com.apple.screensaver.didstop", false)] {
            lockObservers.append(center.addObserver(forName: Notification.Name(name), object: nil, queue: nil) { [weak self] _ in
                self?.privacy.setScreenLocked(locked)
            })
        }
    }

    // MARK: Status

    package func refreshModel(captured: Bool = false) {
        let running = started
        let count = store.captureCount
        let ax = deps.accessibilityGranted()
        let screen = deps.screenRecordingGranted()
        let paused = privacy.isPaused()
        let until = privacy.pausedUntilDate
        let now = deps.now()
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let model = self?.model else { return }
                model.running = running
                model.captureCount = count
                model.accessibility = ax
                model.screenRecording = screen
                model.paused = paused
                model.pausedUntil = until
                if captured { model.lastCapture = now }
            }
        }
    }
}
