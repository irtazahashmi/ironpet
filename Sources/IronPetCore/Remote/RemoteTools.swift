import Foundation
import IronPetKit

/// The one tool the Mac adds for paired devices: it reads a text file inside the folders the chat works in (`ChatPreviewRoots`).
/// It has no write form. The path check is `RemoteFilePreview.resolve(_:inside:)`, so a file outside those folders is refused,
/// and a key or a `.env` file is refused with the preview route's own message.
package enum RemoteFileTool {
    package static let name = "files_read"

    package static var definition: [String: Any] {
        [
            "name": name,
            "description": "Reads one text file on this Mac, read-only. Only files inside the folders the Mac's chat works in can be read. Keys and .env files are refused.",
            "inputSchema": [
                "type": "object",
                "properties": ["path": ["type": "string", "description": "The absolute path of the file, or one starting with ~/."]],
                "required": ["path"],
            ] as [String: Any],
        ]
    }

    /// The text of the file, or a refusal for a path outside the roots or a secret path.
    package static func call(_ arguments: [String: Any], roots: [String]) async -> Result<String, RemoteFailure> {
        guard let path = arguments["path"] as? String, !path.isEmpty else { return .failure(.invalid("path is required")) }
        do {
            let file = try RemoteFilePreview.resolve(path, inside: roots)
            let preview = try await Task.detached { try RemoteFilePreview.read(file) }.value
            guard preview.contentType.hasPrefix("text/"), var text = String(data: preview.data, encoding: .utf8) else {
                return .failure(RemoteFailure(status: 415, code: "unsupported", message: "files_read reads text files only"))
            }
            if preview.truncated { text += "\n[the file is longer; this is its first \(RemoteFilePreview.maxTextBytes) bytes]" }
            return .success(text)
        } catch {
            return .failure(RemoteFailure(error))
        }
    }
}

/// What a paired device sees when a call has to wait for its approval.
package struct RemoteToolApproval: Equatable {
    package var id: String
    package var tool: String
    package var title: String
    package var detail: String
    /// The Mac's name, for the "Runs on: <name>" line.
    package var runsOn: String

    package var json: [String: Any] {
        ["id": id, "tool": tool, "title": title, "detail": detail, "runs_on": runsOn, "label": "Runs on: \(runsOn)"]
    }
}

