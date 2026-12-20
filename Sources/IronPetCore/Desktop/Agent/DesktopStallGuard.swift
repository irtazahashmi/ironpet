import Foundation

/// A model stream that went quiet. `waited` is how long it was quiet, in seconds.
package struct DesktopStall: Error, Equatable, Sendable {
    package enum Phase: String, Equatable, Sendable {
        /// No progress event arrived after the request was sent.
        case beforeFirstEvent
        /// A progress event arrived, then none for too long.
        case midStream
    }

    package var phase: Phase
    package var waited: TimeInterval

    package init(_ phase: Phase, waited: TimeInterval) {
        self.phase = phase
        self.waited = waited
    }
}

/// One try of a model request: whether it stalled, and what the stream had reported before it ended.
package struct DesktopAttempt: Equatable, Sendable {
    package var stalled: DesktopStall?
    /// Seconds from sending the request to the end of this try.
    package var waited: TimeInterval
    /// What the stream reported before it ended. Nil when nothing was reported, so nothing is known about the billing.
    package var usage: DesktopUsage?
    package var cost: Double?
    /// How many tool calls of this try had run when it ended.
    package var ran: Int

    package init(stalled: DesktopStall? = nil, waited: TimeInterval = 0, usage: DesktopUsage? = nil, cost: Double? = nil, ran: Int = 0) {
        self.stalled = stalled
        self.waited = waited
        self.usage = usage
        self.cost = cost
        self.ran = ran
    }
}

/// Which lines of a stream show the model working. A ping or a comment line proves the connection is alive and nothing more.
package struct DesktopStallClassifier: Sendable {
    package enum Style: Sendable { case anthropic, openai }

    private let style: Style
    /// Whether a thinking block is open: the model may think for long without sending a token.
    package private(set) var thinkingOpen = false

    package init(_ style: Style) { self.style = style }

    package static var anthropic: DesktopStallClassifier { DesktopStallClassifier(.anthropic) }
    package static var openai: DesktopStallClassifier { DesktopStallClassifier(.openai) }

    /// Reads one line and says whether it is a progress event.
    package mutating func feed(_ line: String) -> Bool {
        guard line.hasPrefix("data:") else { return false }
        switch style {
        case .openai:
            // Only the two item events need parsing: a reasoning item opens the thinking window and its `done` closes it.
            let trimmed = line.dropFirst(5).drop { $0 == " " }
            if trimmed.contains("response.output_item.added") || trimmed.contains("response.output_item.done") {
                guard let event = AnthropicStream.json(String(trimmed)) else { return true }
                let kind = (event["item"] as? [String: Any])?["type"] as? String
                switch event["type"] as? String {
                case "response.output_item.added": thinkingOpen = kind == "reasoning"
                case "response.output_item.done": if kind == "reasoning" { thinkingOpen = false }
                default: break
                }
            }
            return true
        case .anthropic:
            // Only these three events need parsing. Every other data line counts at once.
            let trimmed = line.dropFirst(5).drop { $0 == " " }
            if trimmed.contains("\"ping\"") || trimmed.contains("content_block_start") || trimmed.contains("content_block_stop") {
                guard let event = AnthropicStream.json(String(trimmed)) else { return true }
                switch event["type"] as? String {
                case "ping": return false
                case "content_block_start":
                    let kind = (event["content_block"] as? [String: Any])?["type"] as? String
                    thinkingOpen = kind == "thinking" || kind == "redacted_thinking"
                case "content_block_stop": thinkingOpen = false
                default: break
                }
            }
            return true
        }
    }
}

