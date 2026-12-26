import IronPetKit
import SwiftUI
import XCTest
@testable import IronPetRemote

private func waitUntil(_ timeout: Double = 30, _ condition: @escaping @MainActor () -> Bool) async {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(20))
    }
}

@MainActor
final class PhaseFourTests: XCTestCase {
    var server: MockIronPetServer!

    override func setUpWithError() throws {
        server = MockIronPetServer()
        try server.start()
    }

    override func tearDown() async throws { server.stop() }

    private func client() -> IronPetClient { IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token) }

    private func events(_ client: IronPetClient) -> SharedEventSource {
        SharedEventSource(EventConnection(client: client, backoff: .init(initial: .milliseconds(20), maximum: .milliseconds(100))))
    }

    private func meetings() -> MeetingsModel {
        let client = client()
        return MeetingsModel(client: client, events: events(client), onUnauthorized: {})
    }

    // MARK: Automations

    func testTheListShowsWhichAutomationsWaitForApproveAndTheEventReloads() async throws {
        let client = client()
        let model = AutomationsModel(client: client, events: events(client), onUnauthorized: {})
        model.start()
        await waitUntil { model.loaded }
        XCTAssertEqual(model.automations.map(\.id), ["water", "ci-watch"])
        XCTAssertEqual(model.automations.filter(\.waitsForApproval).map(\.id), ["ci-watch"])
        var changed = server.automations
        changed[0].approval = "pending"
        server.automations = changed
        server.publish(RemoteEvent.automationNeedsApproval, id: "water")
        await waitUntil { model.automations.filter(\.waitsForApproval).count == 2 }
        XCTAssertEqual(model.automations.filter(\.waitsForApproval).count, 2)
        model.stop()
    }

    func testPauseResumeRunNowDeleteAndCreateGoToTheMac() async throws {
        let client = client()
        let model = AutomationsModel(client: client, events: events(client), onUnauthorized: {})
        model.petName = { "Mochi" }
        await model.refresh()
        let water = try XCTUnwrap(model.automations.first)
        await model.setPaused(water, true)
        XCTAssertEqual(server.count("POST /v1/automations/water/pause"), 1)
        XCTAssertFalse(try XCTUnwrap(model.automations.first { $0.id == "water" }).enabled)
        await model.setPaused(water, false)
        XCTAssertEqual(server.count("POST /v1/automations/water/resume"), 1)
        await model.runNow(water)
        XCTAssertEqual(server.count("POST /v1/automations/water/run-now"), 1)
        XCTAssertEqual(model.notice, "Started Drink water.")
        let created = await model.create(definition: #"{"name": "Disk check", "action": {"type": "shell", "command": "df"}}"#)
        XCTAssertTrue(created)
        XCTAssertEqual(model.notice, "Disk check waits for Approve on the Mac before it runs.")
        XCTAssertTrue(try XCTUnwrap(model.automations.first { $0.id == "disk-check" }).waitsForApproval)
        let notJSON = await model.create(definition: "nope")
        XCTAssertFalse(notJSON)
        XCTAssertNotNil(model.errorMessage)
        await model.delete(water)
        XCTAssertEqual(server.count("DELETE /v1/automations/water"), 1)
        XCTAssertNil(model.automations.first { $0.id == "water" })
        let asked = await model.request("tell me when CI breaks")
        XCTAssertTrue(asked)
        XCTAssertEqual(server.requests.last { $0.line == "POST /v1/automations/request" }?.json["text"] as? String, "tell me when CI breaks")
        XCTAssertEqual(model.notice, "Sent to Mochi. The answer is in the chat on your Mac.")
    }

    // MARK: Meetings open without a lock

    func testMeetingsAndTranscriptTextLoadWithNoUnlockStep() async throws {
        let model = meetings()
        model.start()
        await waitUntil { !model.meetings.isEmpty }
        XCTAssertEqual(model.meetings.map(\.id), ["2026-11-15-1000", "2026-11-14-1400"])
        let transcript = await model.text("2026-11-14-1400", "transcript")
        XCTAssertEqual(transcript, "# Meeting\n[14:00:00] Me: hello secret-word\n")
        model.stop()
    }

    func testMeetingsKeepTheirDataAfterTheAppWasInTheBackground() async throws {
        let model = meetings()
        await model.refresh()
        _ = await model.text("2026-11-14-1400", "transcript")
        XCTAssertFalse(model.texts.isEmpty)
        XCTAssertEqual(model.meetings.count, 2)
        let again = await model.text("2026-11-14-1400", "transcript")
        XCTAssertNotNil(again)
        XCTAssertEqual(server.count("GET /v1/meetings/2026-11-14-1400/transcript"), 1)
    }

    /// The list fails and the state call after it works: the error must survive, and "No meetings" must not show.
    func testAFailedListShowsNoRowAndNotTheEmptyState() async throws {
        server.brokenRoutes = ["/v1/meetings": 500]
        let model = meetings()
        await model.refresh()
        XCTAssertTrue(model.loaded)
        XCTAssertEqual(server.count("GET /v1/meetings/state"), 1, "the state call after the failed list worked")
        XCTAssertNil(model.errorMessage, "a failed read shows no row")
        XCTAssertFalse(model.showsEmptyState)

        server.brokenRoutes = [:]
        await model.refresh()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.meetings.count, 2)
    }

    /// A cancelled first load (a restarted `.task`, a second reload) is no error and no empty list. The load after it fills the list.
    func testACancelledFirstLoadShowsNoErrorAndNoEmptyState() async throws {
        let model = meetings()
        let first = Task { await model.refresh() }
        first.cancel()
        await first.value
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.showsEmptyState)
        XCTAssertFalse(model.loaded)

        await model.refresh()
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.showsEmptyState)
        XCTAssertEqual(model.meetings.count, 2)
    }

    func testAListTheClientCannotDecodeShowsNoRowAndNotTheEmptyState() async throws {
        server.brokenRoutes = ["/v1/meetings": 200]
        let model = meetings()
        await model.refresh()
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.showsEmptyState)
    }

    func testAMacWithNoMeetingsShowsTheEmptyState() async throws {
        server.meetings = []
        let model = meetings()
        await model.refresh()
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.showsEmptyState)
    }

    func testTextIsHeldInMemoryAndReadOnce() async throws {
        let model = meetings()
        await model.refresh()
        _ = await model.text("2026-11-14-1400", "summary")
        _ = await model.text("2026-11-14-1400", "summary")
        XCTAssertEqual(server.count("GET /v1/meetings/2026-11-14-1400/summary"), 1, "held in memory after the first read")
    }

    func testStopRecordingRebuildAskAndDeleteReachTheMac() async throws {
        let model = meetings()
        await model.refresh()
        var recording = RemoteMeetingState(phase: "recording", appName: "Zoom")
        recording.chunksDone = 2
        server.meetingState = recording
        await model.refresh()
        XCTAssertTrue(model.state.isRecording)
        await model.stopRecording()
        XCTAssertEqual(server.count("POST /v1/meetings/stop"), 1)
        XCTAssertFalse(model.state.isRecording)
        let meeting = try XCTUnwrap(model.meetings.last)
        await model.regenerate(meeting, summaryOnly: true)
        XCTAssertEqual(server.requests.last { $0.path.hasSuffix("/regenerate") }?.query, "mode=summary")
        model.petName = { "Mochi" }
        await model.ask(meeting)
        XCTAssertEqual(model.notice, "Sent to Mochi. The answer is in the chat on your Mac.")
        XCTAssertEqual(server.count("POST /v1/meetings/2026-11-14-1400/ask"), 1)
        await model.delete(meeting)
        XCTAssertEqual(server.count("DELETE /v1/meetings/2026-11-14-1400"), 1)
        XCTAssertEqual(model.meetings.map(\.id), ["2026-11-15-1000"])
        // The app has no call that starts a recording.
        XCTAssertFalse(server.requests.contains { $0.path.contains("start") })
    }

    // MARK: Settings

    func testSettingsPatchPetAndUsage() async throws {
        let client = client()
        let model = PhoneSettingsModel(client: client, events: events(client), onUnauthorized: {})
        await model.refresh()
        XCTAssertEqual(model.config?.pet.name, "Ghost")
        XCTAssertEqual(model.pets.map(\.name), ["Ghost", "Fox"])
        XCTAssertEqual(model.usage?.rows.first?.requests, 12)
        await model.patch(["reminders": ["paused": true]])
        XCTAssertEqual(model.config?.reminders.paused, true)
        XCTAssertNil(model.errorMessage)
        await model.patch(["voice": ["baseUrl": "https://elsewhere.example"]])
        XCTAssertEqual(model.errorMessage, "\"voice.baseUrl\" cannot be changed from the phone")
        await model.select(try XCTUnwrap(model.pets.last))
        XCTAssertEqual(model.pets.first { $0.selected }?.name, "Fox")
        await model.patch(["meetings": ["enabled": false]])
        XCTAssertEqual(model.config?.meetings.enabled, false)
    }
}
