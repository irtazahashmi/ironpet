import Foundation

/// The frames of the tool channel, `GET /v1/phone-tools`. The phone opens the WebSocket to the Mac, and the Mac then asks over it.
/// Every frame is one JSON object in a text message. A request carries the Mac's `id`, and the phone's answer repeats it.
///
/// - Mac to phone: `tools.list`, `tools.call` (`name`, `arguments`), and `tools.cancel` for a call the Mac stopped waiting for.
/// - Phone to Mac: `tools.list.result` (`tools`), `tools.call.result` (`result`, the MCP shape `{content, isError}`), and `error` (`code`, `message`).
public enum PhoneToolWire {
    public static let list = "tools.list"
    public static let call = "tools.call"
    public static let cancel = "tools.cancel"
    public static let listResult = "tools.list.result"
    public static let callResult = "tools.call.result"
    public static let error = "error"

    /// A frame carries at most this many bytes of tool text. The Mac's socket refuses a frame over 16 KiB, so a longer answer is cut.
    public static let maximumTextBytes = 12_000

    public static func encode(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    public static func decode(_ text: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }
}

/// Answers the Mac's requests with the phone's own tools. The tools run exactly as for the phone's agent, behind the same iOS
/// permission prompts, so a refusal comes back as the tool's answer. A call for a tool the phone does not have is an error.
public final class PhoneToolHost: Sendable {
    private let tools: @Sendable () async -> [any AgentTool]

    /// `tools` is read at each request, so a tool that appears or goes away shows at the next list.
    public init(tools: @escaping @Sendable () async -> [any AgentTool]) { self.tools = tools }

    /// The tools as the Mac lists them: name, description and the JSON Schema of the arguments.
    public func listing() async -> [[String: Any]] {
        await tools().map { ["name": $0.name, "description": $0.detail, "inputSchema": $0.schema.mapValues(\.any)] }
    }

    /// The answer frame for a `tools.list` or `tools.call` frame. Nil for a frame that needs no answer.
    public func answer(_ frame: [String: Any]) async -> String? {
        guard let kind = frame["kind"] as? String, let id = frame["id"] as? String else { return nil }
        switch kind {
        case PhoneToolWire.list:
            return PhoneToolWire.encode(["kind": PhoneToolWire.listResult, "id": id, "tools": await listing()])
        case PhoneToolWire.call:
            guard let name = frame["name"] as? String, let tool = await tools().first(where: { $0.name == name }) else {
                return Self.failure(id, "unknown_tool", "this phone has no tool named \((frame["name"] as? String) ?? "")")
            }
            let arguments = frame["arguments"] as? [String: Any] ?? [:]
            let result: [String: Any]
            do {
                result = Self.result(try await tool.run(arguments), isError: false)
            } catch is CancellationError {
                return nil
            } catch {
                result = Self.result(error.localizedDescription, isError: true)
            }
            return PhoneToolWire.encode(["kind": PhoneToolWire.callResult, "id": id, "result": result])
        default:
            return nil
        }
    }

    static func failure(_ id: String, _ code: String, _ message: String) -> String {
        PhoneToolWire.encode(["kind": PhoneToolWire.error, "id": id, "code": code, "message": message])
    }

    static func result(_ text: String, isError: Bool) -> [String: Any] {
        ["content": [["type": "text", "text": cut(text)]], "isError": isError]
    }

    /// The bytes `character` takes inside a JSON string: quotes, backslashes and newlines grow to two, other control characters to six.
    private static func encodedSize(_ character: Character) -> Int {
        character.unicodeScalars.reduce(0) { total, scalar in
            switch scalar.value {
            case 0x22, 0x5C, 0x0A, 0x0D, 0x09, 0x08, 0x0C: return total + 2
            case ..<0x20: return total + 6
            default: return total + String(scalar).utf8.count
            }
        }
    }

    /// `text` up to `maximumTextBytes` of its JSON-encoded form, cut at a character boundary and marked. Counting the encoded form keeps
    /// text full of quotes or newlines inside the Mac's 16 KiB frame limit, which closes the channel when a frame is longer.
    static func cut(_ text: String) -> String {
        guard text.reduce(0, { $0 + encodedSize($1) }) > PhoneToolWire.maximumTextBytes else { return text }
        var kept = ""
        var bytes = 0
        for character in text {
            let size = encodedSize(character)
            if bytes + size > PhoneToolWire.maximumTextBytes { break }
            kept.append(character)
            bytes += size
        }
        return kept + "\n[cut after \(bytes) bytes]"
    }
}

/// The tool channel's socket as the phone code sees it. A test replaces it with a fake.
public protocol ToolChannelTransport: AnyObject, Sendable {
    func send(_ text: String) async throws
    /// What the Mac sends, until the socket closes. The stream throws when the socket fails.
    func incoming() -> AsyncThrowingStream<String, Error>
    func close()
}

/// One open channel to a Mac. `serve` reads the Mac's requests and answers each on its own task, so a slow tool does not hold up the
/// next request. It returns when the socket closes, and closing the channel cancels the calls still running.
public final class PhoneToolChannel: @unchecked Sendable {
    private let transport: any ToolChannelTransport
    private let host: PhoneToolHost
    private let lock = NSLock()
    private var running: [String: Task<Void, Never>] = [:]
    private var closed = false

