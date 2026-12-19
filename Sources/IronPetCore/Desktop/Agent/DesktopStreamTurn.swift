import Foundation

/// What a provider's stream reader gives the shared turn loop.
package protocol DesktopStreamReading {
    /// The calls whose arguments are complete after this line.
    mutating func read(_ line: String) throws -> [DesktopToolCall]
    /// The calls still open when the stream ends.
    mutating func finishStream() -> [DesktopToolCall]
    var text: String { get }
    var stopReason: String { get }
    var usage: DesktopUsage { get }
    var firstToken: TimeInterval? { get }
    var opaqueItems: [String] { get }
}

extension AnthropicStream: DesktopStreamReading {
    package mutating func read(_ line: String) throws -> [DesktopToolCall] {
        try feed(line).map { event in
            switch event { case .toolCall(let call): return call }
        }
    }
    package mutating func finishStream() -> [DesktopToolCall] { [] }
    package var opaqueItems: [String] { [] }
}

extension OpenAIResponsesStream: DesktopStreamReading {
    package mutating func read(_ line: String) throws -> [DesktopToolCall] { try feed(line) }
    package mutating func finishStream() -> [DesktopToolCall] { finish() }
    package var opaqueItems: [String] { opaque }
}

extension DesktopUsage {
    /// The sum of two requests' counts. A field only one of them reported stays as that one reported it.
    package func adding(_ other: DesktopUsage) -> DesktopUsage {
        func sum(_ a: Int?, _ b: Int?) -> Int? { a == nil && b == nil ? nil : (a ?? 0) + (b ?? 0) }
        return DesktopUsage(input: sum(input, other.input), output: sum(output, other.output),
                            cacheRead: sum(cacheRead, other.cacheRead), cacheWrite: sum(cacheWrite, other.cacheWrite))
    }
}

/// Runs one model turn for a provider: the request, the stall guard and the one retry. A stall before any call of the attempt ran
/// discards the attempt and sends the identical body again. After a call ran, the turn keeps what completed and does not retry,
/// because a retry would run those actions twice.
package struct DesktopStreamTurn: Sendable {
    package var name: String
    package var providerID: String
    package var model: String
    package var transport: DesktopModelTransport
    package var reporter: DesktopUsageReporter?
    package var stall: DesktopStallGuard
    package var classifier: DesktopStallClassifier
    package var errorMessage: @Sendable (String) -> String?
    /// The request carries an effort change (part BA). A 400 to it is flagged, so the loop turns `set_effort` off for the task.
    package var effortUpdateSent = false

    package func run<Reader: DesktopStreamReading>(_ request: DesktopHTTPRequest, reader makeReader: (Date) -> Reader,
                                                   run: @escaping @Sendable (DesktopToolCall) async -> DesktopToolResult) async throws -> DesktopTurn {
        var attempts: [DesktopAttempt] = []
        var earlier: TimeInterval = 0
        while true {
            let start = Date()
            var reader = makeReader(start)
            var calls: [DesktopToolCall] = []
            var firstCall: TimeInterval?
            var firstByte: TimeInterval?
            var held: [DesktopToolCall] = []
            var ran = 0
            var headers: TimeInterval = 0
            func execute(_ finished: [DesktopToolCall]) async {
                for call in finished {
                    if firstCall == nil { firstCall = Date().timeIntervalSince(start) }
                    calls.append(call)
                    if !held.isEmpty || DesktopAgentTools.afterStream.contains(call.name) { held.append(call) } else { ran += 1; _ = await run(call) }
                }
            }
            func finishedTurn(stopReason: String, attempt: DesktopAttempt) async -> DesktopTurn {
                var all = attempts
                all.append(attempt)
                for call in held { _ = await run(call) }
                let usages = all.compactMap(\.usage)
                let usage = usages.isEmpty ? nil : usages.dropFirst().reduce(usages[0]) { $0.adding($1) }
                let costs = all.compactMap(\.cost)
                var turn = DesktopTurn(text: reader.text, calls: calls, stopReason: stopReason, headers: headers, firstCall: firstCall,
                                       total: earlier + Date().timeIntervalSince(start), usage: usage,
                                       cost: costs.isEmpty ? nil : costs.reduce(0, +), firstToken: reader.firstToken)
                turn.firstByte = firstByte
                turn.streamTime = firstByte.map { Date().timeIntervalSince(start) - $0 }
                turn.attempts = all
                return turn.withOpaque(reader.opaqueItems)
            }
            func report() -> DesktopAttempt {
                let usage = reader.usage
                reporter?.report(provider: providerID, model: model, duration: Date().timeIntervalSince(start), usage: usage)
                return DesktopAttempt(waited: Date().timeIntervalSince(start), usage: usage.isEmpty ? nil : usage,
                                      cost: reporter?.cost(provider: providerID, model: model, usage: usage), ran: ran)
            }
            do {
                let answer = try await stall.open(request, transport: transport)
                headers = Date().timeIntervalSince(start)
                guard answer.status == 200 else {
                    var text = ""
                    do { for try await line in answer.lines { text += line; if text.count > 2_000 { break } } } catch {}
                    var refusal = DesktopProviderError("\(name) HTTP \(answer.status): \(errorMessage(text) ?? String(text.prefix(300)))")
                    refusal.rejectedEffortUpdate = answer.status == 400 && effortUpdateSent
                    throw refusal
                }
                for try await line in stall.watch(answer.lines, classifier: classifier, since: start) {
                    try Task.checkCancellation()
                    if firstByte == nil { firstByte = Date().timeIntervalSince(start) }
                    await execute(try reader.read(line))
                }
                try Task.checkCancellation()
                await execute(reader.finishStream())
                return await finishedTurn(stopReason: reader.stopReason, attempt: report())
            } catch let found as DesktopStall {
                if Task.isCancelled { throw CancellationError() }
                // A stall that sent no usage adds nothing: nothing is known about its billing.
                var attempt = reader.usage.isEmpty ? DesktopAttempt(waited: Date().timeIntervalSince(start), ran: ran) : report()
                attempt.stalled = found
                attempt.ran = ran
                if ran > 0 { return await finishedTurn(stopReason: "stalled", attempt: attempt) }
                attempts.append(attempt)
                earlier += attempt.waited
                if attempts.count >= 2 { throw DesktopProviderError.stalled(attempts: attempts) }
            } catch {
                // A stopped, dropped or failed stream is paid for up to what the provider had reported.
                if !(error is DesktopStall) { _ = report() }
                throw error
            }
        }
    }
}
