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

/// One `CXProvider` for the app, created once.
@MainActor
final class SystemVoiceCall: NSObject, VoiceCallControlling, CXProviderDelegate {
    static let shared = SystemVoiceCall()
    private static let logger = Logger(subsystem: "com.ironpet.remote", category: "voice-call")

    private let provider: CXProvider
    private let controller = CXCallController()
    private let hold: CallHold
    private var callID: UUID?
    private var activation: CheckedContinuation<Void, Error>?
    private var activated = false

    var onEndedBySystem: (() -> Void)?
    var onMuteChanged: ((Bool) -> Void)?
    var isActive: Bool { callID != nil }

    init(hold: CallHold = SystemMicSession.callHold) {
        self.hold = hold
        provider = CXProvider(configuration: VoiceCall.providerConfiguration())
        super.init()
        provider.setDelegate(self, queue: .main)
    }

    func start() async throws {
        guard callID == nil else { return }
        let id = UUID()
        callID = id
        activated = false
        hold.set(true)
        let handle = CXHandle(type: .generic, value: VoiceCall.name)
        let action = CXStartCallAction(call: id, handle: handle)
        action.isVideo = false
        action.contactIdentifier = VoiceCall.name
        do {
            try await controller.request(CXTransaction(action: action))
        } catch {
            Self.logger.error("the call request failed: \(error.localizedDescription, privacy: .public)")
            clear(id)
            throw VoiceCallError(reason: error.localizedDescription)
        }
        guard callID == id else { throw VoiceCallError(reason: "the call ended before it started") }
        if activated { return }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in activation = done }
    }

    func end() {
        guard let id = callID else { return }
        // The id is dropped first, so the end action below is not taken for an end from the system.
        clear(id)
        controller.request(CXTransaction(action: CXEndCallAction(call: id))) { error in
            if let error {
                Self.logger.error("ending the call failed: \(error.localizedDescription, privacy: .public)")
                self.hold.set(false)
            }
        }
    }

    private func clear(_ id: UUID) {
        if callID == id { callID = nil }
        // A call that went active keeps the hold until the system deactivates its session, because deactivating the session before that
        // breaks the call's audio. One that never activated has nothing to wait for.
        if !activated { hold.set(false) }
        activated = false
        activation?.resume(throwing: VoiceCallError(reason: "the call ended before its audio started"))
        activation = nil
    }

    // MARK: CXProviderDelegate

    nonisolated func providerDidReset(_ provider: CXProvider) {
        MainActor.assumeIsolated { // Safe: the provider delegate queue is .main (setDelegate above).
            Self.logger.info("the call provider reset")
            guard let id = callID else { return }
            clear(id)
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
            clear(id)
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
            activated = true
            activation?.resume()
            activation = nil
        }
    }

    nonisolated func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        Self.logger.info("the call's audio session was deactivated")
        MainActor.assumeIsolated { // Safe: the provider delegate queue is .main (setDelegate above).
            // A call started in the meantime keeps its hold.
            if callID == nil { hold.set(false) }
        }
    }
}
