@testable import IronPetKit
import XCTest
@testable import IronPet
@testable import IronPetCore

/// Sync step 4b: a paired device sends into a session of a Mac by its id and fetches its images by thread and item, over the real
/// routes, with a scripted agent in place of the turn runner. The phone is an `IronPetClient` with its pairing token.
@MainActor
final class RemoteChatSessionsTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var chat: ChatSession!
    private var phone: IronPetClient!
    private var deviceID = ""
    private var turns: [ACPTurn] = []
    private var deliver: [(AgentEvent) -> Void] = []
    private var previousThreads: URL!
    private var threads: URL!
    private var files: URL!

    override func setUp() async throws {
        TestMemory.isolate()
        previousThreads = ThreadStore.directory
        threads = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-sessions-\(UUID().uuidString)")
        ThreadStore.directory = threads
        files = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-session-files-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        chat = ChatSession(restore: false, speech: SpeechPlayer())
        chat.workspace = FileManager.default.temporaryDirectory
        turns = []
        deliver = []
        chat.turnRunner = { [unowned self] turn, onEvent in turns.append(turn); deliver.append(onEvent) }
        h = RemoteServerHarness(chat: chat)
        try await h.start()
        let paired = try await h.pairDevice(name: "Ana's iPhone")
        deviceID = paired.deviceID
        phone = IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:\(h.port)")!), token: paired.token)
    }

    override func tearDown() async throws {
        await h.stop()
        SyncFiles.shared = nil
        ThreadStore.directory = previousThreads
        try? FileManager.default.removeItem(at: threads)
        try? FileManager.default.removeItem(at: files)
    }

    private func settle() async { for _ in 0..<10 { await Task.yield() }; await ChatSession.finishLaunching(); await Task.yield() }

    private func save(_ id: String, _ items: [ChatItem], owner: String? = nil) {
        ThreadStore.save(ChatThread(id: id, title: id, workspace: "/tmp/web-app", updatedAt: Date(), items: items, agent: chat.agent.id, owner: owner))
    }

    private func status(_ error: Error) -> Int? {
        if case ClientError.api(let status, _, _) = error { return status }
        return nil
    }

    private func code(_ error: Error) -> String? {
        if case ClientError.api(_, let code, _) = error { return code }
        return nil
    }

    /// Scenario 1: a send into a saved session that is not open opens it on the Mac, its agent answers there, and the message carries
    /// the phone as its sender.
    func testASendIntoASavedSessionOpensItAndTheAgentAnswersThere() async throws {
        save("t-saved", [ChatItem(kind: .user("old question")), ChatItem(kind: .assistant("old answer"))])
        chat.items = [ChatItem(kind: .user("another chat"))]

        let result = try await phone.sendMessage(threadID: "t-saved", text: "and now?", clientID: UUID().uuidString)
        XCTAssertEqual(result.outcome, "sent")
        XCTAssertEqual(result.threadID, "t-saved")
        XCTAssertEqual(chat.threadID, "t-saved", "the Mac opened the session")
        // The turn starts once the memory notes are built off the main actor.
        for _ in 0..<300 where turns.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(turns.count, 1, "its agent runs the turn")
        XCTAssertEqual(turns.first?.resume, "t-saved", "the turn resumes that session")

        let user = try XCTUnwrap(chat.items.last { if case .user = $0.kind { true } else { false } })
        XCTAssertEqual(result.itemID, user.id.uuidString)
        XCTAssertEqual(user.origin, ChatOrigin.iosClient)
        XCTAssertEqual(user.sender, ChatSender(device: deviceID, kind: "phone", name: "Ana's iPhone"))

        deliver.at(0)(.assistant("Here you go."))
        deliver.at(0)(.finished(error: nil))
        await settle()
        let detail = try await phone.chatThread(id: "t-saved")
        let sent = try XCTUnwrap(detail.items.first { $0.text == "and now?" })
        XCTAssertEqual(sent.sender, RemoteChatSender(deviceID: deviceID, kind: "phone", name: "Ana's iPhone"), "the sender goes over the wire")
        XCTAssertTrue(detail.items.contains { $0.kind == "assistant" && $0.text == "Here you go." })
    }

    /// Scenario 2: while a turn runs, a send into another session is refused as busy and nothing changes. After the turn ends, the
    /// same message sent again goes in, once.
    func testASendIntoAnotherSessionIsBusyWhileATurnRunsAndWorksOnRetry() async throws {
        save("t-other", [ChatItem(kind: .user("q"))])
        _ = try await phone.sendMessage(text: "work on the open chat")
        await settle()
        for _ in 0..<300 where turns.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(chat.isRunning)
        let openBefore = chat.threadID
        let clientID = UUID().uuidString

        do {
            _ = try await phone.sendMessage(threadID: "t-other", text: "later", clientID: clientID)
            XCTFail("a send into another session went through while a turn ran")
        } catch {
            XCTAssertEqual(status(error), 409)
        }
        XCTAssertEqual(chat.threadID, openBefore, "the open chat stays")
        XCTAssertEqual(turns.count, 1)

        deliver.at(0)(.finished(error: nil))
        await settle()
        let retried = try await phone.sendMessage(threadID: "t-other", text: "later", clientID: clientID)
        XCTAssertEqual(retried.outcome, "sent")
        XCTAssertEqual(chat.threadID, "t-other")
        let again = try await phone.sendMessage(threadID: "t-other", text: "later", clientID: clientID)
        XCTAssertEqual(again, retried, "a resend after a lost answer creates nothing")
        XCTAssertEqual(chat.items.filter { if case .user("later") = $0.kind { true } else { false } }.count, 1)
    }

    /// Into the session that is already open, a send while a turn runs goes in as on the open chat today: the turn takes it.
    func testASendIntoTheOpenSessionWhileATurnRunsIsTakenAsToday() async throws {
        save("t-open", [])
        _ = try await phone.sendMessage(threadID: "t-open", text: "first")
        XCTAssertTrue(chat.isRunning)
        let second = try await phone.sendMessage(threadID: "t-open", text: "second")
        XCTAssertNotEqual(second.outcome, "sent", "a running turn queues or steers it")
        XCTAssertEqual(chat.threadID, "t-open")
    }

    /// Scenario 6: a session this Mac does not run is refused and nothing opens. An unknown one is 404.
    func testASessionOfAnotherDeviceIsRefused() async throws {
        let files = SyncFiles(database: h.database)
        SyncFiles.shared = files
        save("t-theirs", [ChatItem(kind: .user("q"))], owner: "node_otherdevice")
        save("t-mine", [ChatItem(kind: .user("q"))], owner: files.nodeID)

        do {
            _ = try await phone.sendMessage(threadID: "t-theirs", text: "hi")
            XCTFail("a send into another device's session went through")
        } catch {
            XCTAssertEqual(status(error), 403)
            XCTAssertEqual(code(error), "read_only")
        }
        XCTAssertNil(chat.threadID)
        XCTAssertTrue(turns.isEmpty)
        do {
            _ = try await phone.sendMessage(threadID: "t-nope", text: "hi")
            XCTFail("a send into an unknown session went through")
        } catch {
            XCTAssertEqual(status(error), 404)
        }
        let mine = try await phone.sendMessage(threadID: "t-mine", text: "hi")
        XCTAssertEqual(mine.outcome, "sent", "a session the Mac owns by its node id takes it")
    }

    /// Sync step 4d, decision 7: remote mode lists the threads synced to this Mac with the device that runs them, so the phone reads
    /// them only. This Mac's own threads carry no owner.
    func testTheThreadListNamesTheDeviceThatRunsASyncedThread() async throws {
        let files = SyncFiles(database: h.database)
        SyncFiles.shared = files
        save("t-theirs", [ChatItem(kind: .user("q"))], owner: "node_otherdevice")
        save("t-mine", [ChatItem(kind: .user("q"))], owner: files.nodeID)
        chat.refreshHistory()

        let threads = try await phone.chatThreads()
        let theirs = try XCTUnwrap(threads.first { $0.id == "t-theirs" })
        XCTAssertEqual(theirs.owner?.node, "node_otherdevice")
        XCTAssertEqual(theirs.owner?.name, SessionDevices.unknownName)
        XCTAssertEqual(theirs.owner?.symbol, SharedSymbols.otherDevice)
        XCTAssertFalse(theirs.isMacOwn)
        let mine = try XCTUnwrap(threads.first { $0.id == "t-mine" })
        XCTAssertNil(mine.owner)
        XCTAssertTrue(mine.isMacOwn)
    }

    /// Scenario 5: the image of a message in a session comes by thread and item, from the file when the session is not open and from
    /// the open chat when it is. A message that is not an image, an unknown item and another device's session give nothing.
    func testAnImageComesByThreadAndItem() async throws {
        let png = files.appendingPathComponent("shot.png")
        let bytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3])
        try bytes.write(to: png)
        let notes = files.appendingPathComponent("notes.txt")
        try Data("hello".utf8).write(to: notes)
        let shot = ChatItem(kind: .screenshot(png.path)), text = ChatItem(kind: .screenshot(notes.path)), question = ChatItem(kind: .user("look"))
        save("t-shots", [shot, text, question])

        let image = try await phone.downloadChatImage(threadID: "t-shots", itemID: shot.id.uuidString)
        XCTAssertEqual(image, bytes)
        // What another device holds after sync step 4a: a reference with this Mac's node, the session and the item's log entry.
        let reference = try XCTUnwrap(SyncedImage(reference: SyncedImage(node: "node_mac", session: "t-shots", item: shot.id.uuidString).reference))
        let byReference = try await phone.downloadChatImage(reference)
        XCTAssertEqual(byReference, bytes)
        for item in [text.id.uuidString, question.id.uuidString, UUID().uuidString, "..%2Fnotes.txt"] {
            do {
                _ = try await phone.downloadChatImage(threadID: "t-shots", itemID: item)
                XCTFail("\(item) gave a file")
            } catch {
                XCTAssertEqual(status(error), 404, item)
            }
        }

        _ = try await phone.sendMessage(threadID: "t-shots", text: "open it")
        XCTAssertEqual(chat.threadID, "t-shots")
        let fromOpen = try await phone.downloadChatImage(threadID: "t-shots", itemID: shot.id.uuidString)
        XCTAssertEqual(fromOpen, bytes, "the open session is read as it is now")

        SyncFiles.shared = SyncFiles(database: h.database)
        save("t-remote", [shot], owner: "node_otherdevice")
        do {
            _ = try await phone.downloadChatImage(threadID: "t-remote", itemID: shot.id.uuidString)
            XCTFail("another device's session gave a file")
        } catch {
            XCTAssertEqual(status(error), 403)
        }
    }

    /// The Mac's chat shows who sent a message: an iPhone keeps its label, another Mac shows its name.
    func testTheBadgeNamesTheSendingDevice() {
        XCTAssertEqual(ChatOrigin.badge(for: ChatOrigin.iosClient)?.label, "iPhone")
        XCTAssertEqual(ChatOrigin.badge(for: ChatOrigin.iosClient, sender: ChatSender(device: "d", kind: "phone", name: "Ana's iPhone"))?.help,
                       "Sent from Ana's iPhone")
        let mac = ChatOrigin.badge(for: ChatOrigin.macClient, sender: ChatSender(device: "d", kind: "mac", name: "MacBook Pro"))
        XCTAssertEqual(mac?.label, "MacBook Pro")
        XCTAssertEqual(mac?.help, "Sent from MacBook Pro")
        XCTAssertEqual(ChatOrigin.paired(device: "d", kind: "mac", name: "Mini").client, ChatOrigin.macClient)
        XCTAssertEqual(ChatOrigin.paired(device: "d", kind: "phone", name: "Phone").client, ChatOrigin.iosClient)
    }

    /// A message from the desktop app is the `ios` client with sender kind `windows`: it shows the device name and a computer.
    func testTheBadgeForADesktopAppMessageNamesTheComputer() {
        let origin = ChatOrigin.paired(device: "d", kind: "windows", name: "OFFICE-PC")
        XCTAssertEqual(origin.client, ChatOrigin.iosClient)
        let badge = ChatOrigin.badge(for: origin.client, sender: origin.sender)
        XCTAssertEqual(badge?.label, "OFFICE-PC")
        XCTAssertEqual(badge?.help, "Sent from OFFICE-PC")
        XCTAssertEqual(badge?.symbol, SharedSymbols.sourceComputer)
        // A message saved before the fix has the same origin and sender, so it reads the same.
        XCTAssertEqual(ChatOrigin.badge(for: "ios", sender: ChatSender(device: "d", kind: "windows", name: "PC"))?.symbol, "desktopcomputer")
    }

    func testThePhoneAndMacBadgesKeepTheirSymbols() {
        XCTAssertEqual(ChatOrigin.badge(for: "ios")?.symbol, SharedSymbols.sourceIPhone)
        XCTAssertEqual(ChatOrigin.badge(for: "ios", sender: ChatSender(device: "d", kind: "phone", name: "Ana's iPhone"))?.symbol, SharedSymbols.sourceIPhone)
        XCTAssertEqual(ChatOrigin.badge(for: "mac", sender: ChatSender(device: "d", kind: "mac", name: "MacBook Pro"))?.symbol, SharedSymbols.sourceMac)
    }
}
