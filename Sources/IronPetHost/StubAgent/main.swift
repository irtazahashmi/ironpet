import Foundation

// A stand-in for an agent CLI such as `cursor-agent acp`, for tests that must run without credentials. It speaks the Agent Client
// Protocol over standard input and output: JSON-RPC 2.0, one message per line. It answers every prompt with "stub reply to: <text>",
// sent as two `agent_message_chunk` updates so a client sees a stream, and with the stop reason `end_turn`.

func send(_ object: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return }
    FileHandle.standardOutput.write(data + Data("\n".utf8))
}

func respond(_ id: Any, _ result: [String: Any]) { send(["jsonrpc": "2.0", "id": id, "result": result]) }

func chunk(_ session: String, _ text: String) {
    send(["jsonrpc": "2.0", "method": "session/update",
          "params": ["sessionId": session, "update": ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": text]]]])
}

while let line = readLine() {
    guard let message = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any], let method = message["method"] as? String,
          let id = message["id"] else { continue }
    let params = message["params"] as? [String: Any] ?? [:]
    switch method {
    case "initialize":
        respond(id, ["protocolVersion": 1, "agentCapabilities": ["loadSession": false], "authMethods": []])
    case "session/new":
        respond(id, ["sessionId": "stub-session"])
    case "session/prompt":
        let blocks = params["prompt"] as? [[String: Any]] ?? []
        let text = blocks.compactMap { $0["text"] as? String }.joined(separator: " ")
        let session = params["sessionId"] as? String ?? "stub-session"
        // A prompt that says "run sleep 3611" starts that command as a child, which stays in the stub's process group.
        if text.contains("run sleep 3611") {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/bin/sleep")
            child.arguments = ["3611"]
            try? child.run()
        }
        chunk(session, "stub reply ")
        chunk(session, "to: \(text)")
        respond(id, ["stopReason": "end_turn"])
    default:
        send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "unknown method \(method)"]])
    }
}
