import Foundation
import IronPetKit

/// The phone agent's provider in demo mode: it streams a fixed answer in the wire format of the provider the request is for, so the
/// agent screen works without an API key and nothing goes to Anthropic or OpenAI.
struct DemoAgentTransport: AgentTransport {
    static let answer = "Hi, I'm Ghost on your iPhone. With your own API key I answer here without the Mac: I can add to your Inbox, "
        + "read your calendar and look things up. In the demo this answer is built in."

    func lines(for request: AgentHTTPRequest) -> AsyncThrowingStream<String, Error> {
        let openAI = request.url.host?.contains("openai") == true
        let words = Self.answer.split(separator: " ").map(String.init)
        return AsyncThrowingStream { continuation in
            let task = Task {
                for (index, word) in words.enumerated() {
                    guard !Task.isCancelled else { break }
                    let piece = index == 0 ? word : " " + word
                    continuation.yield("data: " + Self.json(openAI ? ["type": "response.output_text.delta", "delta": piece]
                                                                    : ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": piece]]))
                    continuation.yield("")
                    try? await Task.sleep(for: .milliseconds(30))
                }
                continuation.yield("data: " + Self.json(["type": openAI ? "response.completed" : "message_stop"]))
                continuation.yield("")
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func json(_ object: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: object)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
}

/// The agent's web and calendar tools in demo mode. The canned answer calls no tool, and these refuse in case one is asked for, so the
/// demo opens no page and never shows the calendar prompt.
struct DemoAgentTools: WebFetching, DeviceCalendarHost {
    struct Unavailable: LocalizedError { var errorDescription: String? { "Not available in the demo." } }
    func fetch(_ url: URL) async throws -> String { throw Unavailable() }
    func events(from start: Date, to end: Date) async throws -> [CalendarEntry] { throw Unavailable() }
    func addReminder(title: String, due: Date?) async throws { throw Unavailable() }
}