    public init(transport: any ToolChannelTransport, host: PhoneToolHost) {
        self.transport = transport
        self.host = host
    }

    public func serve() async {
        do {
            for try await text in transport.incoming() {
                guard let frame = PhoneToolWire.decode(text), let kind = frame["kind"] as? String else { continue }
                if kind == PhoneToolWire.cancel {
                    if let id = frame["id"] as? String { finish(id)?.cancel() }
                    continue
                }
                guard let id = frame["id"] as? String else { continue }
                start(id) { [self] in
                    guard let reply = await host.answer(frame), !Task.isCancelled else { return }
                    try? await transport.send(reply)
                }
            }
        } catch {}
        close()
    }

    public func close() {
        lock.lock()
        closed = true
        let tasks = Array(running.values)
        running = [:]
        lock.unlock()
        tasks.forEach { $0.cancel() }
        transport.close()
    }

    private func start(_ id: String, _ body: @escaping @Sendable () async -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        running[id] = Task { [weak self] in
            await body()
            _ = self?.finish(id)
        }
    }

    private func finish(_ id: String) -> Task<Void, Never>? {
        lock.lock()
        defer { lock.unlock() }
        return running.removeValue(forKey: id)
    }
}

/// Keeps one tool channel open to each paired Mac while the app is in front. `start` opens them, `stop` closes them and ends the
/// retries, so a Mac can reach the phone's tools only between the two. A channel that fails opens again after a short wait.
@MainActor
public final class PhoneToolLinks {
    private let host: PhoneToolHost
    private let open: @Sendable (PairedDevice) -> any ToolChannelTransport
    private let delays: [Double]
    private var devices: [PairedDevice] = []
    private var active = false
    private var links: [String: Link] = [:]

    private final class Link {
        let device: PairedDevice
        var task: Task<Void, Never>?
        var channel: PhoneToolChannel?
        init(device: PairedDevice) { self.device = device }
    }

    /// `delays` are the seconds to wait before each next try, the last one repeating.
    public init(host: PhoneToolHost, delays: [Double] = [1, 2, 5, 15, 30], open: @escaping @Sendable (PairedDevice) -> any ToolChannelTransport) {
        self.host = host
        self.open = open
        self.delays = delays.isEmpty ? [1] : delays
    }

    /// The Macs the phone is paired with now. A Mac that was removed or got a new token loses its channel.
    public func follow(_ devices: [PairedDevice]) {
        self.devices = devices
        for (id, link) in links where !devices.contains(link.device) { drop(id, link) }
        if active { reconcile() }
    }

    public func start() {
        active = true
        reconcile()
    }

    public func stop() {
        active = false
        for (id, link) in links { drop(id, link) }
    }

    /// The device ids that have a channel open or opening.
    public var openDeviceIDs: [String] { links.keys.sorted() }

    private func reconcile() {
        for device in devices where links[device.deviceID] == nil {
            let link = Link(device: device)
            links[device.deviceID] = link
            link.task = Task { [weak self, weak link] in await self?.run(link) }
        }
    }

    private func drop(_ id: String, _ link: Link) {
        links[id] = nil
        link.task?.cancel()
        link.channel?.close()
    }

    private func run(_ link: Link?) async {
        var failures = 0
        while let link, !Task.isCancelled {
            let channel = PhoneToolChannel(transport: open(link.device), host: host)
            link.channel = channel
            let started = ContinuousClock.now
            await channel.serve()
            link.channel = nil
            if Task.isCancelled { return }
            // A channel that stayed up a while starts the waits over.
            failures = ContinuousClock.now - started > .seconds(30) ? 0 : failures + 1
            let wait = delays[max(0, min(failures, delays.count) - 1)]
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        }
    }
}

// URLSessionWebSocketTask does not exist on Linux, so the socket and the client call that opens it are Darwin-only.
#if canImport(Darwin)
/// `GET /v1/phone-tools` as a WebSocket over the client's own session, so the certificate pin applies.
public final class URLSessionToolChannel: ToolChannelTransport, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    init(client: IronPetClient) {
        var request = client.request("GET", APIPath.phoneTools)
        if var parts = request.url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) }) {
            parts.scheme = parts.scheme?.lowercased() == "https" ? "wss" : "ws"
            request.url = parts.url
        }
        task = client.session.webSocketTask(with: request)
        task.resume()
    }

    public func send(_ text: String) async throws { try await task.send(.string(text)) }

    public func incoming() -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let reader = Task {
                do {
                    while true {
                        if case .string(let text) = try await task.receive() { continuation.yield(text) }
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in reader.cancel() }
        }
    }

    public func close() { task.cancel(with: .goingAway, reason: nil) }
}

extension IronPetClient {
    /// Opens the tool channel to this Mac. It connects at once and fails on first use when the Mac refuses.
    public func openToolChannel() -> any ToolChannelTransport { URLSessionToolChannel(client: self) }
}
#endif
