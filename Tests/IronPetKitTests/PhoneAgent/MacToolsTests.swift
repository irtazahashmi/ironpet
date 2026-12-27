import XCTest
@testable import IronPetKit

/// The phone agent's view of a paired Mac's tools, with a fake Mac: names, reachability, approvals and failures.
final class MacToolsTests: XCTestCase {
    final class FakeMacRemote: MacToolRemote, @unchecked Sendable {
        private let lock = NSLock()
        var list: Result<RemoteToolList, Error>
        var delay: UInt64 = 0
        var outcome: Result<RemoteToolOutcome, Error> = .success(.finished(RemoteToolResult(text: "ok", isError: false), run: nil))
        var decision: Result<RemoteToolOutcome, Error> = .success(.finished(RemoteToolResult(text: "ran", isError: false), run: nil))
        private(set) var calls: [String] = []
        private(set) var arguments: [[String: Any]] = []
        private(set) var decisions: [Bool] = []

        init(name: String, tools: [String] = ["files_read"], node: String? = "mac-node") {
            let schema = "{\"properties\":{\"path\":{\"type\":\"string\"},\"deep\":{\"type\":\"boolean\"}},\"required\":[\"path\"],\"type\":\"object\"}"
            list = .success(RemoteToolList(mac: .init(name: name, nodeID: node), tools: tools.map { RemoteTool(name: $0, description: "Reads a file", inputSchema: schema) }))
        }

        func listTools() async throws -> RemoteToolList {
            if delay > 0 { try await Task.sleep(nanoseconds: delay) }
            return try list.get()
        }

        func call(_ name: String, arguments: [String: Any]) async throws -> RemoteToolOutcome {
            lock.lock(); calls.append(name); self.arguments.append(arguments); lock.unlock()
            return try outcome.get()
        }

        func decide(_ approval: RemoteToolApprovalRequest, approve: Bool) async throws -> RemoteToolOutcome {
            lock.lock(); decisions.append(approve); lock.unlock()
            return try decision.get()
        }
    }

    struct Approver: MacToolApprover {
        let answer: Bool
        let seen: Seen
        final class Seen: @unchecked Sendable { var runsOn: [String] = []; var titles: [String] = []; var tools: [String] = [] }
        func approve(title: String, detail: String, runsOn: String) async -> Bool {
            seen.runsOn.append(runsOn); seen.titles.append(title)
            return answer
        }
        func approve(title: String, detail: String, runsOn: String, tool: String) async -> Bool {
            seen.tools.append(tool)
            return await approve(title: title, detail: detail, runsOn: runsOn)
        }
    }

    private func approval() -> RemoteToolApprovalRequest {
        try! JSONDecoder().decode(RemoteToolApprovalRequest.self, from: Data(
            "{\"id\":\"c1\",\"tool\":\"desktop_open_url\",\"title\":\"Open a URL\",\"detail\":\"x\",\"runs_on\":\"MacBook Pro\",\"label\":\"Runs on: MacBook Pro\"}".utf8))
    }

    private func load(_ remote: FakeMacRemote, name: String = "MacBook Pro", answer: Bool = true, timeout: TimeInterval = 1) async -> (MacTools, Approver.Seen) {
        let seen = Approver.Seen()
        let tools = await MacTools.load([MacToolTarget(deviceID: "d1", name: name, remote: remote)], approver: Approver(answer: answer, seen: seen), timeout: timeout)
        return (tools, seen)
    }

    func testAToolIsNamedForTheMacAndItsDescriptionSaysWhereItRuns() async throws {
        let (tools, _) = await load(FakeMacRemote(name: "MacBook Pro"))
        let tool = try XCTUnwrap(tools.tools.first)
        XCTAssertEqual(tool.name, "macbook_pro__files_read")
        XCTAssertTrue(tool.detail.hasPrefix("Runs on MacBook Pro."))
        XCTAssertEqual(tool.schema["type"], .string("object"))
        guard case .object(let properties)? = tool.schema["properties"], case .object(let deep)? = properties["deep"] else { return XCTFail("no properties") }
        XCTAssertEqual(deep["type"], .string("boolean"), "the schema keeps its types")
        XCTAssertEqual(tools.macName(forToolNamed: tool.name), "MacBook Pro")
        let run = try XCTUnwrap(tools.run(forToolNamed: tool.name))
        XCTAssertEqual(run.name, "files_read")
        XCTAssertEqual(run.ranNode, "mac-node")
        XCTAssertTrue(tools.promptNote?.contains("MacBook Pro") == true)
    }

    func testTwoMacsWithTheSameNameGetDifferentToolNamesAndLongNamesStayWithinTheLimit() async throws {
        let one = FakeMacRemote(name: "Mac")
        let two = FakeMacRemote(name: "Mac")
        let tools = await MacTools.load([MacToolTarget(deviceID: "a", name: "Mac", remote: one), MacToolTarget(deviceID: "b", name: "Mac", remote: two)],
                                        approver: Approver(answer: true, seen: .init()))
        XCTAssertEqual(tools.tools.map(\.name), ["mac__files_read", "mac_2__files_read"])
        let long = FakeMacRemote(name: String(repeating: "Studio ", count: 20), tools: [String(repeating: "t", count: 60)])
        let (longTools, _) = await load(long)
        XCTAssertLessThanOrEqual(try XCTUnwrap(longTools.tools.first).name.count, 64)
    }

