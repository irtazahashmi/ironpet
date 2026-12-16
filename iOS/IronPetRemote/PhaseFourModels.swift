import Foundation
import IronPetKit
import Observation
import SwiftUI

// MARK: Automations

/// The Automations screen: the list, and the actions on one automation. Whatever runs a command, script or prompt and is new or changed
/// shows "Waiting for Approve on the Mac". The phone has no call that approves.
@MainActor @Observable
final class AutomationsModel: SocketModel {
    private(set) var automations: [RemoteAutomation] = []
    /// A line of feedback for the last action, such as the answer to "New automation…".
    var notice: String?
    /// The automations the phone synced, shown read-only when no computer is paired (`localOnly`) or the paired Mac does not answer. The
    /// phone runs none of them, so nothing here can be changed.
    @ObservationIgnored var local: LocalAutomations?
    @ObservationIgnored var localOnly = false
    private(set) var showsLocal = false
    private(set) var localItems: [LocalAutomation] = []

    override func reload() async {
        if localOnly, let local {
            showLocal(local)
            return
        }
        if let list = await read({ try await self.client.automations() }) {
            showsLocal = false
            automations = list
        } else if let local, lastError.map(RequestRetry.isTransient) ?? false {
            // The Mac did not answer. The screen shows the synced copy, read-only, until it does.
            showLocal(local)
        }
    }

    private func showLocal(_ local: LocalAutomations) {
        localItems = (try? local.list()) ?? []
        showsLocal = true
        loaded = true
    }

    override func handle(_ event: RemoteEvent) async {
        switch event.kind {
        case RemoteEvent.automationsChanged, RemoteEvent.automationNeedsApproval:
            debouncer.run("automations") { [weak self] in await self?.reload() }
        default: break
        }
    }

    /// Pause, resume, run and delete on a synced automation. The phone runs none of them and the change cannot sync, so the screen says it
    /// needs the Mac and nothing is changed.
    func needsMac() {
        notice = NeedsMac.message
    }

    func setPaused(_ automation: RemoteAutomation, _ paused: Bool) async {
        let done: Void? = await run {
            if paused { try await self.client.pauseAutomation(id: automation.id) } else { try await self.client.resumeAutomation(id: automation.id) }
        }
        if done != nil { await reload() }
    }

    func runNow(_ automation: RemoteAutomation) async {
        if let result = await run({ try await self.client.runAutomation(id: automation.id) }) {
            notice = result.status == "started" ? "Started \(automation.name)." : "\(automation.name) is waiting for Approve on the Mac."
            await reload()
        }
    }

    func delete(_ automation: RemoteAutomation) async {
        let done: Void? = await run { try await self.client.deleteAutomation(id: automation.id) }
        if done != nil { await reload() }
    }

    func request(_ text: String) async -> Bool {
        let done: Void? = await run { try await self.client.requestAutomation(text) }
        if done != nil { notice = "Sent to Ghost. The answer is in the chat on your Mac." }
        return done != nil
    }

    /// Creates an automation from its JSON. Returns true when the Mac accepted it.
    func create(definition: String) async -> Bool {
        guard let made = await run({ try await self.client.createAutomation(definition: definition) }) else { return false }
        notice = made.waitsForApproval ? "\(made.name) waits for Approve on the Mac before it runs." : "Created \(made.name)."
        await reload()
        return true
    }

    func update(_ automation: RemoteAutomation, changes: String) async -> Bool {
        guard let changed = await run({ try await self.client.updateAutomation(id: automation.id, changes: changes) }) else { return false }
        notice = changed.waitsForApproval ? "\(changed.name) waits for Approve on the Mac before it runs." : "Saved \(changed.name)."
        await reload()
        return true
    }

    func detail(_ id: String) async -> RemoteAutomation? { await read { try await self.client.automation(id: id) } }
    func history(_ id: String) async -> [RemoteAutomationRun] { await read { try await self.client.automationHistory(id: id) } ?? [] }
    func log(_ id: String) async -> [RemoteAutomationLogEntry] { await read { try await self.client.automationLog(id: id) } ?? [] }
}

// MARK: Meetings

