import AppKit
import SwiftUI
import XCTest
@testable import IronPet
@testable import IronPetCore
import IronPetKit
import IronPetMacServer

private final class Stub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body = #"{"text":"Ship on Friday.","segments":[{"start":0,"end":1,"text":"Ship on Friday."}]}"#
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// #919: what the recording bubble saves, and the prompt the live recorder and Regenerate send to the summary agent. The agent is a
/// small ACP program that logs what it is sent.
@MainActor
final class MeetingNotesPromptTests: XCTestCase {
    private var dir: URL!

    private static let script = #"""
    #!/usr/bin/env python3
    import json, os, sys
    log = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "prompts"), "a")
    def send(o): sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
    for line in sys.stdin:
        m = json.loads(line)
        method, mid, p = m.get("method"), m.get("id"), m.get("params", {})
        if method == "initialize":
            send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
        elif method == "session/new":
            send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "s"}})
        elif method == "session/prompt":
            log.write(json.dumps("".join(b.get("text", "") for b in p["prompt"])) + "\n"); log.flush()
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s", "update":
                  {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "## Summary\nShip on Friday."}}}})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        elif mid is not None:
            send({"jsonrpc": "2.0", "id": mid, "result": {}})
    """#

    override func setUp() async throws {
        TestMemory.isolate()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-notes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let agent = dir.appendingPathComponent("fake-agent")
        try Self.script.write(to: agent, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agent.path)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    private var agent: ACPAgent { ACPAgent(id: "fake", name: "Fake", command: dir.appendingPathComponent("fake-agent").path, args: [], helper: nil) }
    private var root: URL { dir.appendingPathComponent("meetings") }

    private func prompts() -> [String] {
        let text = (try? String(contentsOf: dir.appendingPathComponent("prompts"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { try? JSONDecoder().decode(String.self, from: Data($0.utf8)) }
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(30)
        while !condition() {
            if Date() > end { return XCTFail("timed out") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func controller() -> MeetingController {
        let controller = MeetingController()
        controller.isEnabled = { true }
        controller.meetingConfig = { Config.Meetings() }
        controller.meetingsRoot = root
        controller.recogniseSpeakers = { false }
        controller.spawner = POSIXProcessSpawner()
        let agent = agent
        controller.findSummaryAgent = { _ in agent }
        controller.makeTranscriber = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [Stub.self]
            return Transcriber(baseURL: "http://stub.test/v1", model: "m", apiKey: nil, session: URLSession(configuration: configuration))
        }
        return controller
    }

    private func start(_ controller: MeetingController) async throws {
        let samples = (0..<(4 * WAV.sampleRate)).map { Int16($0 / 20 % 2 == 0 ? 8000 : -8000) }
        let tone = dir.appendingPathComponent("room.wav")
        try WAV.encode(samples).write(to: tone)
        try controller.startTest(mic: tone, them: nil, room: true, appName: "ignored", lengths: .test(2))
        try await waitFor { controller.phase == .recording }
    }

    /// S1 and S4: typed text is on disk at once, and the live summary is asked with it.
    func testNotesTypedWhileRecordingAreSavedAtOnceAndSentWithTheSummary() async throws {
        let controller = controller()
        let api = MeetingsAPI(recorder: controller, library: MeetingLibrary(root: root))
        try await start(controller)
        let folder = try XCTUnwrap(api.recordingFolder)
        api.saveRecordingNotes("- budget is 40k", in: folder)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("notes.md"), encoding: .utf8), "- budget is 40k")
        api.saveRecordingNotes("late", in: root.appendingPathComponent("another"))
        XCTAssertEqual(api.recordingNotes, "- budget is 40k", "text typed for another recording is dropped")

        try await Task.sleep(for: .seconds(2.5))
        controller.stop()
        try await waitFor { controller.phase == .done }
        let prompt = try XCTUnwrap(prompts().first)
        XCTAssertTrue(prompt.contains("--- transcript.md ---"))
        XCTAssertTrue(prompt.contains("--- notes.md ---\n- budget is 40k"))
    }

    /// The close button's alert: Save is first, Continue Recording second, Discard third. Anything else keeps recording.
    func testEndAlertResponsesMapToActions() {
        XCTAssertEqual(MeetingController.endChoice(for: .alertFirstButtonReturn), .save)
        XCTAssertEqual(MeetingController.endChoice(for: .alertSecondButtonReturn), .continueRecording)
        XCTAssertEqual(MeetingController.endChoice(for: .alertThirdButtonReturn), .discard)
        XCTAssertEqual(MeetingController.endChoice(for: .abort), .continueRecording)
    }

    /// A note sent from the bubble is a stamped line, and a folder that is not the recording's is ignored.
    func testAddRecordingNoteWritesAStampedLine() async throws {
        let controller = controller()
        let api = MeetingsAPI(recorder: controller, library: MeetingLibrary(root: root))
        try await start(controller)
        let folder = try XCTUnwrap(api.recordingFolder)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        api.addRecordingNote("  first ", in: folder, at: date)
        api.addRecordingNote("   ", in: folder, at: date)
        api.addRecordingNote("second", in: folder, at: date)
        api.addRecordingNote("late", in: root.appendingPathComponent("another"), at: date)
        let stamp = MeetingNotes.stampedLine("x", at: date).dropLast(1)
        XCTAssertEqual(api.recordingNotes, "\(stamp)first\n\(stamp)second")
        controller.discard()
    }

    /// S2: the app quits without a stop. The next launch reads the meeting and its notes from disk.
    func testNotesOfARecordingThatWasNeverStoppedAreInTheMeetingAfterARelaunch() async throws {
        var controller: MeetingController? = self.controller()
        var api: MeetingsAPI? = MeetingsAPI(recorder: controller!, library: MeetingLibrary(root: root))
        try await start(controller!)
        api?.saveRecordingNotes("keep me", in: api?.recordingFolder)
        api = nil
        controller = nil

        let relaunched = MeetingsAPI(recorder: UnsupportedMeetingRecorder(), library: MeetingLibrary(root: root))
        await relaunched.reloaded()
        let meeting = try XCTUnwrap(relaunched.meetings.first)
        XCTAssertEqual(relaunched.notes(meeting.id), "keep me")
    }

    /// S4 and S6: Regenerate, in both modes, sends the notes as they are now and leaves the file alone.
    func testRegenerateSendsTheEditedNotesInBothModes() async throws {
        let folder = root.appendingPathComponent("2026-12-01-1030", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try WAV.encode((0..<(3 * WAV.sampleRate)).map { Int16($0 / 20 % 2 == 0 ? 8000 : -8000) }).write(to: folder.appendingPathComponent("mic-001.wav"))
        try "# Meeting 2026-12-01 10:30 (Zoom)\n[10:30:00] Me: words\n".write(to: folder.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
        let regenerator = MeetingRegenerator()
        regenerator.spawner = POSIXProcessSpawner()
        let agent = agent
        regenerator.findAgent = { _ in agent }
        regenerator.meetingConfig = { Config.Meetings() }
        regenerator.recogniseSpeakers = { false }
        regenerator.makeTranscriber = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [Stub.self]
            return Transcriber(baseURL: "http://stub.test/v1", model: "m", apiKey: nil, session: URLSession(configuration: configuration))
        }
        let record = try XCTUnwrap(MeetingLibrary.record(folder))
        for (mode, notes) in [(RegenerationMode.summaryOnly, "- first edit\n"), (.full, "- second edit\n")] {
            try MeetingNotes.save(notes, in: folder)
            let done = await regenerator.regenerate(record, mode: mode)
            XCTAssertTrue(done, regenerator.errors[record.id] ?? "")
            XCTAssertTrue(try XCTUnwrap(prompts().last).contains("--- notes.md ---\n" + notes))
            XCTAssertEqual(MeetingNotes.read(folder), notes)
        }
        XCTAssertEqual(prompts().count, 2)
    }

    // MARK: The bubble's keys

    /// The note field is a one-line `TextField`. It is an `NSTextField` until it has the keyboard, then its field editor is an `NSTextView`.
    private func noteFields(in view: NSView) -> [NSTextField] {
        ((view as? NSTextField).flatMap { $0.isEditable ? [$0] : nil } ?? []) + view.subviews.flatMap { noteFields(in: $0) }
    }

    /// Types `text` and presses Return in the field that has the keyboard.
    private func typeAndSubmit(_ text: String, in panel: NSPanel) throws {
        let editor = try XCTUnwrap(panel.firstResponder as? NSTextView, "the note field has the keyboard")
        editor.insertText(text, replacementRange: editor.selectedRange())
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                   windowNumber: panel.windowNumber, context: nil, characters: "\r",
                                                   charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        if !panel.performKeyEquivalent(with: event) { panel.sendEvent(event) }
    }

    /// Return in the note field adds a stamped line and does not end the recording, and the panel never gives the field the keyboard by itself.
    func testReturnInTheNotesAddsALineAndDoesNotStopTheRecording() async throws {
        let controller = controller()
        controller.meetingConfig = { var m = Config.Meetings(); m.autoSummary = false; return m }
        let api = MeetingsAPI(recorder: controller, library: MeetingLibrary(root: root))
        try await start(controller)
        let panel = MeetingPanel(controller: api)
        panel.present(near: CGRect(x: 400, y: 200, width: 100, height: 100))
        defer { panel.dismiss(); controller.stop() }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(panel.firstResponder is NSTextView, "the field does not take the keyboard by itself")
        let field = try XCTUnwrap(noteFields(in: try XCTUnwrap(panel.contentView)).first)
        panel.makeKeyAndOrderFront(nil)
        XCTAssertTrue(panel.makeFirstResponder(field))
        try await Task.sleep(for: .milliseconds(500))
        try typeAndSubmit("one", in: panel)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(controller.phase, .recording, "Return did not stop the recording")
        XCTAssertTrue(api.recordingNotes.hasSuffix("] one"), api.recordingNotes)
        XCTAssertEqual(field.stringValue, "", "the field is empty after the note is sent")
    }

    // MARK: The bubble panel (#1043)

    private func shownBubble(_ controller: MeetingController, meeting: Bool = true) async throws -> (BubblePanel, MeetingsAPI, BubbleStore) {
        let api = MeetingsAPI(recorder: controller, library: MeetingLibrary(root: root))
        let store = BubbleStore()
        let bubbles = BubblePanel(store: store, keepOnTop: false, meetings: { api })
        if meeting {
            store.show(BubbleDraft(id: "meeting", symbol: "record.circle", tint: .red, title: "Meeting", contentKind: .meeting))
        } else {
            store.show(BubbleDraft(id: "plain", symbol: "bell", tint: .red, title: "Plain"))
        }
        bubbles.follow(CGRect(x: 400, y: 200, width: 100, height: 100))
        try await Task.sleep(for: .milliseconds(500))
        return (bubbles, api, store)
    }

    /// S1, S5 and the Return check: the meeting bubble can be key, takes no keyboard by itself, and notes typed in it are saved.
    func testTheMeetingBubbleTakesTheKeyboardOnlyWhenAskedAndSavesTheNotes() async throws {
        let controller = controller()
        controller.meetingConfig = { var m = Config.Meetings(); m.autoSummary = false; return m }
        try await start(controller)
        let (bubbles, api, _) = try await shownBubble(controller)
        let panel = bubbles.panel
        defer { panel.orderOut(nil); controller.stop() }
        XCTAssertFalse(panel.isKeyWindow, "the bubble is not key by itself")
        XCTAssertFalse(panel.firstResponder is NSTextView, "the field does not take the keyboard by itself")
        let field = try XCTUnwrap(noteFields(in: try XCTUnwrap(panel.contentView)).first)
        XCTAssertTrue(panel.canBecomeKey)
        panel.makeKey()
        XCTAssertTrue(panel.makeFirstResponder(field))
        try await Task.sleep(for: .milliseconds(300))
        try typeAndSubmit("one", in: panel)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(controller.phase, .recording, "Return did not stop the recording")
        XCTAssertTrue(api.recordingNotes.hasSuffix("] one"), api.recordingNotes)

        // S4: Esc does nothing.
        panel.cancelOperation(nil)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(controller.phase, .recording)

        // S2: another window takes the keyboard, the bubble stays on screen.
        let other = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        other.makeKeyAndOrderFront(nil)
        defer { other.orderOut(nil) }
        XCTAssertFalse(panel.isKeyWindow)
        XCTAssertTrue(panel.isVisible)
    }

    /// AppKit gives a new window's first text field the keyboard. The bubble panel takes it back while it is not key (#1291).
    func testTheMeetingBubbleDropsATextFocusItWasNotAskedFor() async throws {
        let controller = controller()
        controller.meetingConfig = { var m = Config.Meetings(); m.autoSummary = false; return m }
        try await start(controller)
        let (bubbles, _, _) = try await shownBubble(controller)
        let panel = bubbles.panel
        defer { panel.orderOut(nil); controller.stop() }
        XCTAssertFalse(panel.isKeyWindow)
        let field = try XCTUnwrap(noteFields(in: try XCTUnwrap(panel.contentView)).first)
        panel.makeFirstResponder(field)
        XCTAssertTrue(panel.firstResponder is NSTextView, "the test gave the field the keyboard, as AppKit's auto-pick does")
        bubbles.follow(CGRect(x: 420, y: 220, width: 100, height: 100))
        await Task.yield()
        XCTAssertFalse(panel.firstResponder is NSTextView, "the panel took the unasked keyboard back")
        XCTAssertTrue(panel.isVisible)
    }

    /// S3: only the meeting bubble lets the panel become key.
    func testOnlyTheMeetingBubbleLetsThePanelBecomeKey() async throws {
        let controller = controller()
        let (plain, _, _) = try await shownBubble(controller, meeting: false)
        XCTAssertFalse(plain.panel.canBecomeKey)
        plain.panel.orderOut(nil)
        let (meeting, _, store) = try await shownBubble(controller)
        XCTAssertTrue(meeting.panel.canBecomeKey)
        meeting.panel.orderOut(nil)
        try? store.dismiss("meeting")
        XCTAssertFalse(meeting.panel.canBecomeKey)
    }
}
