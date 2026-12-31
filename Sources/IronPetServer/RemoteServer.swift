#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import HTTPTypes
import IronPetCore
import class IronPetKit.IronPetClient
import protocol IronPetKit.SecretStore
import struct IronPetKit.PeerTokenOffer
import enum IronPetKit.ISO8601Formats
import enum IronPetKit.MeetingTrack
import struct IronPetKit.SpeakerTimeline
import enum IronPetKit.SyncStream
import enum IronPetKit.TerminalWire
import enum IronPetKit.WireJSON
import enum IronPetKit.VoiceWire
import NIOCore
import NIOFoundationCompat

/// Every request passes here first. It limits and checks the token, runs the route, makes errors one JSON shape, adds `Cache-Control:
/// no-store` and writes one access log row. The row has the method, the route template (`/v1/tasks/:id`), the status, the size and the
/// time. It never has the path, the query, a header or a body, so no token or code can reach it.
struct RemoteGate: RouterMiddleware {
    let service: RemoteService

    /// The two routes a device without a token may call.
    private static let open: Set<String> = ["/v1/pair", "/v1/pair/ask", "/v1/pair/:id", "/v1/pair/:id/reveal"]

    func handle(_ request: Request, context: RemoteContext, next: (Request, RemoteContext) async throws -> Response) async throws -> Response {
        let started = ContinuousClock.now
        var context = context
        var response: Response
        do {
            response = try await dispatch(request, &context, next)
        } catch {
            response = RemoteServer.errorResponse(error)
        }
        // Asset routes set their own cache rule: the files hold no personal data and a hash names them for good.
        if response.headers[.cacheControl] == nil { response.headers[.cacheControl] = "no-store" }
        let elapsed = ContinuousClock.now - started
        let ms = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
        service.log(RemoteAccessRow(at: service.currentTime, deviceID: context.device?.id, method: request.method.rawValue,
                                    route: Self.template(context.endpointPath) ?? "-", status: Int(response.status.code),
                                    bytes: response.body.contentLength ?? 0, durationMs: ms))
        return response
    }

    /// The router writes a parameter `:id`, as the log and the open-route list do.
    static func template(_ path: String?) -> String? { path }

    private func dispatch(_ request: Request, _ context: inout RemoteContext, _ next: (Request, RemoteContext) async throws -> Response) async throws -> Response {
        // Headers over 64 KiB are refused before anything reads them.
        let headerBytes = request.headers.reduce(0) { $0 + $1.name.rawName.utf8.count + $1.value.utf8.count + 4 }
        if headerBytes > RemoteServer.maxHeaders {
            return RemoteServer.error(431, "headers_too_large", "request headers are too large")
        }
        // Only the upload routes take a body past 1 MiB.
        let limit = RemoteServer.largeBodyRoutes.contains(Self.template(context.endpointPath) ?? "") ? RemoteUploads.maxBytes : RemoteServer.maxBody
        if let length = request.headers[.contentLength].flatMap(Int.init), length > limit {
            return RemoteServer.error(413, "too_large", "request body is larger than \(limit) bytes")
        }
        if let path = Self.template(context.endpointPath), Self.open.contains(path) {
            return try await next(request, context)
        }
        switch service.authenticate(authorization: request.headers[.authorization], origin: request.headers[.xForwardedFor]) {
        case .device(let device):
            context.device = device
            // `desktopOnly()` names the device and this computer in its message.
            let caller = RemoteDesktopHost.Caller(device: device.name, server: service.hostName())
            return try await RemoteDesktopHost.$caller.withValue(caller) { try await next(request, context) }
        case .unauthorized:
            return RemoteServer.error(401, "unauthorized", "unauthorized")
        case .limited(let seconds):
            return RemoteServer.limited(seconds)
        case .unavailable:
            return RemoteServer.error(503, "unavailable", "the paired devices could not be read; try again")
        }
    }
}

extension HTTPField.Name {
    static let xForwardedFor = HTTPField.Name("X-Forwarded-For")!
    static let pairingSecret = HTTPField.Name("X-Pairing-Secret")!
    static let ironpetNode = HTTPField.Name(IronPetClient.nodeHeader)!
    static let audioTotal = HTTPField.Name(IronPetClient.audioTotalHeader)!
}