    func testAMacThatFailsOrIsSlowHasNoToolsAndIsNamedAsUnreachable() async throws {
        let off = FakeMacRemote(name: "Studio")
        off.list = .failure(ClientError.transport("offline"))
        let (tools, _) = await load(off, name: "Studio")
        XCTAssertTrue(tools.tools.isEmpty)
        XCTAssertEqual(tools.unreachable, ["Studio"])
        let note = try XCTUnwrap(tools.promptNote)
        XCTAssertTrue(note.contains("not reachable now: Studio"), note)
        XCTAssertTrue(note.contains("did not queue"), note)

        let slow = FakeMacRemote(name: "Slow")
        slow.delay = 5_000_000_000
        let started = Date()
        let (slowTools, _) = await load(slow, name: "Slow", timeout: 0.1)
        XCTAssertEqual(slowTools.unreachable, ["Slow"])
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    func testAReachableMacBesideAnUnreachableOneKeepsItsTools() async throws {
        let on = FakeMacRemote(name: "Laptop")
        let off = FakeMacRemote(name: "Studio")
        off.list = .failure(ClientError.timedOut)
        let tools = await MacTools.load([MacToolTarget(deviceID: "a", name: "Laptop", remote: on), MacToolTarget(deviceID: "b", name: "Studio", remote: off)],
                                        approver: Approver(answer: true, seen: .init()))
        XCTAssertEqual(tools.tools.map(\.name), ["laptop__files_read"])
        XCTAssertEqual(tools.unreachable, ["Studio"])
    }

    func testACallReturnsTheMacsText() async throws {
        let remote = FakeMacRemote(name: "Laptop")
        remote.outcome = .success(.finished(RemoteToolResult(text: "file text", isError: false), run: nil))
        let (tools, seen) = await load(remote)
        let text = try await XCTUnwrap(tools.tools.first).run(["path": "/a"])
        XCTAssertEqual(text, "file text")
        XCTAssertEqual(remote.calls, ["files_read"], "the Mac gets its own name for the tool")
        XCTAssertTrue(seen.runsOn.isEmpty, "a call that needs no approval asks nothing")
    }

    func testAMacRefusalKeepsTheMacsWords() async throws {
        let remote = FakeMacRemote(name: "Laptop")
        remote.outcome = .success(.finished(RemoteToolResult(text: "That file is outside the folders this Mac allows.", isError: true), run: nil))
        let (tools, _) = await load(remote)
        do { _ = try await XCTUnwrap(tools.tools.first).run([:]); XCTFail("expected a refusal") } catch {
            XCTAssertEqual((error as? AgentError)?.message, "That file is outside the folders this Mac allows.")
        }
        remote.outcome = .failure(ClientError.api(status: 403, code: "forbidden", message: "Desktop control is off on this Mac."))
        do { _ = try await XCTUnwrap(tools.tools.first).run([:]); XCTFail("expected a refusal") } catch {
            XCTAssertEqual((error as? AgentError)?.message, "Desktop control is off on this Mac.")
        }
    }

    func testAnApprovedCallShowsRunsOnAndTheMacRunsItOnlyAfterApprove() async throws {
        let remote = FakeMacRemote(name: "MacBook Pro", tools: ["desktop_open_url"])
        remote.outcome = .success(.needsApproval(approval()))
        let (tools, seen) = await load(remote, answer: true)
        let text = try await XCTUnwrap(tools.tools.first).run(["url": "https://example.com"])
        XCTAssertEqual(text, "ran")
        XCTAssertEqual(seen.runsOn, ["MacBook Pro"])
        XCTAssertEqual(seen.titles, ["Open a URL"])
        XCTAssertEqual(remote.decisions, [true])
    }

    func testTheApproverGetsTheToolNamedForItsMac() async throws {
        let remote = FakeMacRemote(name: "MacBook Pro", tools: ["desktop_open_url"])
        remote.outcome = .success(.needsApproval(approval()))
        let (tools, seen) = await load(remote, answer: true)
        _ = try await XCTUnwrap(tools.tools.first).run([:])
        XCTAssertEqual(seen.tools, ["macbook_pro__desktop_open_url"], "the same tool of another Mac is a different entry")
    }

    func testADeclinedCallTellsTheMacNoAndRunsNothing() async throws {
        let remote = FakeMacRemote(name: "MacBook Pro", tools: ["desktop_open_url"])
        remote.outcome = .success(.needsApproval(approval()))
        remote.decision = .success(.finished(RemoteToolResult(text: "The user declined.", isError: true), run: nil))
        let (tools, _) = await load(remote, answer: false)
        do { _ = try await XCTUnwrap(tools.tools.first).run([:]); XCTFail("expected a decline") } catch {
            XCTAssertTrue((error as? AgentError)?.message.contains("declined") == true)
        }
        XCTAssertEqual(remote.decisions, [false], "the Mac was told no, so it runs nothing")
    }

    func testACallToAMacThatWentOffSaysNotReachableAndNothingIsQueued() async throws {
        let remote = FakeMacRemote(name: "Laptop")
        let (tools, _) = await load(remote)
        remote.outcome = .failure(ClientError.transport("connection refused"))
        do { _ = try await XCTUnwrap(tools.tools.first).run([:]); XCTFail("expected a failure") } catch {
            let message = (error as? AgentError)?.message ?? ""
            XCTAssertTrue(message.contains("Laptop is not reachable"), message)
            XCTAssertTrue(message.contains("nothing is queued"), message)
        }
        remote.outcome = .success(.finished(RemoteToolResult(text: "ran", isError: false), run: nil))
        XCTAssertEqual(remote.calls, ["files_read"], "the failed call was not retried in the background")
    }

    func testAMacThatKeepsAskingForApprovalIsStopped() async throws {
        let remote = FakeMacRemote(name: "Laptop", tools: ["desktop_open_url"])
        remote.outcome = .success(.needsApproval(approval()))
        remote.decision = .success(.needsApproval(approval()))
        let (tools, _) = await load(remote)
        do { _ = try await XCTUnwrap(tools.tools.first).run([:]); XCTFail("expected a stop") } catch {
            XCTAssertTrue((error as? AgentError)?.message.contains("kept asking") == true)
        }
        XCTAssertLessThanOrEqual(remote.decisions.count, 3)
    }

    func testThePromptNamesNothingWhenNoMacIsPaired() {
        XCTAssertNil(MacTools.empty.promptNote)
        let prompt = PhoneAgentPrompt.system(skills: [], standalone: true, macs: "Laptop note")
        XCTAssertTrue(prompt.contains("Laptop note"))
    }

    func testTheMacsWordListToolsAreLeftOutBecauseThePhoneHasItsOwn() async throws {
        let (tools, _) = await load(FakeMacRemote(name: "Laptop", tools: ["files_read", "word_list_add", "word_list_list"]))
        XCTAssertEqual(tools.tools.map(\.name), ["laptop__files_read"])
    }

    // MARK: Shell on a Mac (#1250)

    /// S3: `shell_run` reaches the agent with no approval card, and the phone adds a `run_id` the Mac can recognise on a second send.
    func testShellRunGetsALowercaseRunIdAndNeedsNoApprovalOnThePhone() async throws {
        let remote = FakeMacRemote(name: "MacBook Pro", tools: ["shell_run", "shell_output"])
        remote.outcome = .success(.finished(RemoteToolResult(text: "Exit code 0.", isError: false), run: nil))
        let (tools, seen) = await load(remote)
        let run = try XCTUnwrap(tools.tools.first { $0.name == "macbook_pro__shell_run" })
        let text = try await run.run(["command": "git status"])
        XCTAssertEqual(text, "Exit code 0.")
        XCTAssertTrue(seen.runsOn.isEmpty, "no approval card")
        let id = try XCTUnwrap(remote.arguments.first?["run_id"] as? String)
        XCTAssertEqual(id, id.lowercased())
        XCTAssertNotNil(UUID(uuidString: id))
        XCTAssertEqual(remote.arguments.first?["command"] as? String, "git status")
        // An id the agent chose is kept, and another tool gets none.
        _ = try await run.run(["command": "ls", "run_id": "mine"])
        XCTAssertEqual(remote.arguments.last?["run_id"] as? String, "mine")
        let output = try XCTUnwrap(tools.tools.first { $0.name == "macbook_pro__shell_output" })
        _ = try await output.run(["id": "mine"])
        XCTAssertNil(remote.arguments.last?["run_id"])
    }

    /// S4: a connection that drops while `shell_run` starts names the run id and sends the agent to `shell_output`. Other tools keep today's text.
    func testAShellRunThatLosesItsConnectionNamesTheRunIdAndPointsToShellOutput() async throws {
        for failure in [ClientError.transport("offline"), ClientError.timedOut] {
            let remote = FakeMacRemote(name: "MacBook Pro", tools: ["shell_run", "files_read"])
            remote.outcome = .failure(failure)
            let (tools, _) = await load(remote)
            let run = try XCTUnwrap(tools.tools.first { $0.name == "macbook_pro__shell_run" })
            do {
                _ = try await run.run(["command": "sleep 5"])
                XCTFail("a dropped connection throws")
            } catch {
                let id = try XCTUnwrap(remote.arguments.first?["run_id"] as? String)
                let message = (error as? AgentError)?.message ?? "\(error)"
                XCTAssertTrue(message.contains(id), message)
                XCTAssertTrue(message.contains("macbook_pro__shell_output"), message)
                XCTAssertTrue(message.contains("Do not run it again"), message)
                XCTAssertFalse(message.contains("nothing was run"), message)
            }
            let read = try XCTUnwrap(tools.tools.first { $0.name == "macbook_pro__files_read" })
            do { _ = try await read.run(["path": "/x"]); XCTFail("throws") } catch {
                XCTAssertTrue(((error as? AgentError)?.message ?? "").contains("not reachable, so nothing was run"))
            }
        }
    }
}