/// Cuts a model stream that goes quiet. No progress event for `stallSeconds` from the request's start or the last event is a stall,
/// and `thinkingStallSeconds` inside an open thinking block. The clock and the sleep are injected so a test does not wait.
package struct DesktopStallGuard: Sendable {
    package static let stallSeconds: TimeInterval = 8
    package static let thinkingStallSeconds: TimeInterval = 30

    package var stallSeconds: TimeInterval
    package var thinkingStallSeconds: TimeInterval
    private let clock: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    package init(stallSeconds: TimeInterval = DesktopStallGuard.stallSeconds, thinkingStallSeconds: TimeInterval = DesktopStallGuard.thinkingStallSeconds,
                 clock: @escaping @Sendable () -> Date = { Date() },
                 sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64(max($0, 0.001) * 1_000_000_000)) }) {
        self.stallSeconds = stallSeconds
        self.thinkingStallSeconds = thinkingStallSeconds
        self.clock = clock
        self.sleep = sleep
    }

    /// Calls `transport.stream`, and gives up with `DesktopStall(.beforeFirstEvent)` when the headers do not arrive in time. The clock
    /// starts before the call, so a hang waiting for the headers counts.
    package func open(_ request: DesktopHTTPRequest, transport: DesktopModelTransport) async throws -> DesktopHTTPStream {
        let limit = stallSeconds
        let sleep = self.sleep
        return try await withThrowingTaskGroup(of: DesktopHTTPStream?.self) { group in
            group.addTask { try await transport.stream(request) }
            group.addTask { try await sleep(limit); return nil }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            if let stream = first { return stream }
            throw DesktopStall(.beforeFirstEvent, waited: limit)
        }
    }

    /// The lines of `lines`, each passed on as it arrives, ending with `DesktopStall` when progress stops. `since` is the request's start.
    /// Ending the returned stream (the consumer stops or is cancelled) cancels the source, which cancels the HTTP task.
    package func watch(_ lines: AsyncThrowingStream<String, Error>, classifier: DesktopStallClassifier, since: Date) -> AsyncThrowingStream<String, Error> {
        let clock = self.clock, sleep = self.sleep, normal = stallSeconds, thinking = thinkingStallSeconds
        return AsyncThrowingStream { continuation in
            let state = StallState(last: since)
            let reader = Task {
                var classifier = classifier
                do {
                    for try await line in lines {
                        let progress = classifier.feed(line)
                        if progress { state.progress(at: clock(), thinking: classifier.thinkingOpen) }
                        continuation.yield(line)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            let watchdog = Task {
                while !Task.isCancelled {
                    let snapshot = state.snapshot()
                    let limit = snapshot.thinking ? thinking : normal
                    let quiet = clock().timeIntervalSince(snapshot.last)
                    if quiet >= limit {
                        continuation.finish(throwing: DesktopStall(snapshot.seen ? .midStream : .beforeFirstEvent, waited: limit))
                        reader.cancel()
                        return
                    }
                    do { try await sleep(limit - quiet) } catch { return }
                }
            }
            continuation.onTermination = { _ in reader.cancel(); watchdog.cancel() }
        }
    }
}

/// The time of the last progress event, shared by the reader and the watchdog.
private final class StallState: @unchecked Sendable {
    private let lock = NSLock()
    private var last: Date
    private var thinking = false
    private var seen = false

    init(last: Date) { self.last = last }

    func progress(at date: Date, thinking: Bool) {
        lock.lock(); defer { lock.unlock() }
        last = date
        self.thinking = thinking
        seen = true
    }

    func snapshot() -> (last: Date, thinking: Bool, seen: Bool) {
        lock.lock(); defer { lock.unlock() }
        return (last, thinking, seen)
    }
}

/// The DEBUG switch that reproduces a stall: `first` stops the lines before the first one, `after:<n>` after n lines. The connection stays open.
package enum DesktopStallSwitch: Equatable {
    case first
    case after(Int)

    package static let variable = "IRONPET_DESKTOP_STALL"

    package init?(_ value: String?) {
        guard let value = value?.trimmingCharacters(in: .whitespaces).lowercased(), !value.isEmpty else { return nil }
        if value == "first" { self = .first; return }
        if value.hasPrefix("after:"), let count = Int(value.dropFirst(6)), count >= 0 { self = .after(count); return }
        return nil
    }

    /// How many lines pass before the lines stop.
    package var lines: Int {
        switch self {
        case .first: return 0
        case .after(let count): return count
        }
    }
}
