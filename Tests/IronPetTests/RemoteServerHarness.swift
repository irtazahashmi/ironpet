import CryptoKit
import Darwin
import Security
import XCTest
@testable import IronPet
@testable import IronPetKit
@testable import IronPetCore
@testable import IronPetMacServer
@testable import IronPetRemoteNetwork
@testable import IronPetServer

final class RemoteTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.lock(); defer { lock.unlock() }; return current }
    func advance(_ seconds: TimeInterval) { lock.lock(); current = current.addingTimeInterval(seconds); lock.unlock() }
}

struct RemoteReply {
    var status: Int
    var data: Data
    var headers: [String: String]
    var json: [String: Any] { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:] }
}

/// Accepts a server only when the SHA-256 of its leaf certificate (DER) is `fingerprint`, the way the phone treats the `f` of the QR code.
/// Host name, dates and the chain are not checked, so a self-signed certificate passes with the right hash and nothing passes with another.
final class PinningDelegate: NSObject, URLSessionDelegate {
    let fingerprint: String
    init(fingerprint: String) { self.fingerprint = fingerprint }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = challenge.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first,
              RemoteHash.hex(SecCertificateCopyData(leaf) as Data) == fingerprint else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

/// The Mac's network as a test sees it, changeable while the controller runs: the interfaces, the answer of `tailscale status`, the
/// addresses the machine "has" for a listener, and the trigger that stands for a wake or a network change.
final class RemoteNetworkFakes: @unchecked Sendable {
    private let lock = NSLock()
    private var _interfaces: [InterfaceAddress]
    private var _tailscale: TailscaleStatus?
    private var _owned: Set<String> = []
    private var _reads = 0
    @MainActor var onChange: (@MainActor () -> Void)?

    init(interfaces: [InterfaceAddress] = [], tailscale: TailscaleStatus? = nil) {
        _interfaces = interfaces
        _tailscale = tailscale
    }

    var interfaces: [InterfaceAddress] {
        get { lock.lock(); defer { lock.unlock() }; return _interfaces }
        set { lock.lock(); _interfaces = newValue; lock.unlock() }
    }
    var tailscale: TailscaleStatus? {
        get { lock.lock(); defer { lock.unlock() }; return _tailscale }
        set { lock.lock(); _tailscale = newValue; lock.unlock() }
    }
    /// The addresses a listener may bind. The real transport asks the interfaces, which a test cannot change.
    var owned: Set<String> {
        get { lock.lock(); defer { lock.unlock() }; return _owned }
        set { lock.lock(); _owned = newValue; lock.unlock() }
    }
    /// How many times the controller ran `tailscale status`.
    var reads: Int { lock.lock(); defer { lock.unlock() }; return _reads }

    func readTailscale() async -> TailscaleStatus? {
        lock.lock(); _reads += 1; lock.unlock()
        return tailscale
    }

    /// A wake or a path change.
    @MainActor func fire() { onChange?() }

    /// The Mac transport, except that an address of `owned` counts as the Mac's own and the secure listener binds on ::1 instead: the plain
    /// listener keeps 127.0.0.1, and both take the same port. A test reaches the secure one at `[::1]` with the pinned client.
    var transport: RemoteTransport {
        let real = MacRemoteTransport.transport
        return RemoteTransport(eventLoopGroup: real.eventLoopGroup, hasAddress: { [self] in owned.contains($0) }, bind: real.bind,
                               makeTLS: { material in
            let tls = try real.makeTLS!(material)
            return RemoteTLS(bind: { _, port, initializer in tls.bind("::1", port, initializer) }, close: tls.close, handle: tls.handle)
        })
    }
}

extension RemoteNetworkFakes: NetworkWatching {
    @MainActor func start(onChange: @escaping @MainActor () -> Void) { self.onChange = onChange }
}

/// A network watcher that never fires, for tests that do not look at the network.
@MainActor final class InertNetwork: NetworkWatching {
    func start(onChange: @escaping @MainActor () -> Void) {}
}

/// The remote API over in-memory stores on an ephemeral port, with a fake clock and a real Announcer, so a test pairs the way a phone does.
@MainActor
final class RemoteServerHarness {
    let clock = RemoteTestClock()
    let events: APIEventBus
    let bubbles = BubbleStore()
    let api: IronPetAPI
    let controller: RemoteController
    let database: Database
    let session: URLSession

