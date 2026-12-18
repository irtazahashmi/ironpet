import AVFoundation
import CallKit
import Foundation
import os

/// Why a call did not start.
struct VoiceCallError: Error, Equatable, LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

/// The call voice mode runs in. While it is open the audio session belongs to the call, so Siri and other apps do not take the
/// microphone in the middle of a conversation. `VoiceModel` owns the turns, the detector and the streams. The call only wraps them.
/// A fake in tests, because CallKit does not run in the Simulator.
@MainActor
protocol VoiceCallControlling: AnyObject {
    /// True from the request until the call ends.
    var isActive: Bool { get }
    /// Requests an outgoing call and returns once the system has activated its audio session. Throws when iOS refuses the call.
    func start() async throws
    /// Ends the call the app started. Does nothing when none runs.
    func end()
    /// The system ended the call: the lock screen, AirPods, the Dynamic Island, Control Center or a real incoming call.
    var onEndedBySystem: (() -> Void)? { get set }
    /// The system muted or unmuted the call.
    var onMuteChanged: ((Bool) -> Void)? { get set }
}

enum VoiceCall {
    static let name = "IronPet"
    private static let logger = Logger(subsystem: "com.ironpet.remote", category: "voice-call")

    /// Calls are not available in mainland China, so voice mode runs without one there.
    static func isAvailable(region: Locale.Region? = Locale.current.region) -> Bool { region != .chinaMainland }

    /// The one controller of the app, or nil where there are no calls. Created on the first use, and never tied to a view, because the
    /// Action button builds a voice model in the background before any view exists.
    @MainActor static func controller(region: Locale.Region? = Locale.current.region) -> (any VoiceCallControlling)? {
        guard isAvailable(region: region) else {
            logger.info("no call in this region, voice mode runs without one")
            return nil
        }
        return SystemVoiceCall.shared
    }

    static func providerConfiguration() -> CXProviderConfiguration {
        let configuration = CXProviderConfiguration()
        configuration.includesCallsInRecents = false
        configuration.supportsVideo = false
        configuration.maximumCallsPerCallGroup = 1
        configuration.maximumCallGroups = 1
        configuration.supportedHandleTypes = [.generic]
        return configuration
    }
}

/// Owns the `CallHold` for the life of a call. The hold says that a call owns the audio session, so nothing else activates or
/// deactivates it. A call that went active gives the session back with `didDeactivate`, and deactivating it earlier breaks the call's
/// audio. That callback does not always arrive (a reset, or a call the system ended in a way that skips it), so a hold that waits for
/// it frees itself after `grace`. A hold that stayed set made every later voice mode run against a session it could not activate.
@MainActor
final class CallHoldLifecycle {
    /// How long a call that ended after it went active waits for `didDeactivate` before the hold is freed anyway.
    static var grace: Duration = .seconds(2)

    enum Phase: Equatable {
        case idle
        /// A call was asked for and its audio session is not active yet.
        case requested
        case active
        /// The call ended after it went active. The hold stays until the session is deactivated or the grace runs out.
        case awaitingDeactivation
    }

    private let hold: CallHold
    private let graceOverride: Duration?
    private let sleep: @Sendable (Duration) async throws -> Void
    private var release: Task<Void, Never>?
    private(set) var phase = Phase.idle

    init(hold: CallHold = SystemMicSession.callHold, grace: Duration? = nil,
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.hold = hold
        graceOverride = grace
        self.sleep = sleep
    }

    /// True while a call owns the session, or until the session is given back.
    var isHeld: Bool { hold.isHeld }

    /// The app asked for a call. A release that waits for an older call is cancelled, because this call owns the session now.
    func requested() {
        cancelRelease()
        phase = .requested
        hold.set(true)
        MicLog.session.info("call hold set: a call was requested")
    }

    /// The system activated the call's audio session. A call the lifecycle no longer tracks is ignored.
    func activated() {
        guard phase == .requested else {
            MicLog.session.info("call hold: an activation for a call that is not tracked was ignored")
            return
        }
        phase = .active
    }

    /// The app ended the call.
    func endedByApp() { ended(by: "the app") }

    /// The system ended the call.
    func endedBySystem() { ended(by: "the system") }

    /// The provider reset. Every call is gone, so the hold is free at once.
    func reset() {
        cancelRelease()
        phase = .idle
        free("the provider reset")
    }

    /// The system deactivated the call's audio session. A call requested in the meantime keeps the hold.
    func deactivated() {
        switch phase {
        case .idle, .awaitingDeactivation:
            cancelRelease()
            phase = .idle
            free("the call's audio session was deactivated")
        case .requested, .active:
            MicLog.session.info("call hold kept: the session was deactivated while a call runs")
        }
    }

    /// The system refused the end request, so no deactivation will follow.
    func endRequestFailed() {
        switch phase {
        case .idle, .awaitingDeactivation:
            cancelRelease()
            phase = .idle
            free("the end request failed")
        case .requested, .active:
            break
        }
    }

    private func ended(by who: String) {
        switch phase {
        case .requested:
            // Nothing activated the session, so there is nothing to wait for.
            phase = .idle
            free("the call ended by \(who) before it was active")
        case .active:
            phase = .awaitingDeactivation
            MicLog.session.info("call hold kept: the call ended by \(who, privacy: .public), waiting for the session to deactivate")
            scheduleRelease()
        case .idle, .awaitingDeactivation:
            break
        }
    }