/// The Meetings screen. The text of a summary or transcript lives in this object only: it is not written to disk.
@MainActor @Observable
final class MeetingsModel: SocketModel {
    private(set) var meetings: [RemoteMeeting] = []
    private(set) var state = RemoteMeetingState()
    /// Summary and transcript text by `<meeting id>/<kind>`.
    private(set) var texts: [String: String] = [:]
    var notice: String?

    /// "No meetings" is true only after a load that worked and found none. A failed load shows nothing here: the strip speaks, or the full-page error when the screen never loaded.
    var showsEmptyState: Bool { loaded && meetings.isEmpty && errorMessage == nil && !lastRefreshFailed }

    override func reload() async {
        if let list = await read({ try await self.client.meetings() }) { meetings = list }
        if let current = await read({ try await self.client.meetingState() }) { state = current }
    }

    override func handle(_ event: RemoteEvent) async {
        if event.kind == RemoteEvent.meetingsChanged { debouncer.run("meetings") { [weak self] in await self?.reload() } }
    }

    /// The summary or transcript of a meeting, or nil when it has none.
    func text(_ id: String, _ kind: String) async -> String? {
        let key = "\(id)/\(kind)"
        if let held = texts[key] { return held }
        let fetched: String?
        if kind == "summary" { fetched = await read { try await self.client.meetingSummary(id: id) } } else {
            fetched = await read { try await self.client.meetingTranscript(id: id) }
        }
        guard let fetched else { return nil }
        texts[key] = fetched
        return fetched
    }

    func stopRecording() async {
        let done: Void? = await run { try await self.client.stopMeeting() }
        if done != nil { await reload() }
    }

    func regenerate(_ meeting: RemoteMeeting, summaryOnly: Bool) async {
        let done: Void? = await run { try await self.client.regenerateMeeting(id: meeting.id, summaryOnly: summaryOnly) }
        if done != nil {
            texts["\(meeting.id)/summary"] = nil
            texts["\(meeting.id)/transcript"] = nil
            notice = "Rebuilding. The new text appears when the Mac is done."
            await reload()
        }
    }

    func ask(_ meeting: RemoteMeeting) async {
        let done: Void? = await run { try await self.client.askAboutMeeting(id: meeting.id) }
        if done != nil { notice = "Sent to Ghost. The answer is in the chat on your Mac." }
    }

    func delete(_ meeting: RemoteMeeting) async {
        let done: Void? = await run { try await self.client.deleteMeeting(id: meeting.id) }
        if done != nil { await reload() }
    }
}

// MARK: Settings

/// The phone's settings: the part of the Mac's config it may change, the pet gallery and usage.
@MainActor @Observable
final class PhoneSettingsModel: SocketModel {
    private(set) var config: RemoteConfig?
    private(set) var pets: [RemotePetChoice] = []
    private(set) var usage: RemoteUsage?
    private(set) var usageDays = 7

    override func reload() async {
        if let fresh = await read({ try await self.client.settings() }) { config = fresh }
        if let list = await read({ try await self.client.pets() }) { pets = list }
        if let fresh = await read({ try await self.client.usage(days: self.usageDays) }) { usage = fresh }
    }

    override func handle(_ event: RemoteEvent) async {
        switch event.kind {
        case RemoteEvent.settingsChanged, RemoteEvent.assetsChanged:
            debouncer.run("settings") { [weak self] in await self?.reload() }
        default: break
        }
    }

    /// Sends a merge patch. A key the Mac does not allow comes back as the error text.
    func patch(_ patch: [String: Any]) async {
        if let fresh = await run({ try await self.client.patchSettings(patch) }) { config = fresh }
    }

    func select(_ pet: RemotePetChoice) async {
        let done: Void? = await run { try await self.client.selectPet(id: pet.id) }
        if done != nil { await reload() }
    }

    /// Sends a photo from the library as the Mac's custom chat background. The photo is made a JPEG of at most 2048 px first, so a
    /// large HEIC does not cross the relay in full and no location data leaves the phone.
    func uploadBackground(_ photo: Data) async {
        guard let image = PastedImage.normalize(data: photo) else {
            errorMessage = "That photo could not be read."
            return
        }
        if let fresh = await run({ try await self.client.uploadBackground(image.data, contentType: image.contentType) }) { config = fresh }
    }

    func setUsageDays(_ days: Int) async {
        usageDays = days
        if let fresh = await read({ try await self.client.usage(days: days) }) { usage = fresh }
    }
}