    /// `interfaces` is what the controller sees as the Mac's addresses. Empty by default, so a controller test binds loopback only.
    init(eventCapacity: Int = 500, interfaces: [InterfaceAddress] = [], sessions: SessionStore? = nil, signals: SignalStore? = nil,
         chat: ChatSession? = nil, petAssets: PetAssets? = nil, uploads: URL? = nil, automations: [Automation] = [],
         meeting: MeetingRecorder? = nil, meetingLibrary: MeetingLibrary? = nil, config: ConfigStore? = nil, usage: UsageStore? = nil, notifications: NotificationStore? = nil, agents: AgentRegistry? = nil,
         configureAutomations: ((AutomationService) -> Void)? = nil, fakes: RemoteNetworkFakes? = nil,
         timing: RemoteController.Timing = RemoteController.Timing()) {
        events = APIEventBus(capacity: eventCapacity)
        database = APITestSupport.memoryDatabase()
        api = APITestSupport.makeAPI(events: events, database: database, automations: automations, signals: signals, bubbles: bubbles, notifications: notifications, sessions: sessions, chat: chat,
                                     meeting: meeting, meetingLibrary: meetingLibrary, config: config, petAssets: petAssets, usage: usage, agents: agents,
                                     configureAutomations: configureAutomations)
        api.attach(sync: database)
        let clock = clock
        controller = RemoteController(api: api, settings: api.settings, database: database, bubbles: bubbles, activity: nil,
                                      storage: MemoryKeyStorage(), now: { clock.now },
                                      interfaces: fakes.map { f in { f.interfaces } } ?? { interfaces }, tailscale: fakes.map { f in { await f.readTailscale() } } ?? { nil },
                                      uploads: uploads.map { RemoteUploads(directory: $0) }, transport: fakes?.transport ?? MacRemoteTransport.transport,
                                      network: fakes ?? InertNetwork(), timing: timing)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 10
        session = URLSession(configuration: configuration)
    }

    var service: RemoteService { controller.service }
    var port: Int { controller.server!.port ?? 0 }

    func start() async throws { try await controller.server!.start(port: 0) }
    func stop() async { await controller.server!.stop() }

    /// Loopback plain HTTP and HTTPS on `address`, on one free port.
    func startSecure(_ address: String) async throws { try await controller.server!.start(port: 0, secureAddress: address) }

    /// The test Mac as the controller sees it: one address, 127.0.0.1, which gets the HTTPS listener alone. Sandboxes and VMs often cannot
    /// connect to the machine's own LAN address, so the TLS tests use the loopback address and a test of the bind checks the real one.
    static let loopbackInterface = InterfaceAddress(name: "lo0", ip: "127.0.0.1")

    /// An address of this Mac that is not loopback. Nil on a machine with no network.
    static func localAddress() -> InterfaceAddress? {
        let all = RemoteNetwork.interfaces()
        return all.first { $0.name.hasPrefix("en") } ?? all.first
    }

    /// When set, `request` goes over HTTPS to 127.0.0.1 and accepts only this certificate hash.
    var pinned: String?

    /// A request over HTTPS that accepts only the certificate with `fingerprint`.
    func secureRequest(_ method: String, address: String, port: Int, _ path: String, fingerprint: String, token: String? = nil,
                       body: [String: Any]? = nil, headers: [String: String] = [:]) async throws -> RemoteReply {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 10
        let pinned = URLSession(configuration: configuration, delegate: PinningDelegate(fingerprint: fingerprint), delegateQueue: nil)
        defer { pinned.invalidateAndCancel() }
        var request = URLRequest(url: URL(string: "https://\(address):\(port)\(path)")!)
        request.httpMethod = method
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await pinned.data(for: request)
        let http = response as! HTTPURLResponse
        var fields: [String: String] = [:]
        for (key, value) in http.allHeaderFields { fields["\(key)".lowercased()] = "\(value)" }
        return RemoteReply(status: http.statusCode, data: data, headers: fields)
    }