/// The remote API: one SwiftNIO listener per socket, serving REST and the event socket on one port. It trusts nothing about the connection. Every route but
/// pairing needs a device token, and every route calls `IronPetAPI` like any other client.
///
/// Two listeners share the port number. One is plain HTTP on 127.0.0.1, for tests and for a front such as `tailscale serve`. The other is
/// HTTPS on the one network address the user chose, with the self-signed certificate of `RemoteIdentity`. Both run on Network.framework
/// (SwiftNIO on `NIOTSEventLoopGroup`), whose TLS the HTTPS one uses, so the app bundles no TLS library. Nothing binds 0.0.0.0.
@MainActor
package final class RemoteServer {
    package nonisolated static let maxBody = 1 << 20
    nonisolated static let maxHeaders = 64 << 10
    nonisolated static let uploadRoute = "/v1/uploads"
    nonisolated static let backgroundRoute = "/v1/settings/background"
    nonisolated static let petSheetRoute = "/v1/settings/pets"
    /// The routes that take a body past 1 MiB.
    nonisolated static let meetingUploadRoute = "/v1/meeting-uploads/:id"
    nonisolated static let meetingChunkRoute = "/v1/meeting-recordings/:id/chunks/:index"
    nonisolated static let desktopAgentStartRoute = "/v1/desktop-agent/start"
    nonisolated static let largeBodyRoutes: Set<String> = [uploadRoute, backgroundRoute, petSheetRoute, meetingUploadRoute, meetingChunkRoute, desktopAgentStartRoute]
    /// The longest message the event socket reads from a device.
    nonisolated static let maxSocketMessage = 16 << 10

    package let service: RemoteService
    let api: IronPetAPI
    /// Answers `session.hello` on the event socket. Nothing else of the method table is reachable through a socket.
    private let rpc: RPCDispatcher
    private let uploads: RemoteUploads
    /// The tool channels paired devices hold open, phones and desktop apps. This server's agents list and call a device's tools through it.
    package let toolChannels: DeviceToolChannels
    /// The messages phones sent over the event socket, so a resend creates nothing.
    private let sends = RemoteSendLedger()
    /// How often one message's `chat.item` event may reach a socket.
    package var itemInterval: Duration = .milliseconds(100)
    /// Where the desktop app's secrets go (the voice key, the Composio key). Nil when the host has no store, and the routes say so.
    package var secrets: (any SecretStore)?
    /// Reads the server's own folder permissions for `GET /v1/settings/permissions`. `IronPetHost` sets the real one on macOS. Until then the list is empty.
    package var permissionProbe: any ServerPermissionProbe = UnsupportedServerPermissionProbe()
    /// The skills the desktop app's Settings → General → Skills group installs for the agents on this computer. `IronPetHost` sets its own home.
    package var skills = SkillManager(home: RemoteSkills.home())
    /// The one-time move of the Swift Mac app's saved keys. Set by the Mac host only. Nil answers `404`.
    package var keyImporter: (any KeyImporting)?
    /// Wispr Flow's local history, set by the Mac host only. Nil, or a feed that is not available, answers an empty list.
    package var wisprFeed: (any WisprFeed)?
    /// The reply draft engine, set by the Mac host only. Nil answers `503`.
    package var replyDraft: (any ReplyDraftRemote)?
    /// The reply draft engine for a window another computer read (`POST /v1/reply-draft/compose`). Every host sets it. Nil answers `503`.
    package var replyComposer: (any ReplyComposing)?
    /// A host that keeps the certificate in files for a front to read writes them again here after a rotation.
    package var identityRotated: (() -> Void)?
    /// The Composio account the desktop app's Connections tab shows. Nil answers `503`.
    package var composio: ComposioAPI?
    /// Makes the listener of one Composio browser sign-in. Set by a host that signs in itself, as the Windows and Linux host does.
    package var composioRedirect: (@Sendable () -> any ComposioRedirectListener)?
    /// The direct and custom connections the desktop app's Connect apps page manages. Nil answers `503`.
    package var connections: ConnectionsAPI?
    private let signIns = RemoteSignIns()
    /// The relayed browser sign-ins of the desktop apps on other computers. The timeout is 300 s, and a test sets a shorter one.
    package var redirects = RemoteRedirects()
    /// Starts "Review all now" on the inbox. Nil when the host has no reviewer, and the route answers `503`.
    package var reviewInbox: (@MainActor () -> Void)?
    private var listeners: [HTTPListener] = []
    /// The port the listeners are bound to, while they run.
    package private(set) var port: Int?
    /// The address the HTTPS listener is bound to, while it runs.
    package private(set) var secureAddress: String?
    /// Hash of the certificate the HTTPS listener presents. It differs from the identity's after a rotation, until the server restarts.
    package private(set) var servedFingerprint: String?
    /// Releases what holds the HTTPS listener's identity, once the listener stops.
    private var closeTLS: (() -> Void)?
    /// What the transport keeps alive for the HTTPS listener, while it runs.
    package private(set) var tlsHandle: AnyObject?
    private let transport: RemoteTransport
    /// Starts a terminal process for a terminal socket. The host has none and answers with nil. A Mac server sets it after the host
    /// is built, and a socket reads it when it opens.
    package var terminalSpawner: TerminalSpawner

    package init(api: IronPetAPI, service: RemoteService, transport: RemoteTransport, terminal: @escaping TerminalSpawner = { _, _, _, _ in nil }, uploads: RemoteUploads? = nil) {
        self.transport = transport
        self.terminalSpawner = terminal
        self.api = api
        self.rpc = RPCDispatcher(api: api)
        self.service = service
        self.uploads = uploads ?? RemoteUploads()
        self.toolChannels = DeviceToolChannels(macNode: { [service] in service.store.nodeID }, serverName: { [service] in service.hostName() })
        // A second channel of a device replaced its first: the access log says so.
        toolChannels.onTakeover = { [service] device in
            service.log(RemoteAccessRow(at: Date(), deviceID: device.id, method: "GET", route: "/v1/phone-tools", status: 409, bytes: 0, durationMs: 0))
        }
        // A revoked device, and a device whose switch went off, lose the commands they started here.
        service.onDeviceRemoved = { [shell, toolChannels] id in
            shell.stopAll(device: id)
            // Its tool channel closes at once, so a call waiting on it fails as result unknown.
            Task { @MainActor in toolChannels.close(deviceID: id) }
        }
        service.onControlRevoked = { [shell] id in shell.stopAll(device: id) }
    }

    package var isRunning: Bool { !listeners.isEmpty }

    /// The host (not the Mac app) sets this before `start`: a second loopback listener for the bundled TLS front, on the port after
    /// `port` (any free port when `port` is 0). The front reads no HTTP, so it adds no forwarding header. Instead, every connection
    /// on this listener counts as forwarded, and a phone that paired through the front is never the local desktop app.
    package var serveFront = false
    /// The port of that listener, nil when it is off or could not bind (then the front has no upstream and phones cannot pair).
    /// `frontFailure` says why it could not bind.
    package private(set) var frontPort: Int?
    /// Why the front listener could not start: the port and the system error. Nil when it bound, is off, or the server is stopped.
    package private(set) var frontFailure: String?

    /// Starts listening on `port` (0 picks a free one, for tests), on 127.0.0.1 and, when `secureAddress` is set, on that address with TLS.
    /// With 127.0.0.1 itself as the secure address, only the HTTPS listener runs there, since two listeners cannot share the address.
    /// Throws when the port or the address is not available. Nothing keeps running after a throw.
    ///
    /// The HTTPS listener binds first, so a port of 0 is picked by it and the loopback listener takes the same number.
    package func start(port requested: Int, secureAddress address: String? = nil) async throws {
        guard listeners.isEmpty else { return }
        precondition(address != "0.0.0.0", "the remote API never listens on every interface")
        var started: [HTTPListener] = []
        var bound = requested
        var fingerprint: String?
        var tls: RemoteTLS?
        let router = makeRouter()
        do {
            if let address {
                // Network.framework would wait for a missing address instead of failing, so it is checked against the interfaces first.
                guard let makeTLS = transport.makeTLS, address == "127.0.0.1" || transport.hasAddress(address) else {
                    throw RemoteServerError.unavailable
                }
                let material = service.identity.material
                let made = try makeTLS(material)
                tls = made
                fingerprint = RemoteHash.hex(material.der)
                let secure = try await listen(host: address, port: requested, router: router, bind: made.bind)
                started.append(secure)
                bound = secure.port ?? requested
            }
            if address != "127.0.0.1" {
                let local = try await listen(host: "127.0.0.1", port: bound, router: router, bind: transport.bind)
                started.append(local)
                bound = local.port ?? bound
            }
            // The next port does not exist after 65535, and NIO would not take it as a port number. The front then has no upstream.
            if serveFront, requested == 0 || bound < 65535 {
                let attempted = requested == 0 ? 0 : bound + 1
                do {
                    let front = try await listen(host: "127.0.0.1", port: attempted, router: router, bind: transport.bind, forwarded: true)
                    started.append(front)
                    frontPort = front.port
                    frontFailure = nil
                } catch {
                    let place = attempted == 0 ? "on any free port" : "on port \(attempted)"
                    let text = "the listener for the TLS front could not start \(place): \(String(describing: error))"
                    frontFailure = text
                    NSLog("ironpet: %@", text)
                }
            }
        } catch {
            for listener in started { await listener.stop() }
            tls?.close()
            throw error
        }
        port = bound
        secureAddress = address
        servedFingerprint = fingerprint
        closeTLS = tls?.close
        tlsHandle = tls?.handle
        listeners = started
    }

    /// Closes the listeners and every event socket. Tokens stay valid.
    package func stop() async {
        guard !listeners.isEmpty else { return }
        let running = listeners
        listeners = []
        port = nil
        frontPort = nil
        frontFailure = nil
        secureAddress = nil
        servedFingerprint = nil
        service.closeAllSockets()
        shell.stopAll()
        for listener in running { await listener.stop() }
        closeTLS?()
        closeTLS = nil
        tlsHandle = nil
    }

    package enum RemoteServerError: Error, LocalizedError {
        case stopped
        case unavailable
        package var errorDescription: String? {
            switch self {
            case .stopped: return "the remote API stopped before it was listening"
            case .unavailable: return "the address is not available on this machine"
            }
        }
    }

    /// How long a listener may take to bind. Network.framework does not fail on an address the Mac does not have: it waits for it to appear.
    package nonisolated static let bindTimeout: Duration = .seconds(5)

    /// Binds one listener and returns once it listens.
    private func listen(host: String, port requested: Int, router: Router, bind: @escaping Binder, forwarded: Bool = false) async throws -> HTTPListener {
        // Not a task group: a group waits for its children when it returns, and a bind that waits for its address ignores cancellation,
        // so the timeout would never end the wait.
        let (outcome, report) = AsyncStream<Result<HTTPListener, Error>?>.makeStream()
        let abandoned = OneShotFlag()
        Task.detached {
            do {
                let listener = try await HTTPListener.start(host: host, port: requested, router: router, bind: bind, forwarded: forwarded)
                // A listener that waits for its address may still bind after `listen` gave up. Close it then.
                if abandoned.isSet { await listener.stop() } else { report.yield(.success(listener)) }
            } catch {
                report.yield(.failure(error))
            }
            report.finish()
        }
        let timeout = Task.detached {
            try? await Task.sleep(for: Self.bindTimeout)
            if !Task.isCancelled { report.yield(nil) }
        }
        defer { timeout.cancel() }
        for await result in outcome {
            guard let result else {
                abandoned.set()
                throw RemoteServerError.unavailable
            }
            return try result.get()
        }
        throw RemoteServerError.stopped
    }

    // MARK: Router

    func makeRouter() -> Router {
        let router = Router()
        router.add(middleware: RemoteGate(service: service))
        addRoutes(to: router)
        addEventSocket(to: router)
        addVoiceSocket(to: router)
        addPhoneToolSocket(to: router)
        addTerminalSocket(to: router)
        return router
    }

    // MARK: Routes

    private func addRoutes(to router: Router) {
        let service = service
        router.post("/v1/pair") { request, context -> Response in
            let body = try await Self.object(request, context)
            let key = body["device_public_key"] as? String
            // A node id or kind that is neither a string nor null is passed on as an invalid one, so it gets 400 rather than being dropped.
            let text = { (key: String) -> String? in body[key].flatMap { $0 is NSNull ? nil : $0 as? String ?? "" } }
            let node = text("node_id"), kind = text("device_kind")
            // A Mac's token for itself (sync step 4). One that does not decode is refused, not dropped.
            var peer: PeerTokenOffer?
            if let raw = body["peer"], !(raw is NSNull) {
                guard let data = try? JSONSerialization.data(withJSONObject: raw), let offer = try? JSONDecoder().decode(PeerTokenOffer.self, from: data) else {
                    return Self.error(400, "invalid", "peer must be {token, device_id, endpoint, pin}")
                }
                peer = offer
            }
            // A device that paired on this machine's loopback, with no forwarded origin, may later be the local desktop app (`isLocalDesktop`).
            switch service.pair(code: body["code"] as? String ?? "", deviceName: body["device_name"] as? String ?? "", publicKey: key, nodeID: node, kind: kind,
                                peer: peer, local: context.local) {
            case .accepted(let accepted):
                return Self.json(202, ["pairing_id": accepted.pairingID, "secret": accepted.secret, "expires_in": accepted.expiresIn])
            case .invalid(let message): return Self.error(400, "invalid", message)
            case .unauthorized: return Self.error(401, "unauthorized", "unauthorized")
            case .limited(let seconds): return Self.limited(seconds)
            }
        }
        // A phone asks to pair without a code from this Mac (issue 704). Nothing is handed out before the user presses Allow, and the
        // bubble shows six digits the phone shows too. Registered before `/v1/pair/:id` so "ask" is not read as an id.
        router.post("/v1/pair/ask") { request, context -> Response in
            let body = try await Self.object(request, context)
            let text = { (key: String) -> String? in body[key].flatMap { $0 is NSNull ? nil : $0 as? String ?? "" } }
            // No device_kind, or null, is a phone. A value that is not a string, or names no kind, is 400.
            guard let kind = text("device_kind").map({ SyncPeerKind(rawValue: $0) }) ?? .phone else {
                return Self.error(400, "invalid", "device_kind must be phone or windows")
            }
            switch service.askPairing(deviceName: body["device_name"] as? String ?? "", nodeID: text("node_id"), nonceCommit: body["nonce_commit"] as? String ?? "",
                                      shortCode: text("short_code"), kind: kind) {
            case .accepted(let accepted):
                return Self.json(202, ["pairing_id": accepted.pairingID, "secret": accepted.secret, "expires_in": accepted.expiresIn, "mac_nonce": accepted.macNonce,
                                       "device_kind": accepted.kind.rawValue])
            case .invalid(let message): return Self.error(400, "invalid", message)
            case .limited(let seconds): return Self.limited(seconds)
            }
        }
        // The phone reveals the nonce it committed to in the ask. The Allow bubble shows after this.
        router.post("/v1/pair/:id/reveal") { request, context -> Response in
            let id = Self.parameter(context, "id")
            let body = try await Self.object(request, context)
            switch service.revealPairing(id: id, secret: request.headers[.pairingSecret] ?? "", nonce: body["nonce"] as? String ?? "") {
            case .revealed: return Self.json(200, ["status": "revealed"])
            case .invalid(let message): return Self.error(400, "invalid", message)
            case .unauthorized: return Self.error(401, "unauthorized", "unauthorized")
            case .limited(let seconds): return Self.limited(seconds)
            }
        }
        router.get("/v1/pair/:id") { request, context -> Response in
            let id = Self.parameter(context, "id")
            switch service.poll(id: id, secret: request.headers[.pairingSecret] ?? "") {
            case .pending: return Self.json(200, ["status": "pending"])
            case .denied: return Self.json(200, ["status": "denied"])
            case .expired: return Self.json(200, ["status": "expired"])
            case .allowed(let token, let deviceID, let nodeID, let name):
                var reply: [String: Any] = ["status": "allowed", "token": token, "device_id": deviceID, "name": name]
                if let nodeID { reply["node_id"] = nodeID }
                return Self.json(200, reply)
            case .gone: return Self.error(410, "gone", "the token was already handed out")
            case .unauthorized: return Self.error(401, "unauthorized", "unauthorized")
            case .limited(let seconds): return Self.limited(seconds)
            }
        }
        // The Mac's Settings → Devices, for the desktop app: the paired devices and each one's Screen text switch.
        router.get("/v1/devices") { [self] _, context in
            await self.desktopHost(context) { host in
                guard host.desktop else { throw RemoteDesktopHost.desktopOnly() }
                let me = context.device?.id
                var list: [String: Any] = ["devices": self.service.store.devices().map { device -> [String: Any] in
                    var row: [String: Any] = ["id": device.id, "name": device.name, "kind": device.kind.rawValue, "screen": device.has(RemoteScope.screen),
                                              "full_control": device.has(RemoteScope.desktop), "this_device": device.id == me]
                    if let seen = device.lastSeen { row["last_seen"] = ISO8601Formats.string(from: seen) }
                    row["created"] = ISO8601Formats.string(from: device.created)
                    if let origin = device.origin, !origin.isEmpty { row["origin"] = origin }
                    return row
                }]
                // The Macs this one syncs with, and why that waits when the secret store needs the user (no dialog opens here).
                if let clients = self.api.syncClients {
                    list["keychain_access_needed"] = clients.keychainAccessNeeded
                    list["peers"] = clients.peers.all().filter { $0.direction == .outbound }.map { peer -> [String: Any] in
                        var row: [String: Any] = ["node": peer.nodeID, "name": peer.name, "kind": peer.kind.rawValue,
                                                  "syncing": clients.loop(for: peer.nodeID) != nil]
                        if let seen = peer.lastSuccess { row["last_sync"] = ISO8601Formats.string(from: seen) }
                        if clients.loop(for: peer.nodeID) == nil, clients.keychainAccessNeeded {
                            row["paused"] = "Waiting for access to this computer's secret store. Syncing with this Mac starts when access is allowed."
                        }
                        return row
                    }
                }
                return list
            }
        }
        // A new single-use pairing code as a loopback link; the desktop app turns it into the link a phone scans.
        router.post("/v1/devices/pairing") { [self] _, context in
            await self.desktopHost(context) { host in
                try host.requireSameMachine("the link names this computer's loopback address, and the certificate of a TLS front is not part of it, so only this computer's own desktop app can use it.")
                guard let port = self.port else { throw RemoteFailure(status: 503, code: APIError.Code.unavailable.rawValue, message: "the host is not listening") }
                self.service.closePairing()
                let code = self.service.newPairingCode()
                var parts = URLComponents()
                parts.scheme = "ironpet"
                parts.host = "pair"
                parts.queryItems = [URLQueryItem(name: "u", value: "http://127.0.0.1:\(port)"), URLQueryItem(name: "c", value: code.code)]
                return ["link": parts.string ?? "", "expires": ISO8601Formats.string(from: code.expires)]
            }
        }
        router.delete("/v1/devices/:id") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.desktopHost(context) { host in
                try host.requireDesktop()
                guard id != context.device?.id else { throw RemoteFailure.invalid("that is this app's own device; use Unpair on the Devices page") }
                guard self.service.revoke(id) else { throw RemoteFailure(status: 404, code: "not_found", message: "no such device") }
                return ["revoked": id]
            }
        }
        router.post("/v1/devices/revoke-others") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { host in
                try host.requireSameMachine("it would sign out this computer's own desktop app too, so the person at this computer does it.")
                guard (body["confirm"] as? Bool) == true else { throw RemoteFailure.invalid("send \"confirm\": true to do this") }
                let count = self.service.devices.filter { $0.id != context.device?.id }.count
                self.service.revokeAllAndRotate(keeping: context.device?.id)
                self.identityRotated?()
                return ["revoked": count, "fingerprint": self.service.identity.fingerprint]
            }
        }
        router.put("/v1/settings/project-rules") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try $0.setProjectRules(body) }
        }
        router.get("/v1/settings/screen") { [self] _, context in await self.desktopHost(context) { try $0.screenSettingsState() } }
        router.get("/v1/settings/meetings") { [self] _, context in await self.desktopHost(context) { try $0.meetingSettingsState() } }
        router.put("/v1/settings/meetings/keep-recordings") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try $0.meetingKeepRecordings(body) }
        }
        router.post("/v1/settings/meetings/speakers/:id") { [self] request, context in
            let id = Self.parameter(context, "id")
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try $0.meetingSpeakerAnswer(id, body) }
        }
        router.get("/v1/settings/meetings/speakers/:id/clip") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.desktopHost(context) { try $0.meetingSpeakerClip(id) }
        }
        router.post("/v1/settings/meetings/regenerate-summary") { [self] _, context in await self.desktopHost(context) { try $0.meetingRegenerateSummary() } }
        router.patch("/v1/settings/meetings/voices/:id") { [self] request, context in
            let id = Self.parameter(context, "id")
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try await $0.meetingVoiceRename(id, body) }
        }
        router.delete("/v1/settings/meetings/voices/:id") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.desktopHost(context) { try $0.meetingVoiceForget(id) }
        }
        router.get("/v1/settings/meetings/voice-key") { [self] _, context in await self.desktopHost(context) { try $0.meetingVoiceKey() } }
        router.put("/v1/settings/meetings/voice-key") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try $0.meetingEnterVoiceKey(body) }
        }
        router.post("/v1/settings/meetings/voices/forget-all") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try $0.meetingVoicesForgetAll(body) }
        }
        router.get("/v1/settings/job-host") { [self] _, context in await self.desktopHost(context) { try $0.jobHostState() } }
        router.put("/v1/settings/job-host") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try $0.jobHostSet(body) }
        }
        router.post("/v1/devices/pair-mac") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try await $0.pairWithMac(body) }
        }
        router.post("/v1/devices/short-code") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { host in
                try host.requireDesktop()
                guard let code = body["code"] as? String else { throw RemoteFailure.invalid("code must be text") }
                switch self.service.submitShortCode(code) {
                case .matched(let name): return ["matched": true, "message": "\(name) asked to pair. Check the six digits on its screen, then press Allow."]
                case .wrong: return ["matched": false, "message": "No phone is waiting with that code. Check it on the phone, which shows it while it waits."]
                case .locked: return ["matched": false, "message": "Too many wrong codes. Wait a minute and try again."]
                }
            }
        }
        router.put("/v1/devices/:id/screen") { [self] request, context in
            let id = Self.parameter(context, "id")
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { host in
                try host.requireDesktop()
                guard let enabled = body["enabled"] as? Bool else { throw RemoteFailure.invalid("enabled must be true or false") }
                guard self.service.setScreenAccess(id, granted: enabled) else { throw RemoteFailure(status: 404, code: "not_found", message: "no such device") }
                return ["id": id, "screen": enabled]
            }
        }
        // Full control for a desktop app on another computer. A desktop app that holds it, or the one on this computer, may set it, but not
        // for its own device. A phone, a watch or a Mac cannot hold it (400).
        router.put("/v1/devices/:id/full-control") { [self] request, context in
            let id = Self.parameter(context, "id")
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { host in
                try host.requireDesktop()
                guard id != context.device?.id else { throw RemoteFailure.invalid("that is this app's own device") }
                guard let granted = body["granted"] as? Bool else { throw RemoteFailure.invalid("granted must be true or false") }
                guard let device = self.service.store.devices().first(where: { $0.id == id }) else {
                    throw RemoteFailure(status: 404, code: "not_found", message: "no such device")
                }
                guard device.kind == .windows else { throw RemoteFailure.invalid("only a desktop app can hold Full control") }
                guard self.service.setFullControlAccess(id, granted: granted) else { throw RemoteFailure(status: 404, code: "not_found", message: "no such device") }
                return ["id": id, "full_control": granted]
            }
        }
        router.get("/v1/devices/me") { _, context -> Response in
            guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
            var object = Self.describe(device)
            // What the caller may do here, so a desktop app can explain a refusal. Both are read from the store for this request.
            object["full_control"] = device.has(RemoteScope.desktop)
            object["same_machine"] = RemoteDesktopHost.isSameMachineDesktop(device, local: context.local)
            return Self.json(200, object)
        }
        router.delete("/v1/devices/me") { _, context -> Response in
            guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
            service.revoke(device.id)
            return Self.json(200, ["revoked": true])
        }
        router.post("/v1/devices/watch") { request, context -> Response in
            guard let caller = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
            let body = try await Self.object(request, context)
            let name = body["device_name"] as? String ?? ""
            switch service.issueWatchDevice(deviceName: name, requestedBy: caller) {
            case .issued(let issued):
                return Self.json(201, ["device_id": issued.deviceID, "token": issued.token, "name": issued.name])
            case .invalid(let message): return Self.error(400, "invalid", message)
            case .forbidden(let message): return Self.error(403, "forbidden", message)
            case .failed(let message): return Self.error(500, "failed", message)
            }
        }
        // A request that reaches here without an upgrade, or whose upgrade the socket router refused.
        router.get("/v1/events") { _, context -> Response in
            guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
            if service.socketCount(device: device.id) >= RemoteService.socketsPerDevice { return Self.limited(5) }
            return Self.error(426, "upgrade_required", "this route is a WebSocket")
        }
        router.get("/v1/voice") { _, context -> Response in
            guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
            if service.socketCount(device: device.id, kind: RemoteService.voiceSocket) >= RemoteService.socketsPerDevice { return Self.limited(5) }
            return Self.error(426, "upgrade_required", "this route is a WebSocket")
        }

        router.get("/v1/terminal") { _, context -> Response in
            guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
            if service.socketCount(device: device.id, kind: RemoteService.terminalSocket) >= RemoteService.socketsPerDevice { return Self.limited(5) }
            return Self.error(426, "upgrade_required", "this route is a WebSocket")
        }

        router.get("/v1/phone-tools") { _, context -> Response in
            guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
            if service.socketCount(device: device.id, kind: RemoteService.toolSocket) >= RemoteService.socketsPerDevice { return Self.limited(5) }
            return Self.error(426, "upgrade_required", "this route is a WebSocket")
        }

        router.get("/v1/suggestions") { [self] _, context in
            try await self.call(context) { try $0.suggestions() }
        }
        router.post("/v1/suggestions") { [self] request, context in
            let body = try await Self.object(request, context)
            guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
            return try await self.call(context) { try $0.add(body, device: device.id) }
        }
        router.put("/v1/devices/me/agent") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.resources(context) { try $0.registerPhoneAgent(body) }
        }
        router.post("/v1/suggestions/:id/accept") { [self] _, context in
            let id = Self.parameter(context, "id")
            return try await self.call(context) { try $0.accept(id) }
        }
        router.post("/v1/suggestions/:id/reopen") { [self] _, context in
            let id = Self.parameter(context, "id")
            return try await self.call(context) { try $0.reopen(id) }
        }
        router.get("/v1/suggestions/resolved") { [self] _, context in
            try await self.call(context) { try $0.resolvedToday() }
        }
        router.get("/v1/needs-you") { [self] _, context in
            try await self.callAsync(context) { try await $0.needsYou() }
        }
        router.post("/v1/needs-you/:id/focus") { [self] _, context in
            let id = Self.parameter(context, "id")
            return try await self.call(context) { try $0.focusNeedsYou(id) }
        }
        router.post("/v1/suggestions/manual") { [self] request, context in
            let body = try await Self.object(request, context)
            return try await self.call(context) { try $0.addByHand(body) }
        }
        router.post("/v1/suggestions/:id/edit") { [self] request, context in
            let id = Self.parameter(context, "id")
            let body = try await Self.object(request, context)
            return try await self.call(context) { try $0.edit(id, body) }
        }
        router.post("/v1/suggestions/:id/reject") { [self] request, context in
            let id = Self.parameter(context, "id")
            let body = try await Self.object(request, context)
            return try await self.call(context) { try $0.reject(id, body) }
        }
        addResourceRoutes(to: router)
        addServerControlRoutes(to: router)
        addChatRoutes(to: router)
        addAutomationRoutes(to: router)
        addDashboardRoutes(to: router)
        addMeetingRoutes(to: router)
        addMemoryRoutes(to: router)
        addSettingsRoutes(to: router)
        addScreenRoutes(to: router)
        addToolRoutes(to: router)
        addSyncRoutes(to: router)
        addKeyImportRoutes(to: router)
        addAPIKeyRoutes(to: router)
        addAgentSetupRoutes(to: router)
        addWisprRoutes(to: router)
        addReplyDraftRoutes(to: router)
        addReplyComposeRoutes(to: router)
        addAgentFocusRoutes(to: router)
        addSessionSettingsRoutes(to: router)
        addDesktopAgentRoutes(to: router)
        addDesktopAgentLogRoutes(to: router)
        addDesktopAgentTalkRoutes(to: router)
        addDesktopAgentTriggerRoutes(to: router)
        addMeetingStartRoutes(to: router)
    }

    /// The change log exchange (sync step 2). POST for both, since a vector is a JSON object. The caller names its node in
    /// `X-IronPet-Node`; each answer that worked records the caller's last success in `sync_peers` (sync step 3).
    private func addSyncRoutes(to router: Router) {
        router.post("/v1/sync/changes") { [self] request, context in
            let body = try await Self.object(request, context)
            // The Keychain is read here, off the main actor, and only for a `chats` page: `syncCall` runs its body on the main actor.
            let missing = body["stream"] as? String == SyncStream.chats.rawValue && context.device.map(self.service.peerTokenMissing(for:)) == true
            return await self.syncCall(request, context) { try RemoteSync(api: $0).changes(body) { missing } }
        }
        router.post("/v1/sync/push") { [self] request, context in
            let body = try await Self.object(request, context)
            let node = request.headers[.ironpetNode] ?? context.device?.nodeID
            return await self.syncCall(request, context) { try await RemoteSync(api: $0).push(body, from: node) }
        }
        // The audio of a meeting moves in slices after its records (sync step 7c): read one, read what is stored, send one.
        router.get("/v1/sync/meetings/:ref/audio") { [self] request, context in
            let ref = Self.parameter(context, "ref"), query = Self.query(request)
            return await self.audioCall(request, context) { api in
                let slice = try await RemoteSync(api: api).audioSlice(ref: ref, query: query)
                let headers: HTTPFields = [.cacheControl: "no-store", .contentType: "audio/mp4", .audioTotal: String(slice.total)]
                return Response(status: .ok, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: slice.data)))
            }
        }
        router.get("/v1/sync/meetings/:ref/audio/state") { [self] request, context in
            let ref = Self.parameter(context, "ref")
            return await self.audioCall(request, context) { api in Self.json(200, try RemoteSync(api: api).audioState(ref: ref)) }
        }
        router.put("/v1/sync/meetings/:ref/audio") { [self] request, context in
            let ref = Self.parameter(context, "ref"), query = Self.query(request)
            let buffer = try await request.body.collect(upTo: context.maxUploadSize)
            let data = Data(buffer.readableBytesView)
            return await self.audioCall(request, context) { api in Self.json(200, try RemoteSync(api: api).receiveAudio(ref: ref, query: query, data: data)) }
        }
        // A Mac that paired to this one gives it a token for itself (sync step 4, decision 4).
        router.put("/v1/sync/peer-token") { [self] request, context in
            let body = try await Self.object(request, context)
            guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
            do {
                let data = try JSONSerialization.data(withJSONObject: body)
                guard let offer = try? JSONDecoder().decode(PeerTokenOffer.self, from: data) else { throw RemoteFailure.invalid("the body must be {token, device_id, endpoint, pin}") }
                try self.service.acceptPeerToken(offer, from: device)
                return Self.json(200, ["saved": true])
            } catch {
                return Self.errorResponse(RemoteFailure(error))
            }
        }
    }

    /// The checks of `syncCall` for a meeting audio route, which answers bytes or JSON, and records no sync of its own.
    private func audioCall(_ request: Request, _ context: RemoteContext, _ body: @MainActor (IronPetAPI) async throws -> Response) async -> Response {
        guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
        if service.isPeerDevice(device) { return Self.error(403, "forbidden", "this Mac syncs with yours from its side") }
        do { return try await body(api) } catch { return Self.errorResponse(RemoteFailure(error)) }
    }

    private func syncCall(_ request: Request, _ context: RemoteContext, _ body: @MainActor (IronPetAPI) async throws -> [String: Any]) async -> Response {
        guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
        // One connection per pair: the token this Mac gave a Mac it paired to is for the chat, and the sync runs from this Mac.
        if service.isPeerDevice(device) { return Self.error(403, "forbidden", "this Mac syncs with yours from its side") }
        let node = request.headers[.ironpetNode]
        if let node, !SyncPeerStore.isValidNodeID(node) { return Self.error(400, "invalid", "\(IronPetClient.nodeHeader) must be a node id") }
        service.syncStarting(device: device, reportedNode: node)
        let response = await phoneFour(context) { api, _ in try await body(api) }
        if response.status == .ok { service.syncSucceeded(device: device, reportedNode: node) }
        return response
    }

    /// Screen captures (phase 5). Every route needs the `screen` scope, which only the Mac grants, and counts against 200 requests an hour.
    private func addScreenRoutes(to router: Router) {
        router.get("/v1/screen/status") { [self] _, context in await self.screenCall(context) { await RemoteScreen(screen: $0).status() } }
        router.get("/v1/screen/changes") { [self] request, context in
            let query = Self.query(request)
            return await self.screenCall(context) { try RemoteScreen(screen: $0).changes(query: query) }
        }
        router.get("/v1/screen/captures/:id") { [self] request, context in
            let id = Self.parameter(context, "id"), query = Self.query(request)
            return await self.screenCall(context) { try RemoteScreen(screen: $0).capture(id, query: query) }
        }
        router.get("/v1/screen/search") { [self] request, context in
            let query = Self.query(request)
            return await self.screenCall(context) { try RemoteScreen(screen: $0).search(query: query) }
        }
        router.get("/v1/screen/recent") { [self] request, context in
            let query = Self.query(request)
            let limit = query["limit"]?.first.flatMap { Int($0) } ?? 50, device = query["device"]?.first
            return await self.journalCall(context) { try await $0.screenRecent(limit: limit, device: device) }
        }
        router.get("/v1/screen/apps") { [self] _, context in await self.journalCall(context) { try $0.screenApps() } }
        router.post("/v1/screen/pause") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.screenCall(context) { try await RemoteScreen(screen: $0).pause(body) }
        }
    }

    /// The device's `screen` scope (403) and its hourly limit (429). Nil when the call may go on.
    private func screenGate(_ device: RemoteDevice, _ context: RemoteContext) -> Response? {
        // The desktop app on the server's own computer and one with Full control need no grant. A phone needs the Screen text scope.
        switch service.authorizeScreen(device, implicit: RemoteDesktopHost.isLocalDesktop(device, local: context.local)) {
        case .forbidden: return Self.error(403, "forbidden", "This device may not read the screen. Turn on Screen text for it in Settings → Devices on the Mac.")
        case .limited(let seconds): return Self.limited(seconds)
        case .allowed: return nil
        }
    }

    /// A journal read: the same scope and limit as the screen routes, then the call.
    private func journalCall(_ context: RemoteContext, _ body: @MainActor (RemoteDesktopHost) async throws -> [String: Any]) async -> Response {
        guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
        if let refused = screenGate(device, context) { return refused }
        return await desktopHost(context, body)
    }

    /// The audio of one meeting for the desktop app, as `audio/mp4`.
    @MainActor private func meetingAudio(_ id: String, _ context: RemoteContext) async -> Response {
        guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
        do {
            let data = try await host(for: device, context).meetingAudio(id)
            return Response(status: .ok, headers: [.contentType: "audio/mp4"], body: .init(byteBuffer: ByteBuffer(bytes: data)))
        } catch {
            return Self.errorResponse(RemoteFailure(error))
        }
    }

    /// The PNG of an app the journal names, behind the same scope as the journal's reads. The local desktop's icon reads are not
    /// counted against the hourly limit, because one Timeline page asks for an icon for every app on it.
    @MainActor private func journalIcon(_ id: String, _ context: RemoteContext) -> Response {
        guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
        if !RemoteDesktopHost.isLocalDesktop(device, local: context.local), let refused = screenGate(device, context) { return refused }
        do {
            let png = try host(for: device, context).journalAppIcon(id)
            return Response(status: .ok, headers: [.cacheControl: "private, max-age=3600", .contentType: "image/png"], body: .init(byteBuffer: ByteBuffer(bytes: png)))
        } catch {
            return Self.errorResponse(RemoteFailure(error))
        }
    }

    /// Checks the device's `screen` scope (403) and its hourly limit (429), then runs the call on the main actor.
    private func screenCall(_ context: RemoteContext, _ body: @MainActor (ScreenAPI) async throws -> [String: Any]) async -> Response {
        guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
        if let refused = screenGate(device, context) { return refused }
        guard let screen = api.screen else { return Self.error(503, "unavailable", "screen capture is not available") }
        do { return Self.json(200, try await body(screen)) } catch { return Self.errorResponse(RemoteFailure(error)) }
    }

    /// Automations (phase 4). The device is the author of what it creates or changes, so risky automations wait for Approve on the Mac.
    private func addAutomationRoutes(to router: Router) {
        router.get("/v1/automations") { [self] request, context in
            let agent = Self.query(request)["agentId"]?.first
            return await self.phoneFourEncoded(context) { try await RemoteAutomations(api: $0, device: $1.id, sender: Self.sender($1)).list(agentId: agent) }
        }
        router.post("/v1/automations") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.phoneFour(context, status: 201) { try RemoteAutomations(api: $0, device: $1.id, sender: Self.sender($1)).create(body) }
        }
        router.post("/v1/automations/request") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.phoneFour(context) { try await RemoteAutomations(api: $0, device: $1.id, sender: Self.sender($1)).request(body) }
        }
        // Before `:id`, which would take "file" for an id.
        router.get("/v1/settings/file") { [self] _, context in await self.desktopHost(context) { try $0.settingsFile() } }
        router.get("/v1/automations/file") { [self] _, context in await self.desktopHost(context) { try $0.automationsFile() } }
        router.delete("/v1/automations/logs") { [self] request, context in
            let id = Self.query(request)["id"]?.first
            return await self.desktopHost(context) { try $0.clearAutomationLogs(id: id) }
        }
        router.get("/v1/automations/:id") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.phoneFourEncoded(context) { try await RemoteAutomations(api: $0, device: $1.id, sender: Self.sender($1)).get(id) }
        }
        router.patch("/v1/automations/:id") { [self] request, context in
            let id = Self.parameter(context, "id")
            let body = try await Self.object(request, context)
            return await self.phoneFour(context) { try RemoteAutomations(api: $0, device: $1.id, sender: Self.sender($1)).update(id, body) }
        }
        router.delete("/v1/automations/:id") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.phoneFour(context) { try RemoteAutomations(api: $0, device: $1.id, sender: Self.sender($1)).delete(id) }
        }
        router.get("/v1/automations/:id/history") { [self] request, context in
            let id = Self.parameter(context, "id"), query = Self.query(request)
            return await self.phoneFour(context) { try RemoteAutomations(api: $0, device: $1.id, sender: Self.sender($1)).history(id, query: query) }
        }
        router.get("/v1/automations/:id/log") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.phoneFour(context) { try RemoteAutomations(api: $0, device: $1.id, sender: Self.sender($1)).log(id) }
        }
        router.post("/v1/automations/:id/pause") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.phoneFour(context) { try RemoteAutomations(api: $0, device: $1.id, sender: Self.sender($1)).pause(id) }
        }
        router.post("/v1/automations/:id/resume") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.phoneFour(context) { try RemoteAutomations(api: $0, device: $1.id, sender: Self.sender($1)).resume(id) }
        }
        // The Mac's Approve and Reject buttons, for the desktop app on this computer and one with Full control.
        router.post("/v1/automations/:id/approve") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.desktopHost(context) { host in
                try host.requireDesktop()
                return RemoteWire.object(try await RemoteAutomations(api: host.api, device: context.device?.id ?? "", sender: nil).approve(id))
            }
        }
        router.post("/v1/automations/:id/reject") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.desktopHost(context) { host in
                try host.requireDesktop()
                return RemoteWire.object(try await RemoteAutomations(api: host.api, device: context.device?.id ?? "", sender: nil).reject(id))
            }
        }
        router.post("/v1/automations/:id/run-now") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.phoneFour(context) { try await RemoteAutomations(api: $0, device: $1.id, sender: Self.sender($1)).runNow(id) }
        }
    }

    /// User-defined dashboards. The Mac runs the script; the phone draws the view and sends back the handler a tap runs.
    private func addDashboardRoutes(to router: Router) {
        router.get("/v1/dashboards") { [self] _, context in
            await self.phoneFour(context) { api, _ in RemoteDashboards(api: api).list() }
        }
        router.get("/v1/dashboards/:id/view") { [self] _, context in
            let id = Self.parameter(context, "id"), relay = RemoteDesktopHost.isLocalDesktop(context.device, local: context.local)
            return await self.phoneFour(context) { api, _ in try await RemoteDashboards(api: api, relay: relay).view(id) }
        }
        router.post("/v1/dashboards/:id/click") { [self] request, context in
            let id = Self.parameter(context, "id"), relay = RemoteDesktopHost.isLocalDesktop(context.device, local: context.local)
            let body = try await Self.object(request, context)
            return await self.phoneFour(context) { api, _ in try await RemoteDashboards(api: api, relay: relay).click(id, body) }
        }
        router.post("/v1/dashboards/:id/back") { [self] _, context in
            let id = Self.parameter(context, "id"), relay = RemoteDesktopHost.isLocalDesktop(context.device, local: context.local)
            return await self.phoneFour(context) { api, _ in try await RemoteDashboards(api: api, relay: relay).back(id) }
        }
        router.post("/v1/dashboards/:id/answer") { [self] request, context in
            let id = Self.parameter(context, "id"), relay = RemoteDesktopHost.isLocalDesktop(context.device, local: context.local)
            let body = try await Self.object(request, context)
            return await self.phoneFour(context) { api, _ in try RemoteDashboards(api: api, relay: relay).answer(id, body) }
        }
        router.post("/v1/dashboards/:id/close") { [self] _, context in
            let id = Self.parameter(context, "id"), relay = RemoteDesktopHost.isLocalDesktop(context.device, local: context.local)
            return await self.phoneFour(context) { api, _ in RemoteDashboards(api: api, relay: relay).close(id); return [String: Any]() }
        }
        router.post("/v1/dashboards/:id/post") { [self] request, context in
            let id = Self.parameter(context, "id")
            let body = try await Self.object(request, context)
            return await self.phoneFour(context) { api, _ in try RemoteDashboards(api: api).post(id, body) }
        }
        router.post("/v1/dashboards/:id/approve") { [self] request, context in
            let id = Self.parameter(context, "id"), relay = RemoteDesktopHost.isLocalDesktop(context.device, local: context.local)
            let body = try await Self.object(request, context)
            return await self.phoneFour(context) { api, _ in try await RemoteDashboards(api: api, relay: relay).decide(id, body, approving: true) }
        }
        router.post("/v1/dashboards/:id/deny") { [self] request, context in
            let id = Self.parameter(context, "id"), relay = RemoteDesktopHost.isLocalDesktop(context.device, local: context.local)
            let body = try await Self.object(request, context)
            return await self.phoneFour(context) { api, _ in try await RemoteDashboards(api: api, relay: relay).decide(id, body, approving: false) }
        }
        router.get("/v1/notifications") { [self] request, context in
            let query = Self.query(request)
            let type = query["type"]?.first, source = query["source"]?.first
            return await self.desktopHost(context) { try await $0.notificationList(type: type, source: source) }
        }
        router.post("/v1/notifications/read-all") { [self] _, context in await self.desktopHost(context) { try $0.markAllNotificationsRead() } }
        router.get("/v1/notifications/:id") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.desktopHost(context) { try await $0.notificationDetail(id) }
        }
        router.post("/v1/notifications/:id/read") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.desktopHost(context) { try await $0.markNotificationRead(id) }
        }
        router.delete("/v1/dashboards/:id") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.desktopHost(context) { try $0.deleteDashboard(id) }
        }
        router.post("/v1/dashboards/:id/reset-approval") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.desktopHost(context) { try $0.resetDashboardApproval(id) }
        }
        router.get("/v1/dashboards/:id/script") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.desktopHost(context) { try $0.dashboardScript(id) }
        }
        router.patch("/v1/dashboards/:id") { [self] request, context in
            let id = Self.parameter(context, "id")
            let body = try await Self.object(request, context)
            return await self.phoneFour(context) { api, _ in try RemoteDashboards(api: api).setAppearance(id, body) }
        }
    }

    /// Memory: browse, search, pin and forget. No route edits a fact or merges pages.
    private func addMemoryRoutes(to router: Router) {
        router.get("/v1/memory") { [self] request, context in
            let query = Self.query(request)
            let filter = query["filter"]?.first, text = query["q"]?.first
            return await self.phoneFour(context) { api, _ in try RemoteMemory(api: api).list(filter: filter, query: text) }
        }
        router.get("/v1/memory/pages/:ref") { [self] _, context in
            let ref = Self.parameter(context, "ref")
            return await self.phoneFour(context) { api, _ in try RemoteMemory(api: api).page(ref) }
        }
        router.delete("/v1/memory/pages/:ref") { [self] _, context in
            let ref = Self.parameter(context, "ref")
            return await self.phoneFour(context) { api, _ in try RemoteMemory(api: api).forgetPage(ref) }
        }
        router.post("/v1/memory/facts/:ref/pin") { [self] request, context in
            let ref = Self.parameter(context, "ref")
            let body = try await Self.object(request, context)
            guard let pinned = body["pinned"] as? Bool else { return Self.errorResponse(RemoteFailure.invalid("pinned must be true or false")) }
            return await self.phoneFour(context) { api, _ in try RemoteMemory(api: api).pin(ref, pinned: pinned) }
        }
        router.delete("/v1/memory/facts/:ref") { [self] _, context in
            let ref = Self.parameter(context, "ref")
            return await self.phoneFour(context) { api, _ in try RemoteMemory(api: api).forgetFact(ref) }
        }
    }

    /// Meetings (phase 4). There is no route that starts a recording or serves audio. The upload routes take audio from the phone.
    private func addMeetingRoutes(to router: Router) {
        router.get("/v1/meetings") { [self] _, context in await self.phoneFour(context) { api, _ in await RemoteMeetings(api: api).list() } }
        router.get("/v1/meetings/state") { [self] _, context in await self.phoneFour(context) { api, _ in RemoteMeetings(api: api).state() } }
        router.post("/v1/meetings/stop") { [self] _, context in await self.phoneFour(context) { api, _ in try RemoteMeetings(api: api).stop() } }
        router.get("/v1/meetings/details") { [self] _, context in await self.desktopHost(context) { try await $0.meetingDetails() } }
        router.get("/v1/meetings/:id/audio") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.meetingAudio(id, context)
        }
        router.post("/v1/meetings/:id/title") { [self] request, context in
            let id = Self.parameter(context, "id")
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try await $0.meetingSuggestion(id, action: "title", body) }
        }
        router.post("/v1/meetings/:id/speaker") { [self] request, context in
            let id = Self.parameter(context, "id")
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try await $0.meetingSuggestion(id, action: "speaker", body) }
        }
        router.post("/v1/meetings/:id/suggestions/dismiss") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.desktopHost(context) { try await $0.meetingSuggestion(id, action: "dismiss", [:]) }
        }
        router.get("/v1/meetings/:id/summary") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.phoneFour(context) { api, _ in try await RemoteMeetings(api: api).text(id, .summary) }
        }
        router.get("/v1/meetings/:id/transcript") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.phoneFour(context) { api, _ in try await RemoteMeetings(api: api).text(id, .transcript) }
        }
        router.post("/v1/meetings/:id/regenerate") { [self] request, context in
            let id = Self.parameter(context, "id"), mode = Self.query(request)["mode"]?.first
            return await self.phoneFour(context, status: 202) { api, _ in try await RemoteMeetings(api: api).regenerate(id, mode: mode) }
        }
        router.post("/v1/meetings/:id/ask") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.phoneFour(context) { api, _ in try await RemoteMeetings(api: api).ask(id) }
        }
        // An audio file in parts of up to 4 MiB, each sent with the offset it starts at. The phone may ask how much the Mac holds and go
        // on from there. `complete` checks the file and starts the import.
        router.post("/v1/meeting-uploads") { [self] request, context in
            let body = try await Self.object(request, context)
            guard let id = body["id"] as? String, let name = body["fileName"] as? String, let size = (body["size"] as? NSNumber)?.int64Value else {
                return Self.errorResponse(RemoteFailure.invalid("id, fileName and size are needed"))
            }
            return await self.phoneFour(context) { api, _ in try RemoteMeetings(api: api).beginUpload(id: id, fileName: name, size: size) }
        }
        router.get("/v1/meeting-uploads/:id") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.phoneFour(context) { api, _ in try RemoteMeetings(api: api).uploadStatus(id) }
        }
        router.put("/v1/meeting-uploads/:id") { [self] request, context in
            guard context.device != nil else { return Self.error(401, "unauthorized", "unauthorized") }
            let id = Self.parameter(context, "id")
            guard let offset = Self.query(request)["offset"]?.first.flatMap({ Int64($0) }), offset >= 0 else {
                return Self.errorResponse(RemoteFailure.invalid("offset is needed"))
            }
            let buffer = try await request.body.collect(upTo: RemoteUploads.maxBytes)
            let data = Data(buffer.readableBytesView)
            return await self.phoneFour(context) { api, _ in try RemoteMeetings(api: api).uploadPart(id, offset: offset, data: data) }
        }
        router.post("/v1/meeting-uploads/:id/complete") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.phoneFour(context) { api, _ in try RemoteMeetings(api: api).completeUpload(id) }
        }
        // A recording made on the phone: 30 second WAV chunks, each sent with its index, then `complete` with the chunk count.
        router.put("/v1/meeting-recordings/:id/chunks/:index") { [self] request, context in
            guard context.device != nil else { return Self.error(401, "unauthorized", "unauthorized") }
            let id = Self.parameter(context, "id")
            guard let index = Int(Self.parameter(context, "index")), index >= 0 else { return Self.errorResponse(RemoteFailure.invalid("the chunk index is needed")) }
            // `track` is `me`, `them` or `room`, and `room` without it, as the phone sends.
            let track: MeetingTrack?
            if let name = Self.query(request)["track"]?.first { track = Self.recordingTrack(name) } else { track = .room }
            guard let track else {
                return Self.errorResponse(RemoteFailure.invalid("track must be me, them or room"))
            }
            let buffer = try await request.body.collect(upTo: RemoteUploads.maxBytes)
            let data = Data(buffer.readableBytesView)
            return await self.phoneFour(context) { api, _ in try RemoteMeetings(api: api).storeChunk(id: id, index: index, data: data, track: track) }
        }
        router.post("/v1/meeting-recordings/:id/complete") { [self] request, context in
            let id = Self.parameter(context, "id")
            let body = try await Self.object(request, context)
            guard let started = (body["startedAt"] as? NSNumber)?.doubleValue else {
                return Self.errorResponse(RemoteFailure.invalid("count and startedAt are needed"))
            }
            if let counts = body["counts"] as? [String: Any] {
                var tracks: [MeetingTrack: Int] = [:]
                for (name, value) in counts {
                    guard let track = Self.recordingTrack(name), let number = (value as? NSNumber)?.intValue else {
                        return Self.errorResponse(RemoteFailure.invalid("counts has me and them, or room, as numbers"))
                    }
                    tracks[track] = number
                }
                let app = body["app"] as? String
                // Names and times from the call window: `[{"t": seconds, "name": "..."}]`. Optional, and read for a call recording only.
                let timeline = (body["speaker_timeline"] as? [[String: Any]]).map { SpeakerTimeline(wire: $0) }
                return await self.phoneFour(context) { api, _ in
                    try RemoteMeetings(api: api).completeRecording(id: id, counts: tracks, startedAt: Date(timeIntervalSince1970: started), app: app, speakerTimeline: timeline)
                }
            }
            guard let count = (body["count"] as? NSNumber)?.intValue else {
                return Self.errorResponse(RemoteFailure.invalid("count and startedAt are needed"))
            }
            return await self.phoneFour(context) { api, _ in try RemoteMeetings(api: api).completeRecording(id: id, count: count, startedAt: Date(timeIntervalSince1970: started)) }
        }
        router.delete("/v1/meetings/:id") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.phoneFour(context) { api, _ in try await RemoteMeetings(api: api).delete(id) }
        }
    }

    /// Settings, the pet gallery and usage (phase 4).
    private func addSettingsRoutes(to router: Router) {
        router.get("/v1/settings") { [self] _, context in
            await self.phoneFour(context) { api, _ in
                var object = RemotePhoneSettings(api: api).get()
                // The desktop app also reads the sections the Mac's Settings pages edit. A secret is never in them.
                if RemoteDesktopHost.isLocalDesktop(context.device, local: context.local) {
                    let host = RemoteDesktopHost(api: api, desktop: true, sameMachine: false)
                    object = RemoteDesktopHost.merged(object, host.settingsSections(voiceKeySet: self.secrets.map { self.voiceKey(in: $0).isSet } ?? false))
                }
                return object
            }
        }
        router.patch("/v1/settings") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.phoneFour(context) { api, _ in
                guard RemoteDesktopHost.isLocalDesktop(context.device, local: context.local) else {
                    do {
                        return try await RemotePhoneSettings(api: api).patch(body)
                    } catch let failure as RemoteFailure where failure.status == 403 && context.device?.kind == .windows {
                        // A desktop app without Full control gets the answer for the desktop routes, not one that blames a phone.
                        throw RemoteDesktopHost.desktopOnly()
                    }
                }
                // The desktop app may set the phone's keys and the Mac's own pages' keys. Nothing is written when one is wrong.
                guard !body.isEmpty else { throw RemoteFailure.invalid("the patch is empty") }
                try RemoteDesktopHost(api: api, desktop: true, sameMachine: RemoteDesktopHost.isSameMachineDesktop(context.device, local: context.local)).checkDesktopPatch(body)
                let text = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
                _ = try api.settings.patch(PatchSettingsRequest(patch: text))
                // Turning auto-approve on approves what already waits, as the Mac's switch does.
                if (body["automations"] as? [String: Any])?["autoApprove"] as? Bool == true { api.automations.reviewApprovals() }
                // The Telegram switch starts or stops the polling, as the Mac's does.
                if let on = (body["telegram"] as? [String: Any])?["enabled"] as? Bool { api.telegram?.setEnabled(on) }
                var result = RemotePhoneSettings(api: api).get()
                result = RemoteDesktopHost.merged(result, RemoteDesktopHost(api: api, desktop: true, sameMachine: false).settingsSections(voiceKeySet: self.secrets.map { self.voiceKey(in: $0).isSet } ?? false))
                return result
            }
        }
        addDesktopHostRoutes(to: router)
        // The server process's own folder permissions, for the desktop app on this computer and one with Full control.
        router.get("/v1/settings/permissions") { [self] _, context in
            await self.desktopHost(context) { host in
                try host.requireDesktop()
                return ServerPermissions.list(probe: self.permissionProbe)
            }
        }
        // The Skills group of Settings → General: the skills that ship with ironpet and their state on this computer.
        router.get("/v1/settings/skills") { [self] _, context in
            await self.desktopHost(context) { host in
                guard host.desktop else { throw RemoteDesktopHost.desktopOnly() }
                return RemoteSkills(api: self.api, manager: self.skills).list()
            }
        }
        router.post("/v1/settings/skills/:name/install") { [self] _, context in
            let name = Self.parameter(context, "name")
            return await self.desktopHost(context) { host in
                guard host.desktop else { throw RemoteDesktopHost.desktopOnly() }
                return try RemoteSkills(api: self.api, manager: self.skills).install(name)
            }
        }
        router.delete("/v1/settings/skills/:name") { [self] _, context in
            let name = Self.parameter(context, "name")
            return await self.desktopHost(context) { host in
                guard host.desktop else { throw RemoteDesktopHost.desktopOnly() }
                return try RemoteSkills(api: self.api, manager: self.skills).remove(name)
            }
        }
        router.put("/v1/settings/skills/auto-update") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { host in
                guard host.desktop else { throw RemoteDesktopHost.desktopOnly() }
                guard let on = body["on"] as? Bool else { throw RemoteFailure.invalid("on must be true or false") }
                return RemoteSkills(api: self.api, manager: self.skills).setAutoUpdate(on)
            }
        }
        router.get("/v1/settings/pets") { [self] request, context in
            let agent = Self.query(request)["agent"]?.first
            return await self.phoneFour(context) { api, _ in try await RemotePhoneSettings(api: api).pets(agent: agent) }
        }
        // A sheet as the raw body (`X-File-Name` is its name, percent encoded). It joins the pets folder and becomes the pet's image.
        router.post("/v1/settings/pets") { [self] request, context in
            guard context.device != nil else { return Self.error(401, "unauthorized", "unauthorized") }
            let agent = Self.query(request)["agent"]?.first
            let buffer = try await request.body.collect(upTo: RemoteUploads.maxBytes)
            let data = Data(buffer.readableBytesView)
            let raw = request.headers[.init("X-File-Name")!] ?? ""
            let name = raw.removingPercentEncoding ?? raw
            return await self.phoneFour(context) { api, _ in try await RemotePhoneSettings(api: api).uploadPet(data, fileName: name, agent: agent) }
        }
        router.post("/v1/settings/pets/build") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.phoneFour(context) { api, _ in try RemotePhoneSettings(api: api).buildPrompt(body) }
        }
        router.post("/v1/settings/pet") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.phoneFour(context) { api, _ in try await RemotePhoneSettings(api: api).selectPet(body) }
        }
        // One image as the raw body, up to 20 MiB: JPEG, PNG or HEIC. It becomes the custom chat background of the Mac and every phone.
        router.post("/v1/settings/background") { [self] request, context in
            guard context.device != nil else { return Self.error(401, "unauthorized", "unauthorized") }
            let buffer = try await request.body.collect(upTo: RemoteUploads.maxBytes)
            let data = Data(buffer.readableBytesView)
            return await self.phoneFour(context) { api, _ in try await RemotePhoneSettings(api: api).uploadBackground(data) }
        }
        router.get("/v1/usage") { [self] request, context in
            let range = Self.query(request)["range"]?.first
            let hourly = Self.query(request)["hourly"]?.first == "true"
            return await self.phoneFour(context) { api, _ in try RemotePhoneSettings(api: api).usage(range: range, hourly: hourly) }
        }
    }


    /// The journal, prompts, writing rules and the path of automations.json (the desktop app on this machine).
    private func addDesktopHostRoutes(to router: Router) {
        // The journal summarises screen activity, so its reads need the device's `screen` scope like `/v1/screen/*`.
        router.get("/v1/journal/days") { [self] _, context in await self.journalCall(context) { $0.journalDays() } }
        // Before `:day`, which would take "apps" for a day.
        router.get("/v1/journal/apps/icon") { [self] request, context in
            let id = Self.query(request)["id"]?.first ?? ""
            return await self.journalIcon(id, context)
        }
        router.get("/v1/journal/:day") { [self] _, context in
            let day = Self.parameter(context, "day")
            return await self.journalCall(context) { try $0.journalDay(day) }
        }
        router.get("/v1/prompts") { [self] _, context in await self.desktopHost(context) { $0.prompts() } }
        router.get("/v1/prompts/:id") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.desktopHost(context) { try $0.prompt(id) }
        }
        router.put("/v1/prompts/:id") { [self] request, context in
            let id = Self.parameter(context, "id")
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try $0.savePrompt(id, body) }
        }
        router.post("/v1/prompts/:id/reset") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.desktopHost(context) { try $0.resetPrompt(id) }
        }
        router.post("/v1/prompts/:id/keep") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.desktopHost(context) { try $0.keepPrompt(id) }
        }
        // The voice server's key: write only. An empty key removes it, and `voice.key_set` in the settings says whether one is stored.
        router.put("/v1/settings/voice-key") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { host in
                guard host.desktop else { throw RemoteDesktopHost.desktopOnly() }
                guard let secrets = self.secrets else {
                    throw RemoteFailure(status: 503, code: APIError.Code.unavailable.rawValue, message: "this host has no secret store")
                }
                guard let key = body["key"] as? String, key.count <= 512 else { throw RemoteFailure.invalid("key must be text of up to 512 characters") }
                guard self.voiceKey(in: secrets).save(key) else { throw RemoteFailure(status: 500, code: APIError.Code.failed.rawValue, message: "the host could not store the key") }
                return ["key_set": !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty]
            }
        }
        router.get("/v1/composio") { [self] request, context in
            let refresh = Self.query(request)["refresh"]?.first == "1"
            return await self.composioCall(context) { try await $0.status(refresh: refresh) }
        }
        router.get("/v1/composio/catalog") { [self] _, context in await self.composioCall(context) { try $0.catalog() } }
        router.get("/v1/composio/search") { [self] request, context in
            let query = Self.query(request)["q"]?.first ?? ""
            return await self.composioCall(context) { try $0.search(query) }
        }
        router.post("/v1/composio/sign-in") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.composioCall(context) { try await $0.signIn(body) }
        }
        router.delete("/v1/composio/sign-in") { [self] _, context in await self.composioCall(context) { try await $0.cancelSignIn() } }
        router.put("/v1/composio/key") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.composioCall(context) { try await $0.saveKey(body) }
        }
        router.delete("/v1/composio") { [self] _, context in await self.composioCall(context) { try $0.signOut() } }
        router.post("/v1/composio/apps/:slug/connect") { [self] _, context in
            let slug = Self.parameter(context, "slug")
            return await self.composioCall(context) { try await $0.connect(slug) }
        }
        router.post("/v1/composio/apps/:slug/disconnect") { [self] _, context in
            let slug = Self.parameter(context, "slug")
            return await self.composioCall(context) { try await $0.disconnect(slug) }
        }
        addConnectionRoutes(to: router)
        router.post("/v1/memory/facts") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.phoneFour(context) { api, _ in try RemoteMemory(api: api).addFact(body) }
        }
        router.get("/v1/memory/pages/:ref/details") { [self] _, context in
            let ref = Self.parameter(context, "ref")
            return await self.desktopHost(context) { try $0.memoryPageDetails(ref) }
        }
        router.post("/v1/memory/pages/:ref/rename") { [self] request, context in
            let ref = Self.parameter(context, "ref")
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try $0.renameMemoryPage(ref, body) }
        }
        router.post("/v1/memory/pages/:ref/merge") { [self] request, context in
            let ref = Self.parameter(context, "ref")
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try $0.mergeMemoryPages(ref, body) }
        }
        router.post("/v1/memory/facts/:ref/edit") { [self] request, context in
            let ref = Self.parameter(context, "ref")
            let body = try await Self.object(request, context)
            return await self.phoneFour(context) { api, _ in try RemoteMemory(api: api).editFact(ref, body) }
        }
        router.post("/v1/memory/user/remove") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try $0.removeFromMemoryUser(body) }
        }
        router.post("/v1/memory/cleanup") { [self] _, context in await self.desktopHost(context) { try await $0.memoryCleanup() } }
        router.post("/v1/memory/cleanup/apply") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try $0.memoryCleanup(id: body, apply: true) }
        }
        router.post("/v1/memory/cleanup/skip") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try $0.memoryCleanup(id: body, apply: false) }
        }
        router.get("/v1/memory/export") { [self] _, context in await self.desktopHost(context) { try $0.exportMemory() } }
        router.post("/v1/memory/forget-all") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try $0.forgetAllMemory(body) }
        }
        router.post("/v1/journal/:day/regenerate") { [self] _, context in
            let day = Self.parameter(context, "day")
            return await self.desktopHost(context) { try await $0.regenerateJournalDay(day) }
        }
        router.post("/v1/journal/clear") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try $0.clearJournal(body) }
        }
        router.post("/v1/screen/captures/delete") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try $0.deleteCaptures(body) }
        }
        router.post("/v1/screen/resume") { [self] _, context in await self.desktopHost(context) { try $0.resumeScreen() } }
        // Text a desktop app on another computer read on its own screen. The label is this server's record of the paired device.
        router.post("/v1/screen/captures") { [self] request, context in
            let body = try await Self.object(request, context)
            guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
            guard RemoteDesktopHost.isLocalDesktop(device, local: context.local) else { return await self.desktopHost(context) { try $0.requireDesktop(); return [:] } }
            switch self.service.authorizeScreenIngest(device) {
            case .limited(let seconds): return Self.limited(seconds)
            case .forbidden: return Self.error(403, "forbidden", "forbidden")
            case .allowed: break
            }
            return await self.desktopHost(context) { try await $0.ingestScreenCaptures(body, device: device.name, deviceID: device.id) }
        }
        router.post("/v1/inbox/review") { [self] _, context in
            await self.desktopHost(context) { host in
                guard host.desktop else { throw RemoteDesktopHost.desktopOnly() }
                guard let review = self.reviewInbox else { throw RemoteDesktopHost.unavailable("the inbox review") }
                review()
                return ["started": true]
            }
        }
        // The Mac's Test connection: one second of a quiet tone sent to the saved voice server. The key is read from the secret store and
        // is in neither the answer nor a log line.
        router.get("/v1/settings/voices") { [self] _, context in await self.desktopHost(context) { try await $0.voiceVoices() } }
        router.post("/v1/settings/voice-preview") { [self] _, context in await self.desktopHost(context) { try await $0.voicePreview() } }
        router.get("/v1/voice/words") { [self] _, context in await self.desktopHost(context) { try $0.wordList() } }
        router.post("/v1/voice/words") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try $0.addWord(body) }
        }
        router.patch("/v1/voice/words/:id") { [self] request, context in
            let id = Self.parameter(context, "id")
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try $0.updateWord(id, body) }
        }
        router.delete("/v1/voice/words/:id") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.desktopHost(context) { try $0.removeWord(id) }
        }
        router.get("/v1/onboarding/agent-models") { [self] request, context in
            let agent = Self.query(request)["agent"]?.first ?? ""
            return await self.desktopHost(context) { try await $0.onboardingAgentModels(agent: agent) }
        }
        router.get("/v1/onboarding/builtin-agent") { [self] _, context in await self.desktopHost(context) { try $0.builtinAgentState() } }
        router.post("/v1/onboarding/builtin-agent/install") { [self] _, context in await self.desktopHost(context) { try $0.builtinAgentInstall() } }
        router.put("/v1/onboarding/builtin-agent/key") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try $0.builtinAgentSaveKey(body) }
        }
        router.get("/v1/onboarding/pet") { [self] _, context in await self.desktopHost(context) { try $0.onboardingPetState() } }
        router.post("/v1/onboarding/pet") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try $0.onboardingPetStart(body) }
        }
        router.get("/v1/settings/speech-models") { [self] _, context in await self.desktopHost(context) { try $0.speechModelsState() } }
        router.post("/v1/settings/speech-models/download") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try $0.speechModelsDownload(body) }
        }
        router.post("/v1/settings/speech-models/cancel") { [self] _, context in await self.desktopHost(context) { try $0.speechModelsCancel() } }
        router.post("/v1/settings/speech-models/remove") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try await $0.speechModelsRemove(body) }
        }
        router.post("/v1/settings/speech-models/warm-up") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try await $0.speechModelsWarmUp(body) }
        }
        router.get("/v1/settings/models") { [self] _, context in await self.desktopHost(context) { try $0.modelsState() } }
        router.post("/v1/settings/models/download") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try $0.modelsDownload(body) }
        }
        router.post("/v1/settings/models/cancel") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try $0.modelsCancel(body) }
        }
        router.post("/v1/settings/models/delete") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try await $0.modelsDelete(body) }
        }
        router.post("/v1/settings/models/use") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try await $0.modelsUse(body) }
        }
        router.get("/v1/settings/telegram") { [self] _, context in await self.desktopHost(context) { try $0.telegramState() } }
        router.put("/v1/settings/telegram/token") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try $0.telegramSaveToken(body) }
        }
        router.post("/v1/settings/telegram/test") { [self] _, context in await self.desktopHost(context) { try await $0.telegramTest() } }
        router.post("/v1/settings/telegram/pending/:id/allow") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.desktopHost(context) { try $0.telegramDecide(id, allow: true) }
        }
        router.post("/v1/settings/telegram/pending/:id/deny") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.desktopHost(context) { try $0.telegramDecide(id, allow: false) }
        }
        router.post("/v1/settings/telegram/users") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try $0.telegramAddUser(body) }
        }
        router.delete("/v1/settings/telegram/users/:id") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.desktopHost(context) { try $0.telegramRemoveUser(id) }
        }
        router.post("/v1/settings/voice-test") { [self] _, context in
            await self.desktopHost(context) { host in
                guard host.desktop else { throw RemoteDesktopHost.desktopOnly() }
                let voice = host.api.settings.config.voice
                let key = self.secrets.flatMap { self.voiceKey(in: $0).load() }
                let problem = await VoiceAPICheck().run(baseURL: voice.baseUrl, model: voice.model, apiKey: key)
                return problem.map { ["ok": false, "message": $0] } ?? ["ok": true, "message": "Connected. The server accepted the test clip."]
            }
        }
        router.get("/v1/writing-style") { [self] _, context in await self.desktopHost(context) { $0.writingRules() } }
        router.get("/v1/writing-style/drafts") { [self] _, context in await self.desktopHost(context) { try $0.writingDrafts() } }
        router.post("/v1/writing-style") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try $0.addWritingRule(body) }
        }
        router.patch("/v1/writing-style/:id") { [self] request, context in
            let id = Self.parameter(context, "id")
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try $0.patchWritingRule(id, body) }
        }
        router.delete("/v1/writing-style/:id") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.desktopHost(context) { try $0.deleteWritingRule(id) }
        }
    }

    private func addConnectionRoutes(to router: Router) {
        router.get("/v1/connections") { [self] request, context in
            let check = Self.query(request)["check"]?.first == "1"
            return await self.connectionsCall(context) { try await $0.status(check: check) }
        }
        router.post("/v1/connections/apps/:slug/connect") { [self] request, context in
            let slug = Self.parameter(context, "slug")
            let body = try await Self.object(request, context)
            return await self.connectionsCall(context) { try await $0.connect(slug, body) }
        }
        // The desktop app on another computer hands over the address its browser was sent to (`RemoteRedirects`). The answer never repeats it.
        router.post("/v1/redirects/:id") { [self] request, context in
            let id = Self.parameter(context, "id")
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { host in
                guard host.desktop else { throw RemoteDesktopHost.desktopOnly() }
                try self.redirects.finish(id: id, device: context.device?.id ?? "", url: body["url"] as? String)
                return [:]
            }
        }
        router.get("/v1/connections/sign-ins/:id") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.connectionsCall(context) { try $0.signIn(id) }
        }
        router.delete("/v1/connections/sign-ins/:id") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.connectionsCall(context) { try $0.cancelSignIn(id) }
        }
        router.post("/v1/connections/custom/test") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.connectionsCall(context) { try await $0.test(body) }
        }
        router.post("/v1/connections/custom") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.connectionsCall(context) { try await $0.add(body) }
        }
        router.put("/v1/connections/custom/:id") { [self] request, context in
            let id = Self.parameter(context, "id")
            let body = try await Self.object(request, context)
            return await self.connectionsCall(context) { try $0.update(id, body) }
        }
        router.patch("/v1/connections/:id") { [self] request, context in
            let id = Self.parameter(context, "id")
            let body = try await Self.object(request, context)
            return await self.connectionsCall(context) { try $0.setEnabled(id, body) }
        }
        router.delete("/v1/connections/:id") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.connectionsCall(context) { try await $0.remove(id) }
        }
    }

    /// What the desktop app that started this server may ask of it (`RemoteServerControl`). Nil outside `IronPetHost`.
    package var serverControl: RemoteServerControl.Hooks?

    private func addServerControlRoutes(to router: Router) {
        router.get("/v1/server") { [self] _, context in
            await self.serverControlCall(context, status: 200) { try await $0.info() }
        }
        router.post("/v1/server/quit") { [self] _, context in
            await self.serverControlCall(context, status: 202) { try $0.quit() }
        }
    }

    private nonisolated func serverControlCall(_ context: RemoteContext, status: Int, _ body: @MainActor (RemoteServerControl) async throws -> [String: Any]) async -> Response {
        guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
        return await Self.reply(status) {
            try await body(RemoteServerControl(hooks: self.serverControl, sameMachine: RemoteDesktopHost.isSameMachineDesktop(device, local: context.local)))
        }
    }

    private func connectionsCall(_ context: RemoteContext, _ body: @MainActor (RemoteConnections) async throws -> [String: Any]) async -> Response {
        guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
        let remote = RemoteConnections(connections: connections, desktop: RemoteDesktopHost.isLocalDesktop(device, local: context.local),
                                       sameMachine: RemoteDesktopHost.isSameMachineDesktop(device, local: context.local), signIns: signIns,
                                       redirect: composioRedirect, redirects: redirects, device: device.id)
        do { return Self.json(200, try await body(remote)) } catch { return Self.errorResponse(RemoteFailure(error)) }
    }

    private func composioCall(_ context: RemoteContext, _ body: @MainActor (RemoteComposio) async throws -> [String: Any]) async -> Response {
        guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
        do { return Self.json(200, try await body(RemoteComposio(composio: composio, desktop: RemoteDesktopHost.isLocalDesktop(device, local: context.local),
                                                                sameMachine: RemoteDesktopHost.isSameMachineDesktop(device, local: context.local), redirect: composioRedirect,
                                                                redirects: redirects, device: device.id))) } catch {
            return Self.errorResponse(RemoteFailure(error))
        }
    }

    /// The host helper for one request: `desktop` is the rule of every desktop-only route, `sameMachine` the rule of the routes that stay on
    /// this computer. The device is the one the gate read from the store for this request, so a scope taken back applies at once.
    @MainActor private func host(for device: RemoteDevice, _ context: RemoteContext) -> RemoteDesktopHost {
        RemoteDesktopHost(api: api, desktop: RemoteDesktopHost.isLocalDesktop(device, local: context.local),
                          sameMachine: RemoteDesktopHost.isSameMachineDesktop(device, local: context.local))
    }

    /// The voice key of this server: the one picked in Settings, API keys, or the older item while it has not moved.
    @MainActor func voiceKey(in store: any SecretStore) -> VoiceKey { VoiceKey(store: store, keys: api.apiKeys) }

    nonisolated func desktopHost(_ context: RemoteContext, _ body: @MainActor (RemoteDesktopHost) async throws -> [String: Any]) async -> Response {
        guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
        return await Self.reply(200) { try await body(self.host(for: device, context)) }
    }

    /// The tools this Mac serves to a paired device. They run under the Mac's own rules, and an approval goes back to the asking device.
    private func addToolRoutes(to router: Router) {
        router.get("/v1/tools") { [self] request, context in
            let scope = Self.query(request)["scope"]?.first
            return await self.tools(context) { tools, device in RemoteTools.Reply(status: 200, body: tools.list(scope: scope, device: device)) }
        }
        router.post("/v1/tools/call") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.tools(context) { try await $0.call(device: $1, body) }
        }
        router.post("/v1/tools/approvals/:id") { [self] request, context in
            let id = Self.parameter(context, "id")
            let body = try await Self.object(request, context)
            return await self.tools(context) { try await $0.decide(device: $1, id: id, body) }
        }
    }

    /// The commands paired Macs run here. A revoked device, a switch turned off, and a stopped server end them.
    package let shell = RemoteShell()

    @MainActor private lazy var remoteTools = RemoteTools(
        api: api, macName: { [service] in service.hostName() }, macNode: { [service] in service.store.nodeID },
        toolLog: { [service] row in service.store.logTool(row) },
        toolLogExit: { [service] device, run, code in service.store.logToolExit(deviceID: device, runID: run, exitCode: code) }, shell: shell)

    private func tools(_ context: RemoteContext, _ body: @MainActor (RemoteTools, RemoteDevice) async throws -> RemoteTools.Reply) async -> Response {
        guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
        do {
            let reply = try await MainActor.run { remoteTools }
            let answer = try await body(reply, device)
            return Self.json(answer.status, answer.body)
        } catch { return Self.errorResponse(RemoteFailure(error)) }
    }

    /// Runs a phase 4 call on the main actor with the API and the calling device's id.
    private nonisolated func phoneFour(_ context: RemoteContext, status: Int = 200, _ body: @MainActor (IronPetAPI, RemoteDevice) async throws -> [String: Any]) async -> Response {
        guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
        return await Self.reply(status) { try await body(self.api, device) }
    }

    /// `phoneFour` for a reply that is a value: the main actor builds it and the encoder runs after the hop, once, off the main thread.
    private nonisolated func phoneFourEncoded<T: Encodable & Sendable>(_ context: RemoteContext, status: Int = 200,
                                                                       _ body: @MainActor (IronPetAPI, RemoteDevice) async throws -> T) async -> Response {
        guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
        do {
            let value = try await Self.onMain { try await body(self.api, device) }
            return Self.json(status, try Self.encode(value))
        } catch { return Self.errorResponse(RemoteFailure(error)) }
    }

    /// A reply `[String: Any]` the main actor built. It is not `Sendable`, but the main actor does not touch it again once it is returned.
    private struct Built: @unchecked Sendable { let value: [String: Any] }

    /// Runs `work` on the main actor and encodes what it returns after the hop, so the JSON of a reply never runs there.
    nonisolated static func reply(_ status: Int, _ work: @MainActor () async throws -> [String: Any]) async -> Response {
        do {
            let built = try await onMain { Built(value: try await work()) }
            return json(status, built.value)
        } catch { return errorResponse(RemoteFailure(error)) }
    }

    private nonisolated static func onMain<T>(_ work: @MainActor () async throws -> T) async throws -> T {
        @MainActor func run() async throws -> T { try await work() }
        return try await run()
    }

    /// Called inside `encode`, so a test can tell which thread the encoder runs on.
    nonisolated(unsafe) static var onEncode: (@Sendable () -> Void)?

    /// The wire JSON of `value`: keys sorted, slashes unescaped, dates as `WireJSON` writes them.
    nonisolated static func encode<T: Encodable>(_ value: T) throws -> Data {
        onEncode?()
        return try WireJSON.makeEncoder().encode(value)
    }

    /// The `limit` query value of a paged chat read, clamped to 1...200. Nil when the request names none.
    nonisolated private static func pageLimit(_ query: [String: [String]]) -> Int? {
        RemoteChat.clampLimit(query["limit"]?.first)
    }

    /// The shared chat and uploads (phase 3).
    private func addChatRoutes(to router: Router) {
        router.get("/v1/chat/current") { [self] request, context in
            // `limit` and `before` page the thread (newest first, then older). Without `limit` the whole thread comes back.
            let query = Self.query(request)
            let limit = Self.pageLimit(query)
            let before = query["before"]?.first
            // `after` is the `seq` of an earlier answer and `epoch` the launch it came from: only what changed since comes back.
            let after = query["after"]?.first.flatMap { Int($0) }
            let epoch = query["epoch"]?.first
            return await self.chatCurrent(request, context, limit: limit, before: before, after: after, epoch: epoch)
        }
        router.get("/v1/chat/messages/:id") { [self] request, context in
            let id = Self.parameter(context, "id")
            return await self.chat(context, request) { try await $0.message(id) }
        }
        // The image of an attachment message, as raw bytes. Per device like every other chat route: no device, no bytes.
        router.get("/v1/chat/messages/:id/file") { [self] request, context in
            let id = Self.parameter(context, "id")
            return await self.chatFile(id, context)
        }
        // A preview of a file a reply named, any file the Mac user can read except keys and `.env` files. The path is in the query, which no log keeps.
        router.get("/v1/files/preview") { [self] request, context in
            let query = Self.query(request)
            return await self.filePreview(query["path"]?.first ?? "", agentId: query["agentId"]?.first, range: request.headers[.range], context)
        }
        // The entries of a folder, with the refusals of the preview.
        router.get("/v1/files/list") { [self] request, context in
            let query = Self.query(request)
            return await self.folderListing(query["path"]?.first ?? "", agentId: query["agentId"]?.first, context)
        }
        router.get("/v1/chat/threads") { [self] request, context in
            let agent = Self.query(request)["agentId"]?.first
            return await self.chat(context, request) { try await $0.threads(agentId: agent) }
        }
        router.get("/v1/chat/threads/:id") { [self] request, context in
            let id = Self.parameter(context, "id")
            // The same `limit` and `before` as `/v1/chat/current`: a thread comes back a page at a time.
            let query = Self.query(request)
            let limit = Self.pageLimit(query), before = query["before"]?.first
            return await self.chat(context, request) { try await $0.thread(id, limit: limit, before: before) }
        }
        // Find over the whole chat, or over the saved thread in `thread`, counted from the store: the phone holds only a page of it.
        router.get("/v1/chat/find") { [self] request, context in
            let query = Self.query(request)
            let text = query["q"]?.first ?? "", thread = query["thread"]?.first
            return await self.chat(context, request) { await $0.find(query: text, thread: thread) }
        }
        // The messages from a few above `through` up to `before`, so a phone that holds the newest page can show an old match.
        router.get("/v1/chat/around") { [self] request, context in
            let query = Self.query(request)
            let through = query["through"]?.first ?? "", before = query["before"]?.first ?? "", thread = query["thread"]?.first
            return await self.chat(context, request) { await $0.around(through: through, before: before, thread: thread) }
        }
        router.post("/v1/chat/current/messages") { [self] request, context in
            HopLog.mark("mac.receive")
            let body = try await Self.object(request, context)
            let sends = self.sends
            // A phone that sends a client id gets the same dedupe as on the socket, so a retry over HTTPS after a lost ack creates nothing.
            let response = await self.chat(context, request) {
                guard let clientID = body["client_id"] as? String else { return try await $0.send(body) }
                return ["outcome": try await $0.send(clientID: clientID, body, ledger: sends).outcome]
            }
            HopLog.mark("mac.transcript")
            return response
        }
        // Sync step 4: a message into a session by id. A session that is not open is opened first, so a running turn answers 409 and
        // the device sends again. A session another device runs is 403.
        router.post("/v1/chat/threads/:id/messages") { [self] request, context in
            let id = Self.parameter(context, "id")
            let body = try await Self.object(request, context)
            let sends = self.sends
            return await self.session(id, context) { try await $0.send(into: id, body, ledger: sends) }
        }
        // The image of a message in a session this Mac runs, as raw bytes.
        router.get("/v1/chat/threads/:id/items/:item/file") { [self] request, context in
            let id = Self.parameter(context, "id"), item = Self.parameter(context, "item")
            return await self.sessionFile(id, item: item, context)
        }
        // A click on a widget a message carries. The Mac runs the widget's script and answers with the widget as it is now.
        router.post("/v1/chat/threads/:id/items/:item/widget/click") { [self] request, context in
            let id = Self.parameter(context, "id"), item = Self.parameter(context, "item")
            let body = try await Self.object(request, context)
            return await self.session(id, context) { try await $0.widgetClick(thread: id, item: item, body) }
        }
        router.post("/v1/chat/current/stop") { [self] request, context in await self.chat(context, request) { await $0.stop() } }
        router.post("/v1/chat/background/clear") { [self] request, context in await self.chat(context, request) { await $0.clearFinishedBackground() } }
        router.post("/v1/chat/background/:id/stop") { [self] request, context in
            let id = Self.parameter(context, "id")
            return await self.chat(context, request) { await $0.stopBackground(id) }
        }
        router.post("/v1/chat/open/:id") { [self] request, context in
            let id = Self.parameter(context, "id")
            return await self.chat(context, request) { try await $0.open(id) }
        }
        router.patch("/v1/chat/options") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.chat(context, request) { try await $0.setOptions(body) }
        }
        router.post("/v1/chat/runtime") { [self] request, context in
            let body = try await Self.object(request, context)
            let desktop = RemoteDesktopHost.isLocalDesktop(context.device, local: context.local)
            return await self.chat(context, request) { try await $0.runtime(body, desktop: desktop) }
        }
        router.post("/v1/chat/new") { [self] request, context in await self.chat(context, request) { try await $0.newChat() } }
        router.post("/v1/chat/approvals/:id") { [self] request, context in
            let id = Self.parameter(context, "id")
            let body = try await Self.object(request, context)
            return await self.chat(context, request) { try await $0.decide(id, body) }
        }
        router.post("/v1/chat/forms/:id") { [self] request, context in
            let id = Self.parameter(context, "id")
            let body = try await Self.object(request, context)
            return await self.chat(context, request) { try await $0.answer(id, body) }
        }
        router.post("/v1/chat/forms/:id/submit") { [self] request, context in
            let id = Self.parameter(context, "id")
            let body = try await Self.object(request, context)
            return await self.chat(context, request) { try await $0.submit(id, body) }
        }
        router.post("/v1/chat/forms/:id/skip") { [self] request, context in
            let id = Self.parameter(context, "id")
            return await self.chat(context, request) { try await $0.skip(id) }
        }
        // One photo or file as the raw body. `X-File-Name` is its name, percent encoded. Only this route may carry 20 MiB.
        router.post("/v1/uploads") { [self] request, context in
            guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
            let buffer = try await request.body.collect(upTo: RemoteUploads.maxBytes)
            guard buffer.readableBytes > 0 else { return Self.error(400, "invalid", "the upload is empty") }
            let data = Data(buffer.readableBytesView)
            let raw = request.headers[.init("X-File-Name")!] ?? ""
            let name = raw.removingPercentEncoding ?? raw
            do {
                let saved = try await self.uploads.save(data, fileName: name, device: device.id)
                return Self.json(201, ["id": saved.id, "file_name": saved.name, "stored_name": saved.stored, "bytes": data.count])
            } catch {
                return Self.errorResponse(RemoteFailure(error))
            }
        }
    }

    /// The chat as JSON. The ETag names the chat event count and the page asked for, so a phone that sends the ETag it saved gets 304 and
    /// no body when the chat has not changed, and the Mac builds nothing for it. A changed chat is copied on the main actor, which is cheap,
    /// then paged, serialised and sent from a background task, so a long chat does not hold up the other routes. `no-cache` makes every
    /// client check again.
    private func chatCurrent(_ request: Request, _ context: RemoteContext, limit: Int?, before: String?, after: Int?, epoch: String?) async -> Response {
        guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
        let chat: RemoteChat
        do { chat = try RemoteChat(api: api, device: device.id, uploads: uploads, agentId: Self.query(request)["agentId"]?.first) } catch {
            return Self.errorResponse(RemoteFailure(error))
        }
        let etag = "\"\(chat.version(limit: limit, before: before))\""
        var headers: HTTPFields = [.cacheControl: "no-cache", .eTag: etag]
        if request.headers[.ifNoneMatch] == etag { return Response(status: .notModified, headers: headers) }
        let snapshot = chat.snapshot()
        let sync = chat.sync(after: after, epoch: epoch)
        let bytes = await Task.detached(priority: .userInitiated) { RemoteChat.body(snapshot, limit: limit, before: before, sync: sync) }.value
        headers[.contentType] = "application/json; charset=utf-8"
        return Response(status: .ok, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: bytes)))
    }

    /// A chat call. The query parameter `agentId` names the agent whose chat it is about, and agent 1 when it is left out.
    private nonisolated func chat(_ context: RemoteContext, _ request: Request, status: Int = 200, _ body: @MainActor (RemoteChat) async throws -> [String: Any]) async -> Response {
        guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
        let agent = Self.query(request)["agentId"]?.first
        return await Self.reply(status) {
            try await body(try RemoteChat(api: self.api, device: device.id, uploads: self.uploads, agentId: agent, sender: Self.sender(device)))
        }
    }

    /// A chat call about the session `id`, on the chat of the agent that owns it. A session this Mac does not run is 403 `read_only`.
    private nonisolated func session(_ id: String, _ context: RemoteContext, _ body: @MainActor (RemoteChat) async throws -> [String: Any]) async -> Response {
        guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
        return await Self.reply(200) {
            try await body(try RemoteChat(api: self.api, device: device.id, uploads: self.uploads, thread: id, sender: Self.sender(device)))
        }
    }

    /// The calling device as the sender stamped on its chat messages.
    nonisolated static func sender(_ device: RemoteDevice) -> ChatSender {
        ChatSender(device: device.id, kind: device.kind.rawValue, name: device.name)
    }

    /// Pet, bubbles, agents, alerts, today and assets (phase 2).
    private func addResourceRoutes(to router: Router) {
        router.get("/v1/pet") { [self] _, context in await self.resources(context) { await $0.pet() } }
        router.post("/v1/pet/tricks/:name") { [self] request, context in
            let name = Self.parameter(context, "name")
            let agent = Self.query(request)["agentId"]?.first
            return await self.resources(context) { try $0.trick(name, agentId: agent) }
        }
        // A desktop app says whether it shows the pet. Only then does a trick sent to a server without a pet window play.
        router.post("/v1/pet/shown") { [self] request, context in
            let body = try await Self.object(request, context)
            guard let shown = body["shown"] as? Bool else { throw RemoteFailure.invalid("shown must be true or false") }
            let agents = body["agent_ids"] as? [String]
            return await self.resources(context) { $0.petShown(shown, agents: agents) }
        }
        router.get("/v1/bubbles") { [self] _, context in await self.resources(context) { $0.bubbles(desktop: RemoteDesktopHost.isLocalDesktop(context.device, local: context.local)) } }
        router.post("/v1/bubbles/:id/actions/:action") { [self] _, context in
            let id = Self.parameter(context, "id"), action = Self.parameter(context, "action")
            return await self.resources(context) { try $0.press(bubble: id, action: action, desktop: RemoteDesktopHost.isLocalDesktop(context.device, local: context.local)) }
        }
        router.get("/v1/agents") { [self] request, context in
            let agent = Self.query(request)["agentId"]?.first
            return await self.resources(context) { try $0.agents(agentId: agent) }
        }
        router.get("/v1/agents/:id") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.resources(context) { try $0.agent(id) }
        }
        router.post("/v1/agents/:id/acknowledge") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.resources(context) { try $0.acknowledge(id) }
        }
        router.post("/v1/agents/:id/ask") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.resources(context) { try await $0.askAboutAgent(id) }
        }
        router.get("/v1/agent-records") { [self] _, context in await self.resources(context) { try $0.agentRecords() } }
        router.get("/v1/agent-records/:id") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.resources(context) { try $0.agentRecord(id) }
        }
        router.get("/v1/records/:id") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.resources(context) { try await $0.record(id) }
        }
        router.post("/v1/agent-records") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.resources(context) { try $0.createAgentRecord(body) }
        }
        router.patch("/v1/agent-records/:id") { [self] request, context in
            let id = Self.parameter(context, "id")
            let body = try await Self.object(request, context)
            return await self.resources(context) { try $0.updateAgentRecord(id, body) }
        }
        router.delete("/v1/agent-records/:id") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.resources(context) { try $0.deleteAgentRecord(id) }
        }
        router.get("/v1/alerts") { [self] _, context in await self.resources(context) { $0.alerts() } }
        router.post("/v1/alerts/dismiss-all") { [self] _, context in await self.resources(context) { $0.dismissAllAlerts() } }
        router.post("/v1/alerts/:id/dismiss") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.resources(context) { try $0.dismissAlert(id) }
        }
        router.post("/v1/alerts/:id/ask") { [self] _, context in
            let id = Self.parameter(context, "id")
            return await self.resources(context) { try await $0.askAboutAlert(id) }
        }
        router.get("/v1/today") { [self] request, context in
            let kind = Self.query(request)["kind"]?.first
            return await self.resources(context) { try $0.today(kind: kind) }
        }
        router.get("/v1/assets/manifest") { [self] _, context in await self.resources(context) { await $0.manifest() } }
        router.get("/v1/assets/:sha256") { [self] request, context in
            let hash = Self.parameter(context, "sha256").lowercased()
            return await self.asset(hash, request: request, context)
        }
    }

    /// A file by content hash. The hash is its name for good, so the answer is cacheable for a year and a repeat request with the same
    /// `If-None-Match` gets 304.
    private func asset(_ hash: String, request: Request, _ context: RemoteContext) async -> Response {
        guard context.device != nil else { return Self.error(401, "unauthorized", "unauthorized") }
        let etag = "\"\(hash)\""
        do {
            let found = try await RemoteResources(api: api, device: context.device?.id ?? "").asset(sha256: hash)
            var headers: HTTPFields = [.cacheControl: "private, max-age=31536000, immutable", .eTag: etag]
            if request.headers[.ifNoneMatch] == etag { return Response(status: .notModified, headers: headers) }
            headers[.contentType] = found.contentType
            return Response(status: .ok, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: found.data)))
        } catch {
            return Self.errorResponse(RemoteFailure(error))
        }
    }

    /// An attachment image of the open chat. `no-store`, because the chat can be cleared and the file can be deleted on the Mac.
    private func chatFile(_ id: String, _ context: RemoteContext) async -> Response {
        guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
        do {
            let found = try await RemoteChat(api: api, device: device.id, uploads: uploads).file(id)
            let headers: HTTPFields = [.cacheControl: "no-store", .contentType: found.contentType]
            return Response(status: .ok, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: found.data)))
        } catch {
            return Self.errorResponse(RemoteFailure(error))
        }
    }

    /// The image of a message in a session this Mac runs. `no-store`, as for the open chat.
    private func sessionFile(_ id: String, item: String, _ context: RemoteContext) async -> Response {
        guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
        do {
            let found = try await RemoteChat(api: api, device: device.id, uploads: uploads, thread: id).file(thread: id, item: item)
            let headers: HTTPFields = [.cacheControl: "no-store", .contentType: found.contentType]
            return Response(status: .ok, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: found.data)))
        } catch {
            return Self.errorResponse(RemoteFailure(error))
        }
    }

    private func filePreview(_ path: String, agentId: String?, range: String?, _ context: RemoteContext) async -> Response {
        guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
        do {
            let found = try await RemoteChat(api: api, device: device.id, uploads: uploads, agentId: agentId).filePreview(path: path, rangeHeader: range)
            var headers: HTTPFields = [.cacheControl: "no-store", .contentType: found.contentType]
            if found.truncated, let name = HTTPField.Name("X-Ironpet-Truncated") { headers[name] = "1" }
            if let part = found.byteRange {
                headers[.acceptRanges] = "bytes"
                headers[.contentRange] = part.header
                return Response(status: .partialContent, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: found.data)))
            }
            return Response(status: .ok, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: found.data)))
        } catch {
            return Self.errorResponse(RemoteFailure(error))
        }
    }

    private func folderListing(_ path: String, agentId: String?, _ context: RemoteContext) async -> Response {
        guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
        do {
            let listing = try await RemoteChat(api: api, device: device.id, uploads: uploads, agentId: agentId).folderListing(path: path)
            let entries: [[String: Any]] = listing.entries.map { entry in
                var item: [String: Any] = ["name": entry.name, "kind": entry.isFolder ? "folder" : "file"]
                if let size = entry.size { item["size"] = size }
                if let modified = entry.modified { item["modified"] = modified.timeIntervalSince1970 }
                return item
            }
            return Self.json(200, ["path": listing.path, "entries": entries])
        } catch {
            return Self.errorResponse(RemoteFailure(error))
        }
    }

    /// Runs a call on `IronPetAPI` on the main actor and turns its result or error into a response.
    private nonisolated func resources(_ context: RemoteContext, status: Int = 200, _ body: @MainActor (RemoteResources) async throws -> [String: Any]) async -> Response {
        guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
        return await Self.reply(status) { try await body(RemoteResources(api: self.api, device: device.id, sender: Self.sender(device))) }
    }

    /// Runs an inbox call on the main actor, as every other client of `IronPetAPI` does, and turns its result or error into a response.
    private nonisolated func call(_ context: RemoteContext, status: Int = 200, _ body: @MainActor (RemoteTasks) throws -> [String: Any]) async throws -> Response {
        guard context.device != nil else { return Self.error(401, "unauthorized", "unauthorized") }
        return await Self.reply(status) { try body(RemoteTasks(api: self.api)) }
    }

    private nonisolated func callAsync(_ context: RemoteContext, status: Int = 200, _ body: @MainActor (RemoteTasks) async throws -> [String: Any]) async throws -> Response {
        guard context.device != nil else { return Self.error(401, "unauthorized", "unauthorized") }
        return await Self.reply(status) { try await body(RemoteTasks(api: self.api)) }
    }

    // MARK: Event socket

    private func addEventSocket(to router: Router) {
        let service = service
        let api = api
        let rpc = rpc
        let uploads = uploads, sends = sends
        let interval = itemInterval
        router.ws("/v1/events", shouldUpgrade: { request, _ in
            // The same checks as REST, without counting a failure: a refused upgrade falls through to the REST router, which counts it once.
            Self.upgradeDecision(service: service, request: request, route: "/v1/events", kind: nil)
        }) { inbound, outbound, context in
            let request = context.request
            guard case .device(let device) = service.authenticate(authorization: request.headers[.authorization], origin: nil, count: false) else { return }
            let since = request.uri.queryParameters["since"].flatMap { Int($0) }
            // The `epoch` of the Mac launch that numbered `since`. A phone that kept `since` across its own restart sends it.
            let sinceEpoch = request.uri.queryParameters["epoch"].map(String.init)
            let (frames, send) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(2000))
            guard let socket = service.openSocket(device: device.id, close: { send.finish() }) else { return }
            defer { service.socketClosed(socket) }
            // The pets this client said it shows stop counting when its socket closes.
            await MainActor.run { api.pet.socketOpened(device: device.id) }
            defer { Task { @MainActor in api.pet.socketClosed(device: device.id) } }
            // An open event socket is a connected phone: it is a session until the socket closes.
            let connection = await MainActor.run { () -> RPCConnection in
                let session = api.clients.connect(deviceID: device.id, name: device.name, kind: .ios, connection: .remote)
                return RPCConnection(deviceID: device.id, name: device.name, kind: .ios, connection: .remote, sessionID: session.id)
            }
            defer { Task { @MainActor in if let id = connection.sessionID { api.clients.disconnect(id) } } }
            let (subscription, throttle) = await MainActor.run { () -> (APIEventBus.Subscription, RemoteEventThrottle) in
                let bus = api.events
                send.yield(Self.text(["kind": "hello", "seq": bus.lastSeq, "epoch": bus.epoch, "capabilities": Self.socketCapabilities]))
                let missed = since.map { bus.replay(after: $0) }
                // A `seq` from another launch of the Mac is outside this numbering, whatever its value.
                let gap = (missed?.gap ?? false) || (since != nil && sinceEpoch != nil && sinceEpoch != bus.epoch)
                // A streamed reply changes one message many times a second. The phone reads it again on each event, so it gets at most
                // one `chat.item` per message per interval, and the last one after the stream pauses. Each carries the message text as it is at that moment.
                let emit: (APIEvent) -> Void = {
                    if $0.kind == .chatItem { HopLog.mark("mac.push") }
                    var frame = Self.describe($0)
                    // The changed message rides along, so the phone does not read it again. An older phone ignores the key.
                    if $0.kind == .chatItem, let id = $0.id.flatMap(UUID.init(uuidString:)), let item = (try? api.chat(for: $0.agentId))?.currentItem(id),
                       let inline = RemoteChat.inlineJSON(item) { frame["item"] = inline }
                    send.yield(Self.text(frame))
                }
                let throttle = RemoteEventThrottle(interval: interval, deliver: emit)
                if let since {
                    if gap {
                        Self.resumeLog.info("events resume_from=\(since) too_old=true")
                        send.yield(Self.text(["kind": "resync", "seq": bus.lastSeq]))
                    } else if let missed {
                        // The replay skips the throttle, so every missed event is on the wire, in order, before `resumed` and the live stream.
                        for event in missed.events { emit(event) }
                        Self.resumeLog.info("events resume_from=\(since) replayed=\(missed.events.count)")
                        send.yield(Self.text(["kind": "resumed", "seq": bus.lastSeq, "replayed": missed.events.count]))
                    }
                }
                return (bus.subscribe { throttle.push($0) }, throttle)
            }
            defer { Task { @MainActor in subscription.cancel(); throttle.cancel() } }
            // Reading keeps the library answering pings. A close from the device or a revoke ends the stream and with it the socket.
            // The one request a socket takes is `session.hello`. Anything else gets "method not found" from the dispatcher.
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    do {
                        for try await message in inbound.messages(maxSize: Self.maxSocketMessage) {
                            guard case .text(let text) = message else { continue }
                            if let frame = Self.chatSendFrame(text) {
                                // The send runs on its own task, so one slow message does not hold up the next frame or a ping.
                                Task { send.yield(await Self.answer(frame, api: api, device: device, uploads: uploads, sends: sends)) }
                                continue
                            }
                            let reply = await rpc.handle(line: Data(text.utf8), connection: connection, allowed: ["session.hello"])
                            send.yield(String(decoding: reply, as: UTF8.self))
                        }
                    } catch {}
                    send.finish()
                }
                group.addTask {
                    for await frame in frames {
                        do { try await outbound.write(.text(frame)) } catch { break }
                    }
                }
                await group.next()
                group.cancelAll()
            }
        }
    }

    /// One line per resume: `events resume_from=K replayed=N`, or `events resume_from=K too_old=true`. It has no device or message text.
    nonisolated static let resumeLog = Log(subsystem: "com.ironpet", category: "remote-resume")

    /// What the hello frame announces. `chat.send` means the socket takes a `chat.send` frame and answers it with `chat.ack`. `events.resume`
    /// means a phone that sent `since` hears `resumed` after the replayed events, or `resync` when the Mac cannot replay.
    nonisolated static let socketCapabilities = ["chat.send", "events.resume"]

    /// The frame when `text` is a `chat.send` frame: `{"kind":"chat.send","client_id","text","reply"?,"spoken"?,"voice_input"?,"agent_id"?,"thread_id"?}`.
    /// `agent_id` names the agent whose open chat takes it, agent 1 when left out. `thread_id` sends it into that session instead, as
    /// `POST /v1/chat/threads/:id/messages` does.
    private nonisolated static func chatSendFrame(_ text: String) -> [String: Any]? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any], object["kind"] as? String == "chat.send" else { return nil }
        return object
    }

    /// The `chat.ack` frame for a sent message, or a `chat.nack` with the reason. Both carry the phone's `client_id`.
    private nonisolated static func answer(_ frame: [String: Any], api: IronPetAPI, device: RemoteDevice, uploads: RemoteUploads, sends: RemoteSendLedger) async -> String {
        let clientID = frame["client_id"] as? String ?? ""
        HopLog.mark("mac.recv")
        var body: [String: Any] = ["text": frame["text"] as? String ?? ""]
        if let reply = frame["reply"] { body["reply"] = reply }
        if frame["spoken"] as? Bool == true { body["spoken"] = true }
        if frame["voice_input"] as? Bool == true { body["voice_input"] = true }
        let agentId = frame["agent_id"] as? String ?? frame["agentId"] as? String
        let thread = frame["thread_id"] as? String
        let sender = Self.sender(device)
        do {
            var object: [String: Any] = ["kind": "chat.ack", "client_id": clientID]
            if let thread {
                body["client_id"] = clientID
                let result = try await MainActor.run { try RemoteChat(api: api, device: device.id, uploads: uploads, thread: thread, sender: sender) }
                    .send(into: thread, body, ledger: sends)
                object["outcome"] = result["outcome"]
                object["thread_id"] = thread
                object["seq"] = await MainActor.run { api.events.lastSeq }
                if let item = result["item_id"] { object["item_id"] = item }
            } else {
                let ack = try await MainActor.run { try RemoteChat(api: api, device: device.id, uploads: uploads, agentId: agentId, sender: sender) }
                    .send(clientID: clientID, body, ledger: sends)
                object["outcome"] = ack.outcome
                object["seq"] = ack.seq
                if let item = ack.itemID { object["item_id"] = item }
            }
            HopLog.mark("mac.ack")
            return text(object)
        } catch {
            let failure = errorResponseParts(error)
            return text(["kind": "chat.nack", "client_id": clientID, "code": failure.code, "message": failure.message])
        }
    }

    private nonisolated static func errorResponseParts(_ error: Error) -> (code: String, message: String) {
        if let failure = error as? RemoteFailure { return (failure.code, failure.message) }
        if let failure = error as? APIError { return ("failed", String(describing: failure)) }
        return ("failed", "internal error")
    }

    // MARK: Voice socket

    /// `/v1/voice`: audio frames from the phone, transcripts and spoken replies from the Mac. `RemoteVoice` holds the rules.
    private func addVoiceSocket(to router: Router) {
        let service = service
        let api = api
        router.ws("/v1/voice", shouldUpgrade: { request, _ in
            Self.upgradeDecision(service: service, request: request, route: "/v1/voice", kind: RemoteService.voiceSocket)
        }) { inbound, outbound, context in
            guard case .device(let device) = service.authenticate(authorization: context.request.headers[.authorization], origin: nil, count: false) else { return }
            let (frames, send) = AsyncStream<RemoteVoice.Output>.makeStream(bufferingPolicy: .unbounded)
            guard let socket = service.openSocket(device: device.id, kind: RemoteService.voiceSocket, close: { send.finish() }) else { return }
            defer { service.socketClosed(socket) }
            let ledger = self.sends
            let voice = await MainActor.run { () -> RemoteVoice in
                let voice = RemoteVoice(api: api, device: device.id, ledger: ledger) { send.yield($0) }
                voice.hop = { HopLog.mark($0) }
                return voice
            }
            defer { Task { @MainActor in voice.close() } }
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    do {
                        for try await message in inbound.messages(maxSize: VoiceWire.frameBytes + 64) {
                            switch message {
                            case .text(let text): await MainActor.run { voice.receive(text: text) }
                            case .binary(let buffer): let data = Data(buffer.readableBytesView); await MainActor.run { voice.receive(binary: data) }
                            }
                        }
                    } catch {}
                    send.finish()
                }
                group.addTask {
                    for await frame in frames {
                        do {
                            switch frame {
                            case .text(let text): try await outbound.write(.text(text))
                            case .binary(let data): try await outbound.write(.binary(ByteBuffer(data: data)))
                            }
                        } catch { break }
                    }
                }
                await group.next()
                group.cancelAll()
            }
        }
    }

    // MARK: Terminal socket

    /// `/v1/terminal`: one pseudo-terminal of a dashboard card. `RemoteTerminal` holds the rules and `MacTerminalProcess` owns the
    /// process; this only moves frames. The socket closing, for any reason, hangs the process up.
    private func addTerminalSocket(to router: Router) {
        let service = service
        let api = api
        let terminalSpawner: TerminalSpawner = { [self] argv, cols, rows, events in self.terminalSpawner(argv, cols, rows, events) }
        router.ws("/v1/terminal", shouldUpgrade: { request, _ in
            Self.upgradeDecision(service: service, request: request, route: "/v1/terminal", kind: RemoteService.terminalSocket)
        }) { inbound, outbound, context in
            guard case .device(let device) = service.authenticate(authorization: context.request.headers[.authorization], origin: nil, count: false) else { return }
            let (frames, send) = AsyncStream<RemoteTerminal.Output>.makeStream(bufferingPolicy: .unbounded)
            guard let socket = service.openSocket(device: device.id, kind: RemoteService.terminalSocket, close: { send.finish() }) else { return }
            let terminal = await MainActor.run {
                RemoteTerminal(approved: { id, command in api.dashboards.terminalAllowed(id, command: command) },
                               spawn: terminalSpawner, send: { send.yield($0) })
            }
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    do {
                        for try await message in inbound.messages(maxSize: TerminalWire.maxFrame + 64) {
                            switch message {
                            case .text(let text): await MainActor.run { terminal.receive(text: text) }
                            case .binary(let buffer): let data = Data(buffer.readableBytesView); await MainActor.run { terminal.receive(binary: data) }
                            }
                        }
                    } catch {}
                    send.finish()
                }
                group.addTask {
                    for await frame in frames {
                        do {
                            switch frame {
                            case .text(let text): try await outbound.write(.text(text))
                            case .binary(let data):
                                try await outbound.write(.binary(ByteBuffer(data: data)))
                                await MainActor.run { terminal.wrote(data.count) }
                            }
                        } catch { break }
                    }
                }
                await group.next()
                group.cancelAll()
            }
            // A closed socket, a revoked device and a stopped server all end here. The process is hung up before the socket leaves the count.
            await MainActor.run { terminal.close() }
            service.socketClosed(socket)
        }
    }

    // MARK: Tool channel

    /// The longest message a device sends on the tool channel. The listener takes frames of 16 KiB and joins them up to this size, so a
    /// device splits a longer message into frames. Only this socket takes messages this large.
    nonisolated static let maxToolFrame = 1 << 20
    /// The messages that may wait to be written to a device. A device that reads slower than that is closed.
    nonisolated static let maxToolBacklog = 64

    /// Where a closing channel leaves its close code for the writer, which sends it after the frames still waiting.
    private final class CloseCode: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt16?
        func set(_ code: UInt16) { lock.withLock { if value == nil { value = code } } }
        var code: UInt16? { lock.withLock { value } }
    }

    /// `/v1/phone-tools`: a phone opens it while its app is in front, and a desktop app opens it while it is connected. The server
    /// sends list and call requests, and the device answers. `DeviceToolChannels` holds the rules. The channel is open exactly while
    /// the device is reachable for tools.
    private func addPhoneToolSocket(to router: Router) {
        let service = service
        let channels = toolChannels
        router.ws("/v1/phone-tools", shouldUpgrade: { request, _ in
            Self.upgradeDecision(service: service, request: request, route: "/v1/phone-tools", kind: RemoteService.toolSocket)
        }) { inbound, outbound, context in
            guard case .device(let device) = service.authenticate(authorization: context.request.headers[.authorization], origin: nil, count: false) else { return }
            let (frames, send) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingOldest(Self.maxToolBacklog))
            let closing = CloseCode()
            guard let socket = service.openSocket(device: device.id, kind: RemoteService.toolSocket, close: { send.finish() }) else { return }
            // A revoke between the check above and the count would otherwise leave this socket open.
            guard case .device = service.authenticate(authorization: context.request.headers[.authorization], origin: nil, count: false) else {
                service.socketClosed(socket)
                return
            }
            let link = await MainActor.run {
                channels.attach(device: device, send: { text in
                    // A full queue means the device does not read. Close it, and its waiting calls fail as result unknown.
                    if case .dropped = send.yield(text) {
                        closing.set(DeviceToolChannels.policyCode)
                        send.finish()
                    }
                }, close: { code in
                    closing.set(code)
                    send.finish()
                })
            }
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    do {
                        for try await message in inbound.messages(maxSize: Self.maxToolFrame) {
                            guard case .text(let text) = message else { continue }
                            // Decoding the JSON happens here. The main actor only looks the `id` up.
                            let frame = DeviceToolFrame(text)
                            await MainActor.run { channels.receive(frame, link: link) }
                        }
                    } catch {}
                    send.finish()
                }
                group.addTask {
                    for await frame in frames {
                        do { try await outbound.write(.text(frame)) } catch { break }
                    }
                    if let code = closing.code { outbound.close(code: .unknown(code)) }
                }
                await group.next()
                group.cancelAll()
            }
            // Detach before the socket leaves the count, so a call made after the close is refused, not written to a dead socket.
            await MainActor.run { channels.detach(link) }
            service.socketClosed(socket)
        }
    }

    // MARK: JSON

    private nonisolated static func describe(_ event: APIEvent) -> [String: Any] {
        var object: [String: Any] = ["seq": event.seq, "at": ISO8601Formats.string(from: event.at), "kind": event.kind.rawValue]
        if let id = event.id { object["id"] = id }
        if let agent = event.agentId { object["agentId"] = agent }
        if let part = event.part { object["part"] = part }
        return object
    }

    private nonisolated static func describe(_ device: RemoteDevice) -> [String: Any] {
        var object: [String: Any] = ["id": device.id, "name": device.name, "created": ISO8601Formats.string(from: device.created)]
        if let seen = device.lastSeen { object["last_seen"] = ISO8601Formats.string(from: seen) }
        return object
    }

    private nonisolated static func data(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
    }

    private nonisolated static func text(_ object: Any) -> String { String(decoding: data(object), as: UTF8.self) }

    nonisolated static func json(_ status: Int, _ object: Any) -> Response { json(status, data(object)) }

    nonisolated static func json(_ status: Int, _ bytes: Data) -> Response {
        Response(status: .init(code: status), headers: [.contentType: "application/json; charset=utf-8"], body: .init(byteBuffer: ByteBuffer(bytes: bytes)))
    }

    nonisolated static func error(_ status: Int, _ code: String, _ message: String) -> Response {
        json(status, ["error": ["code": code, "message": message]])
    }

    /// What a socket route answers to an upgrade request, decided once. A device that is not known goes on to the router, which answers 401
    /// and counts the failure. A known device that is over its socket limit or its rate limit gets 429 from here, and the listener does not ask
    /// the router again, because the router would read the same limits a moment later and could answer 426 when a socket closed meanwhile.
    nonisolated static func upgradeDecision(service: RemoteService, request: Request, route: String, kind: String?) -> ShouldUpgrade {
        let header = request.headers[.authorization]
        guard case .device(let device) = service.authenticate(authorization: header, origin: nil, count: false) else { return .dontUpgrade }
        func refuse(_ seconds: Int) -> ShouldUpgrade {
            service.log(RemoteAccessRow(at: Date(), deviceID: device.id, method: "GET", route: route, status: 429, bytes: 0, durationMs: 0))
            var response = limited(seconds)
            // The router's gate adds this to every answer, and a refusal skips the gate.
            response.headers[.cacheControl] = "no-store"
            return .refuse(response)
        }
        // The counted check comes first, so every request counts against the rate limit once, whether it is upgraded or refused.
        switch service.authenticate(authorization: header, origin: request.headers[.xForwardedFor]) {
        case .device:
            let open = kind.map { service.socketCount(device: device.id, kind: $0) } ?? service.socketCount(device: device.id)
            if open >= RemoteService.socketsPerDevice { return refuse(5) }
            service.log(RemoteAccessRow(at: Date(), deviceID: device.id, method: "GET", route: route, status: 101, bytes: 0, durationMs: 0))
            return .upgrade([:])
        case .limited(let seconds):
            return refuse(seconds)
        default:
            return .dontUpgrade
        }
    }

    nonisolated static func limited(_ seconds: Int) -> Response {
        var response = error(429, "rate_limited", "too many requests")
        response.headers[.retryAfter] = String(max(1, seconds))
        return response
    }

    /// Everything a route or the router throws becomes `{"error":{"code","message"}}`. Unknown errors say nothing about the cause.
    nonisolated static func errorResponse(_ error: Error) -> Response {
        if let failure = error as? RemoteFailure {
            var response = Self.error(failure.status, failure.code, failure.message)
            for (name, value) in failure.headers { if let field = HTTPField.Name(name) { response.headers[field] = value } }
            return response
        }
        if let http = error as? HTTPResponseError {
            let code = http.status.code
            let names = [400: "invalid", 404: "not_found", 405: "method_not_allowed", 413: "too_large", 415: "unsupported", 422: "invalid"]
            return Self.error(Int(code), names[Int(code)] ?? "failed", http.status.reasonPhrase)
        }
        return Self.error(500, "failed", "internal error")
    }

    /// The body as a JSON object. An empty body is an empty object.
    nonisolated static func object(_ request: Request, _ context: RemoteContext) async throws -> [String: Any] {
        let buffer = try await request.body.collect(upTo: context.maxUploadSize)
        guard buffer.readableBytes > 0 else { return [:] }
        guard let object = (try? JSONSerialization.jsonObject(with: Data(buffer.readableBytesView))) as? [String: Any] else {
            throw RemoteFailure.invalid("the body must be a JSON object")
        }
        return object
    }

    /// A path parameter with its percent escapes decoded, as the phone's URL encoder writes a trick named "Drink water".
    nonisolated static func parameter(_ context: RemoteContext, _ name: String) -> String {
        let raw = context.parameters.get(name) ?? ""
        return raw.removingPercentEncoding ?? raw
    }

    /// `me`, `them` or `room` in a chunk's `track` and in `counts`.
    nonisolated static func recordingTrack(_ name: String) -> MeetingTrack? {
        switch name {
        case "me": return .me
        case "them": return .them
        case "room": return .room
        default: return nil
        }
    }

    nonisolated static func query(_ request: Request) -> [String: [String]] {
        var result: [String: [String]] = [:]
        for (key, value) in request.uri.queryParameters { result[String(key), default: []].append(String(value)) }
        return result
    }
}

/// A flag one task sets and another reads.
private final class OneShotFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