    private func scheduleRelease() {
        cancelRelease()
        let grace = graceOverride ?? Self.grace
        let sleep = sleep
        release = Task { [weak self] in
            do { try await sleep(grace) } catch { return }
            guard !Task.isCancelled, let self, phase == .awaitingDeactivation else { return }
            release = nil
            phase = .idle
            free("no deactivation came within the grace period")
        }
    }

    private func cancelRelease() {
        release?.cancel()
        release = nil
    }

    private func free(_ reason: String) {
        let wasHeld = hold.isHeld
        hold.set(false)
        if wasHeld { MicLog.session.info("call hold freed: \(reason, privacy: .public)") }
    }
}

/// One `CXProvider` for the app, created once.
@MainActor
final class SystemVoiceCall: NSObject, VoiceCallControlling, CXProviderDelegate {
    static let shared = SystemVoiceCall()
    private static let logger = Logger(subsystem: "com.ironpet.remote", category: "voice-call")

    private let provider: CXProvider
    private let controller = CXCallController()
    private let lifecycle: CallHoldLifecycle
    private var callID: UUID?
    private var activation: CheckedContinuation<Void, Error>?
    private var activated = false

    var onEndedBySystem: (() -> Void)?
    var onMuteChanged: ((Bool) -> Void)?
    var isActive: Bool { callID != nil }

    init(lifecycle: CallHoldLifecycle? = nil) {
        self.lifecycle = lifecycle ?? CallHoldLifecycle()
        provider = CXProvider(configuration: VoiceCall.providerConfiguration())
        super.init()
        provider.setDelegate(self, queue: .main)
    }

    func start() async throws {
        guard callID == nil else { return }
        let id = UUID()
        callID = id
        activated = false
        lifecycle.requested()
        let handle = CXHandle(type: .generic, value: VoiceCall.name)
        let action = CXStartCallAction(call: id, handle: handle)
        action.isVideo = false
        action.contactIdentifier = VoiceCall.name
        do {
            try await controller.request(CXTransaction(action: action))
        } catch {
            Self.logger.error("the call request failed: \(error.localizedDescription, privacy: .public)")
            clear(id, bySystem: false)
            throw VoiceCallError(reason: error.localizedDescription)
        }
        guard callID == id else { throw VoiceCallError(reason: "the call ended before it started") }
        if activated { return }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in activation = done }
    }

    func end() {
        guard let id = callID else { return }
        // The id is dropped first, so the end action below is not taken for an end from the system.
        clear(id, bySystem: false)
        controller.request(CXTransaction(action: CXEndCallAction(call: id))) { error in
            if let error {
                Self.logger.error("ending the call failed: \(error.localizedDescription, privacy: .public)")
                Task { @MainActor in self.lifecycle.endRequestFailed() }
            }
        }
    }

    private func clear(_ id: UUID, bySystem: Bool) {
        if callID == id { callID = nil }
        // A call that went active keeps the hold until the system deactivates its session, because deactivating the session before that
        // breaks the call's audio. One that never activated has nothing to wait for. The lifecycle applies both rules.
        if bySystem { lifecycle.endedBySystem() } else { lifecycle.endedByApp() }
        activated = false
        activation?.resume(throwing: VoiceCallError(reason: "the call ended before its audio started"))
        activation = nil
    }

    // MARK: CXProviderDelegate

    nonisolated func providerDidReset(_ provider: CXProvider) {
        MainActor.assumeIsolated { // Safe: the provider delegate queue is .main (setDelegate above).
            Self.logger.info("the call provider reset")
            lifecycle.reset()
            guard let id = callID else { return }
            clear(id, bySystem: true)
            onEndedBySystem?()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        MainActor.assumeIsolated { // Safe: the provider delegate queue is .main (setDelegate above).
            do { try AVSessionDriver.configureCallSession(voiceProcessing: true) } catch {
                Self.logger.error("the call session category failed: \(error.localizedDescription, privacy: .public)")
            }
            action.fulfill()
            let update = CXCallUpdate()
            update.localizedCallerName = VoiceCall.name
            update.remoteHandle = action.handle
            update.hasVideo = false
            update.supportsHolding = false
            update.supportsGrouping = false
            update.supportsUngrouping = false
            update.supportsDTMF = false
            provider.reportCall(with: action.callUUID, updated: update)
            provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: Date())
            provider.reportOutgoingCall(with: action.callUUID, connectedAt: Date())
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        MainActor.assumeIsolated { // Safe: the provider delegate queue is .main (setDelegate above).
            action.fulfill()
            // Our own `end()` dropped the id already. An id that is still here means the system ended the call.
            guard let id = callID, id == action.callUUID else { return }
            Self.logger.info("the system ended the call")
            clear(id, bySystem: true)
            onEndedBySystem?()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        MainActor.assumeIsolated { // Safe: the provider delegate queue is .main (setDelegate above).
            action.fulfill()
            onMuteChanged?(action.isMuted)
        }
    }

    nonisolated func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        MainActor.assumeIsolated { // Safe: the provider delegate queue is .main (setDelegate above).
            Self.logger.info("the call's audio session is active")
            // A call that was dropped (a timeout, or the app ended it) is not tracked: its late activation sets nothing.
            guard callID != nil else { return Self.logger.info("the activation belongs to a call that is gone, ignored") }
            lifecycle.activated()
            activated = true
            activation?.resume()
            activation = nil
        }
    }

    nonisolated func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        Self.logger.info("the call's audio session was deactivated")
        MainActor.assumeIsolated { // Safe: the provider delegate queue is .main (setDelegate above).
            // A call started in the meantime keeps its hold, which the lifecycle decides.
            lifecycle.deactivated()
        }
    }
}