    func request(_ method: String, _ path: String, token: String? = nil, body: [String: Any]? = nil, headers: [String: String] = [:]) async throws -> RemoteReply {
        if let pinned {
            return try await secureRequest(method, address: "127.0.0.1", port: port, path, fingerprint: pinned, token: token, body: body, headers: headers)
        }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = method
        // A 304 must reach the caller as it is, not as the cached 200 a URL cache would substitute.
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        let http = response as! HTTPURLResponse
        var fields: [String: String] = [:]
        for (key, value) in http.allHeaderFields { fields["\(key)".lowercased()] = "\(value)" }
        return RemoteReply(status: http.statusCode, data: data, headers: fields)
    }

    struct Paired {
        var token: String
        var deviceID: String
        var response: RemoteReply
        var code: String
        /// The poll that handed out the token, with the Mac's `node_id` and `name`.
        var poll: RemoteReply
    }

    /// Runs the whole pairing: a code, `POST /v1/pair`, the bubble's Allow for a Mac, and the poll that hands out the token.
    /// `extra` goes into the pairing request too, such as the device's `node_id`.
    func pairDevice(name: String = "Test phone", extra: [String: Any] = [:], headers: [String: String] = [:]) async throws -> Paired {
        let code = service.newPairingCode().code
        let reply = try await request("POST", "/v1/pair", body: ["code": code, "device_name": name].merging(extra) { a, _ in a }, headers: headers)
        XCTAssertEqual(reply.status, 202)
        let id = reply.json["pairing_id"] as! String, secret = reply.json["secret"] as! String
        // A phone or a desktop app is in as soon as the code is valid. Only a Mac waits for Allow.
        if (extra["device_kind"] as? String) == "mac" { try pressBubble(id, "Allow") }
        let poll = try await request("GET", "/v1/pair/\(id)", headers: ["X-Pairing-Secret": secret])
        XCTAssertEqual(poll.json["status"] as? String, "allowed", String(decoding: poll.data, as: UTF8.self) + " \(poll.status)")
        return Paired(token: poll.json["token"] as! String, deviceID: poll.json["device_id"] as! String, response: reply, code: code, poll: poll)
    }

    /// A watch, which pairs through its phone: its row is written straight to the store with a token of its own. Returns that token. A watch
    /// holds no full control, so it is the device a test uses to prove a refusal.
    func addWatch(name: String = "Watch") throws -> String { try addWatchDevice(name: name).token }

    func addWatchDevice(name: String = "Watch") throws -> (token: String, id: String) {
        let token = "watch-token-" + UUID().uuidString, id = UUID().uuidString
        try service.store.add(RemoteDevice(id: id, name: name, created: Date(), kind: .watch), tokenHash: RemoteHash.hex(token))
        return (token, id)
    }

    /// What a phone does to pair without a code: commits to a nonce, takes the Mac's nonce and reveals its own. The Allow bubble shows after
    /// that. Returns the pairing id and secret to poll with.
    func askToPair(name: String = "Test phone") async throws -> (id: String, secret: String) {
        let nonce = PairingComparison.nonce()
        let ask = try await request("POST", "/v1/pair/ask", body: ["device_name": name, "nonce_commit": PairingComparison.commit(nonce)])
        XCTAssertEqual(ask.status, 202)
        let id = ask.json["pairing_id"] as! String, secret = ask.json["secret"] as! String
        let reveal = try await request("POST", "/v1/pair/\(id)/reveal", body: ["nonce": nonce], headers: ["X-Pairing-Secret": secret])
        XCTAssertEqual(reveal.status, 200)
        return (id, secret)
    }

    func pressBubble(_ pairingID: String, _ title: String) throws {
        let bubble = try XCTUnwrap(api.bubbles.list().first { $0.id == Announcer.remotePairingID(pairingID) }, "no pairing bubble")
        let action = try XCTUnwrap(bubble.actions.first { $0.title == title })
        try api.bubbles.press(PressBubbleRequest(bubble: bubble.id, action: action.id))
    }

    /// A TCP port nothing listens on, for the settings-driven start.
    static func freePort() -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        return Int(UInt16(bigEndian: address.sin_port))
    }
}