/// The Mac's tools for paired devices: `GET /v1/tools` lists them and `POST /v1/tools/call` runs one.
///
/// A call goes through `MCPEndpoint.handle`, the path the Mac's own agent uses, so the hidden job tools, the Desktop control switch,
/// the privacy checks and the approval gate answer the same way. A call that needs approval raises the same approval as on the Mac,
/// but the question goes to the asking device: the call answers 202 with the approval and waits. The device decides with
/// `POST /v1/tools/approvals/:id`. No answer within `approvalTimeout` seconds is a decline.
@MainActor
package final class RemoteTools {
    package static let approvalTimeout: TimeInterval = 120

    package init(api: IronPetAPI, macName: @escaping () -> String, macNode: @escaping () -> String?,
                 approvalTimeout: TimeInterval = RemoteTools.approvalTimeout, toolLog: @escaping @Sendable (RemoteToolLogRow) -> Void = { _ in },
                 toolLogExit: @escaping @Sendable (String, String, Int?) -> Void = { _, _, _ in }, shell: RemoteShell = RemoteShell()) {
        self.api = api
        self.shell = shell
        self.toolLog = toolLog
        self.toolLogExit = toolLogExit
        self.macName = macName
        self.macNode = macNode
        self.timeout = approvalTimeout
    }

    private let api: IronPetAPI
    private let macName: () -> String
    private let macNode: () -> String?
    private let timeout: TimeInterval
    private let toolLog: @Sendable (RemoteToolLogRow) -> Void
    private let toolLogExit: @Sendable (String, String, Int?) -> Void
    /// The commands paired Macs run here (`shell_run`).
    package let shell: RemoteShell
    /// What each Mac's agent has read, for `files_edit` (see `RemoteMacControl`).
    private let ledger = RemoteReadLedger()

    /// One call that is running or waits for its device. A nested type does not inherit `@MainActor`, and `emit` and `next()` must run on one actor or an answer that comes back at once is lost.
    @MainActor private final class Call {
        enum Event {
            case approval(DesktopApproval)
            case finished([String: Any])
        }

        let id = UUID().uuidString.lowercased()
        let device: String
        let tool: String
        let run: ToolRun
        var answer: ((Bool) -> Void)?
        private var buffered: Event?
        private var waiter: ((Event) -> Void)?

        init(device: String, tool: String, run: ToolRun) {
            self.device = device
            self.tool = tool
            self.run = run
        }

        func emit(_ event: Event) {
            if let waiter { self.waiter = nil; waiter(event) } else { buffered = event }
        }

        func next() async -> Event {
            if let event = buffered { buffered = nil; return event }
            return await withCheckedContinuation { continuation in waiter = { continuation.resume(returning: $0) } }
        }
    }

    private var calls: [String: Call] = [:]

    /// A call's answer: `status` is 200 for a finished call and 202 for one that waits.
    package struct Reply {
        package var status: Int
        package var body: [String: Any]

        package init(status: Int, body: [String: Any]) {
            self.status = status
            self.body = body
        }
    }

    // MARK: List

    package func list(scope: String?, device: RemoteDevice) -> [String: Any] {
        ["mac": ["name": macName(), "node_id": macNode() as Any],
         "tools": Self.tools(scope: scope, control: RemoteMacControl.allowed(device))]
    }

    /// With `control` the folder-limited `files_read` is the open one and the file tools follow it. A job never gets them.
    package static func tools(scope: String?, control: Bool = false) -> [[String: Any]] {
        let open = control && scope != "job"
        let all = (MCPEndpoint.tools + [open ? RemoteMacControl.readDefinition : RemoteFileTool.definition] + (open ? RemoteMacControl.definitions : [])).filter {
            !SettingsMCP.mutatingNames.contains($0["name"] as? String ?? "")
        }
        return scope == "job" ? all.filter { !MCPEndpoint.jobOnlyHidden.contains($0["name"] as? String ?? "") } : all
    }

    // MARK: Call

    /// `{name, arguments?, agent?, scope?}`. `scope` is `job` for a call under the rules of a background job. `agent` is the id of the
    /// agent on the device that asked.
    package func call(device: RemoteDevice, _ body: [String: Any]) async throws -> Reply {
        guard let name = body["name"] as? String, !name.isEmpty else { throw RemoteFailure.invalid("name is required") }
        let arguments = body["arguments"] as? [String: Any] ?? [:]
        let scope = body["scope"] as? String
        if let scope, scope != "job" { throw RemoteFailure.invalid("scope must be job or left out") }
        let agent = (body["agent"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let run = ToolRun(name: name, askedNode: device.nodeID, askedAgent: agent ?? ToolRun.defaultAgent, ranNode: macNode())

        let call = Call(device: device.id, tool: name, run: run)
        calls[call.id] = call
        let approver: @Sendable (DesktopApproval) async -> Bool = { [weak self] request in
            await self?.ask(call, request) ?? false
        }
        Task { @MainActor [self] in
            let result = await DesktopService.$approver.withValue(approver) {
                await execute(name, arguments, device: device, jobScope: scope == "job", agent: agent, author: "remote:\(device.id)")
            }
            call.emit(.finished(result))
        }
        return reply(await call.next(), call)
    }

    /// `{approve: Bool}`. Only the device that made the call may answer. Returns what the call returned once it has run or been declined.
    package func decide(device: RemoteDevice, id: String, _ body: [String: Any]) async throws -> Reply {
        guard let approve = body["approve"] as? Bool else { throw RemoteFailure.invalid("approve must be true or false") }
        guard let call = calls[id], call.device == device.id, let answer = call.answer else {
            throw RemoteFailure(status: 404, code: "not_found", message: "no approval with that id is waiting")
        }
        call.answer = nil
        answer(approve)
        return reply(await call.next(), call)
    }

    private func reply(_ event: Call.Event, _ call: Call) -> Reply {
        switch event {
        case .approval(let request):
            let approval = RemoteToolApproval(id: call.id, tool: call.tool, title: request.title, detail: request.detail, runsOn: macName())
            return Reply(status: 202, body: ["approval": approval.json])
        case .finished(let result):
            calls[call.id] = nil
            return Reply(status: 200, body: ["result": result, "run": call.run.object ?? [:]])
        }
    }

    /// Hands the approval to the asking device and waits for its answer.
    private func ask(_ call: Call, _ request: DesktopApproval) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            var answered = false
            let finish: (Bool) -> Void = { answer in
                guard !answered else { return }
                answered = true
                continuation.resume(returning: answer)
            }
            call.answer = finish
            call.emit(.approval(request))
            Task { @MainActor [timeout, weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                if !answered { self?.calls[call.id] = nil }
                finish(false)
            }
        }
    }

    // MARK: Running

    /// The MCP result of the call. `author` is `remote:<device id>`, so an automation the call creates waits for the user's approval even with auto-approve on.
    /// The MCP result of the call: `content` and `isError`, as the Mac's agent gets it.
    private func execute(_ name: String, _ arguments: [String: Any], device: RemoteDevice, jobScope: Bool, agent: String?, author: String) async -> [String: Any] {
        if let controlled = await RemoteMacControl.run(name, arguments, device: device, agent: agent ?? ToolRun.defaultAgent, jobScope: jobScope,
                                                       ledger: ledger, shell: shell, log: toolLog, logExit: toolLogExit) { return controlled }
        if name == RemoteFileTool.name {
            let options = await api.chat.options()
            let roots = ChatPreviewRoots.compute(folder: options.folder, agentId: options.agent.id)
            switch await RemoteFileTool.call(arguments, roots: roots) {
            case .success(let text): return Self.text(text, isError: false)
            case .failure(let failure): return Self.text(failure.message, isError: true)
            }
        }
        if SettingsMCP.mutatingNames.contains(name) {
            return Self.text("\(name) is not available to paired devices; use PATCH /v1/settings for allowed phone settings or change it on the Mac.", isError: true)
        }
        var params: [String: Any] = ["name": name, "arguments": arguments]
        if params["arguments"] == nil { params["arguments"] = [String: Any]() }
        let message: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": params]
        let body = (try? JSONSerialization.data(withJSONObject: message)) ?? Data()
        let settingsServices = SettingsMCP.Services(api: api)
        let answer = await MCPEndpoint.handle(
            body, automations: api.automations, tasks: api.tasks, screen: api.screen, desktop: api.desktop, memory: api.memory,
            assistant: api.assistant, caller: nil, jobScope: jobScope, notifications: api.notifications, records: api.records,
            agentRecords: api.agentRecords, agent: agent, chat: api.chat, dashboards: api.dashboards, journal: api.journal,
            settings: settingsServices, author: author)
        let object = (try? JSONSerialization.jsonObject(with: answer.body)) as? [String: Any] ?? [:]
        if let result = object["result"] as? [String: Any] { return result }
        let error = object["error"] as? [String: Any]
        return Self.text(error?["message"] as? String ?? "the tool call failed", isError: true)
    }

    private static func text(_ text: String, isError: Bool) -> [String: Any] {
        ["content": [["type": "text", "text": text]], "isError": isError]
    }
}
