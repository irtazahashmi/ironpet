import Foundation

// A stand-in for an agent CLI such as `cursor-agent acp`, for tests that must run without credentials. It speaks the Agent Client
// Protocol over standard input and output: JSON-RPC 2.0, one message per line. It answers every prompt with "stub reply to: <text>",
// sent as two `agent_message_chunk` updates so a client sees a stream, and with the stop reason `end_turn`.
// When `IRONPET_STUB_ANSWER_FILE` names a readable file, the reply is that file's text instead, so a test can give a background job
// (memory learning, the inbox scan, the journal) an answer it can parse. When `IRONPET_STUB_PROMPT_LOG` names a file, each prompt is
// appended to it, followed by a line that holds only `<<<end>>>`, so a test can count what an agent was asked.
// A prompt that says "ask permission" makes the stub send `session/request_permission` (tool "Bash", detail "ls", options allow and
// reject) and wait for the answer. The reply then says "permission: <option id>".

func send(_ object: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return }
    FileHandle.standardOutput.write(data + Data("\n".utf8))
}

func respond(_ id: Any, _ result: [String: Any]) { send(["jsonrpc": "2.0", "id": id, "result": result]) }

func chunk(_ session: String, _ text: String) {
    send(["jsonrpc": "2.0", "method": "session/update",
          "params": ["sessionId": session, "update": ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": text]]]])
}

// A child the stub started, which the stub waits for after its input ends, as an agent that lingers does.
var lingering: Int32?

while let line = readLine() {
    guard let message = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any], let method = message["method"] as? String,
          let id = message["id"] else { continue }
    let params = message["params"] as? [String: Any] ?? [:]
    // `IRONPET_STUB_REQUEST_LOG` names a file that gets each request as one line, so a test can read the session options and the model.
    if let log = ProcessInfo.processInfo.environment["IRONPET_STUB_REQUEST_LOG"], method != "session/prompt" {
        let entry = Data((line + "\n").utf8)
        if let handle = FileHandle(forWritingAtPath: log) {
            handle.seekToEndOfFile()
            handle.write(entry)
            try? handle.close()
        } else {
            try? entry.write(to: URL(fileURLWithPath: log))
        }
    }
    switch method {
    case "initialize":
        respond(id, ["protocolVersion": 1, "agentCapabilities": ["loadSession": false], "authMethods": []])
    case "session/new":
        // `IRONPET_STUB_MODELS` (comma separated) makes the stub offer those models, the first being its own default.
        if let list = ProcessInfo.processInfo.environment["IRONPET_STUB_MODELS"], !list.isEmpty {
            let ids = list.split(separator: ",").map(String.init)
            respond(id, ["sessionId": "stub-session", "models": ["currentModelId": ids[0], "availableModels": ids.map { ["modelId": $0, "name": $0] }]])
        } else {
            respond(id, ["sessionId": "stub-session"])
        }
    case "session/set_model":
        respond(id, [:])
    case "session/prompt":
        let blocks = params["prompt"] as? [[String: Any]] ?? []
        let text = blocks.compactMap { $0["text"] as? String }.joined(separator: " ")
        let session = params["sessionId"] as? String ?? "stub-session"
        if let log = ProcessInfo.processInfo.environment["IRONPET_STUB_PROMPT_LOG"] {
            let entry = Data((text + "\n<<<end>>>\n").utf8)
            if let handle = FileHandle(forWritingAtPath: log) {
                handle.seekToEndOfFile()
                handle.write(entry)
                try? handle.close()
            } else {
                try? entry.write(to: URL(fileURLWithPath: log))
            }
        }
        // A prompt that says "run sleep 3611" starts that command as a child, which stays in the stub's process group.
        if text.contains("run sleep 3611") {
            #if !os(Windows)
            // posix_spawn keeps the child in this process's group. Foundation's `Process` puts it in a group of its own.
            var pid: pid_t = 0
            let argv: [UnsafeMutablePointer<CChar>?] = [strdup("sleep"), strdup("3611"), nil]
            let envp: [UnsafeMutablePointer<CChar>?] = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
            if posix_spawn(&pid, "/bin/sleep", nil, nil, argv, envp) == 0 { lingering = pid }
            #endif
        }
        if text.contains("ask permission") {
            send(["jsonrpc": "2.0", "id": 9001, "method": "session/request_permission",
                  "params": ["sessionId": session,
                             "toolCall": ["toolCallId": "stub-tool", "title": "Run ls", "kind": "execute", "status": "pending", "rawInput": ["command": "ls"]],
                             "options": [["optionId": "allow-once", "name": "Allow", "kind": "allow_once"],
                                         ["optionId": "reject-once", "name": "Deny", "kind": "reject_once"]]]])
            // The answer is the next line that carries the request's id and no method.
            var chosen = "none"
            while let reply = readLine() {
                guard let object = (try? JSONSerialization.jsonObject(with: Data(reply.utf8))) as? [String: Any], object["method"] == nil,
                      (object["id"] as? Int) == 9001 else { continue }
                let outcome = (object["result"] as? [String: Any])?["outcome"] as? [String: Any]
                chosen = outcome?["optionId"] as? String ?? outcome?["outcome"] as? String ?? "none"
                break
            }
            chunk(session, "permission: \(chosen)")
            respond(id, ["stopReason": "end_turn"])
            continue
        }
        if let path = ProcessInfo.processInfo.environment["IRONPET_STUB_ANSWER_FILE"], let answer = try? String(contentsOfFile: path, encoding: .utf8) {
            chunk(session, answer)
        } else {
            chunk(session, "stub reply ")
            chunk(session, "to: \(text)")
        }
        respond(id, ["stopReason": "end_turn"])
    default:
        send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "unknown method \(method)"]])
    }
}

#if !os(Windows)
if let lingering { var status: Int32 = 0; waitpid(lingering, &status, 0) }
#endif
