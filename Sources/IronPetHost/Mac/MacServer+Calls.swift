import AppKit
import Foundation
import IronPetCore
import IronPetHostKit
import IronPetKit

/// The call monitor of the Mac server. It watches Core Audio for an app that holds the microphone, offers to record the call with a
/// bubble the desktop app shows, and names who speaks from the window of Zoom, Meet or Teams while a meeting records.
///
/// The offer needs a recorder on this host (`recorder.isSupported`). A host without one shows no offer, because a button that cannot
/// start anything would be worse than none.
@MainActor
package final class MacServerCalls {
    package static let bubbleID = "meeting-call"

    /// What the monitor needs from the recorder, so tests need no audio capture.
    package struct Recorder {
        package init(canRecord: @escaping () -> Bool, isBusy: @escaping () -> Bool, isRecording: @escaping () -> Bool,
                     record: @escaping (_ bundleID: String, _ name: String) -> Void, stop: @escaping () -> Void) {
            self.canRecord = canRecord
            self.isBusy = isBusy
            self.isRecording = isRecording
            self.record = record
            self.stop = stop
        }

        package var canRecord: () -> Bool
        package var isBusy: () -> Bool
        package var isRecording: () -> Bool
        package var record: (_ bundleID: String, _ name: String) -> Void
        package var stop: () -> Void
    }

    package let monitor: CallMonitor
    package let prompt: CallPrompt
    private let bubbles: BubblesAPI
    private let config: ConfigStore
    private let recorder: Recorder
    private let appName: (String) -> String
    private var observed: ChangeToken?

    /// `monitor` is for tests, which pass one with a fake query. Without it the monitor reads Core Audio.
    package init(bubbles: BubblesAPI, config: ConfigStore, recorder: Recorder, appName: @escaping (String) -> String = MacServerCalls.installedName,
                 monitor: CallMonitor? = nil) {
        self.bubbles = bubbles
        self.config = config
        self.recorder = recorder
        self.appName = appName
        let detector = CallDetector(source: { [] }, ignored: { config.config.meetings.ignoredMicApps })
        self.monitor = monitor ?? CallMonitor(detector: detector)
        prompt = CallPrompt(isEnabled: { config.config.meetings.enabled && config.config.meetings.offerToRecordCalls && recorder.canRecord() },
                            isBusy: recorder.isBusy, isRecording: recorder.isRecording)
        self.monitor.detector.onStarted = { [weak self] app in self?.callEvent(app, started: true) }
        self.monitor.detector.onEnded = { [weak self] app in self?.callEvent(app, started: false) }
    }

    package nonisolated static func installedName(_ bundleID: String) -> String {
        NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == bundleID }?.localizedName
            ?? (bundleID == "net.whatsapp.WhatsApp" ? "WhatsApp" : bundleID)
    }

    /// Starts or stops the monitor to match the meeting settings. Call it at start-up and after a setting changed.
    package func refresh() {
        let meetings = config.config.meetings
        if meetings.enabled && meetings.offerToRecordCalls && recorder.canRecord() {
            monitor.start()
        } else {
            monitor.stop()
            bubbles.remove(Self.bubbleID)
        }
    }

    /// Runs `refresh` now and whenever a setting changes.
    package func start(settings: SettingsAPI) {
        observed = settings.changes.observe { [weak self] in
            // The signal fires before the change, so the check runs on the next turn.
            Task { @MainActor in self?.refresh() }
        }
        refresh()
    }

    package func stop() {
        observed = nil
        monitor.stop()
        bubbles.remove(Self.bubbleID)
    }

    package func callEvent(_ app: String, started: Bool) {
        let action = started ? prompt.callStarted(app) : prompt.callEnded(app)
        if !started, action == nil { bubbles.remove(Self.bubbleID) }
        switch action {
        case .offerRecord(let id): show(id, stop: false)
        case .offerStop(let id): show(id, stop: true)
        case nil: break
        }
    }

    /// The offer to record the call, or to stop the recording once the call ended.
    private func show(_ bundleID: String, stop: Bool) {
        let name = appName(bundleID)
        let close: () -> Void = { [weak self] in self?.bubbles.remove(Self.bubbleID) }
        let actions: [BubbleDraft.Button] = stop
            ? [.init("stop", "Stop recording", style: .primary) { [weak self] in
                    if self?.prompt.stopPressed() == true { self?.recorder.stop() }
                    close()
                },
               .init("keep", "Keep recording") { [weak self] in
                    self?.prompt.stopOfferClosed()
                    close()
                }]
            : [.init("record", "Record", style: .primary) { [weak self] in
                    close()
                    guard let self, !recorder.isBusy() else { return }
                    prompt.accepted(bundleID)
                    recorder.record(bundleID, name)
                },
               .init("not-now", "Not now") { [weak self] in
                    self?.prompt.notNow(bundleID)
                    close()
                },
               .init("ignore", "Always ignore \(name)") { [weak self] in
                    self?.ignore(bundleID)
                    close()
                }]
        bubbles.show(BubbleDraft(id: Self.bubbleID, symbol: "phone.fill", tint: .red,
                                 title: stop ? "Call ended. Stop recording?" : "Looks like a call in \(name). Record it?", actions: actions))
    }

    /// Adds the app's parent bundle id to the list of apps that are never a call, so the app's helper processes are covered too.
    private func ignore(_ bundleID: String) {
        let entry = CallApps.parentBundleID(bundleID)
        var list = config.config.meetings.ignoredMicApps
        guard !list.contains(entry) else { return }
        list.append(entry)
        config.update { $0.meetings.ignoredMicApps = list }
    }

    /// The reader for a call app, or nil for an app with none. Zoom, Teams and Meet each have one.
    package nonisolated static func rosterReader(bundleID: String) -> CallRosterReading? {
        switch bundleID {
        case ZoomRosterParser.bundleID: return ZoomRosterReader()
        case TeamsRosterParser.bundleID: return TeamsRosterReader()
        case MeetRosterParser.bundleID: return MeetRosterReader()
        default: return nil
        }
    }

    /// Reads the call app's window once a second and records who it showed as speaking, in seconds from `start`. The speakers of the
    /// meeting get their names from the timeline when it ends (`MeetingSpeakerTable.nameFromCall`).
    package final class RosterSession {
        package private(set) var timeline = SpeakerTimeline()
        private let sampler: CallRosterSampler
        private let start: Date

        package init(reader: CallRosterReading, since start: Date) {
            self.start = start
            sampler = CallRosterSampler(reader: reader, frameReader: reader is ZoomRosterReader ? ZoomSpeakerFrameReader() : nil)
        }

        @MainActor
        package func begin() {
            sampler.start { [weak self] at, speaker in
                guard let self else { return }
                timeline.record(at: at.timeIntervalSince(start), speaker: speaker)
            }
        }

        package func end() { sampler.stop() }
    }
}
