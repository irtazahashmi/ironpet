import Foundation

/// Where the phone keeps the requests to forget it that a removed Mac has not answered yet. Each entry is the whole pairing, token
/// included, so it belongs in the Keychain next to the pairings themselves.
public protocol PendingForgetStorage: AnyObject {
    /// The waiting requests, oldest first. Empty when there are none or the item cannot be read.
    func loadForgets() -> [PairedDevice]
    /// Replaces the list. An empty list deletes the item.
    func saveForgets(_ list: [PairedDevice]) throws
}

/// The phone's side of decision 6 of sync step 3: a Mac the user removed is asked to forget this phone (`DELETE /v1/devices/me`) now
/// and, while it cannot be reached, again every `interval` until it answers. The Mac's own queue is `SyncClients` in IronPetCore.
///
/// A Mac that answers, or answers 401 because it already revoked the token, is done. Any other failure keeps the request. One send
/// runs at a time; a request during a send runs one more after it.
@MainActor
public final class PendingForgets {
    public typealias Forget = @Sendable (ServerEndpoint, String) async throws -> Void

    private let storage: any PendingForgetStorage
    private let interval: Duration
    private let forget: Forget
    private var timer: Task<Void, Never>?
    private var sending: Task<Void, Never>?
    private var again = false

    public init(storage: any PendingForgetStorage, interval: Duration = .seconds(60),
                forget: @escaping Forget = { try await IronPetClient(endpoint: $0, token: $1).revokeSelf() }) {
        self.storage = storage
        self.interval = interval
        self.forget = forget
    }

    /// The requests not answered yet.
    public var pending: [PairedDevice] { storage.loadForgets() }

    /// Keeps the request for `device`, whose pairing the phone just dropped, and sends it. When the list cannot be written, the request
    /// gets one try now and is not kept.
    public func add(_ device: PairedDevice) {
        var list = storage.loadForgets()
        list.removeAll { $0.deviceID == device.deviceID }
        list.append(device)
        do {
            try storage.saveForgets(list)
        } catch {
            NSLog("ironpet: could not keep the request for %@ to forget this phone; trying it once: %@", device.name ?? "the Mac",
                  error.localizedDescription)
            let forget = forget
            Task.detached { try? await forget(device.endpoint, device.token) }
            return
        }
        send()
    }

    /// Sends now and then every `interval`, until `stop`. Called again while started, it only sends now.
    public func start() {
        send()
        guard timer == nil else { return }
        let interval = interval
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                self.send()
            }
        }
    }

    public func stop() {
        timer?.cancel()
        timer = nil
    }

    /// Sends every waiting request and drops the ones that were answered.
    public func send() {
        guard sending == nil else {
            again = true
            return
        }
        let list = storage.loadForgets()
        guard !list.isEmpty else { return }
        let forget = forget
        sending = Task { [weak self] in
            let answered = await Self.send(list, forget)
            guard let self else { return }
            if !answered.isEmpty {
                let left = storage.loadForgets().filter { entry in !answered.contains(entry) }
                do { try storage.saveForgets(left) } catch {
                    NSLog("ironpet: could not update the Macs still to tell about a removal: %@", error.localizedDescription)
                }
            }
            sending = nil
            if again {
                again = false
                send()
            }
        }
    }

    /// Returns once the sends started so far are done. Tests wait on it.
    public func settled() async {
        while let sending { await sending.value }
    }

    private nonisolated static func send(_ list: [PairedDevice], _ forget: Forget) async -> [PairedDevice] {
        var answered: [PairedDevice] = []
        for entry in list {
            do {
                try await forget(entry.endpoint, entry.token)
                answered.append(entry)
            } catch ClientError.unauthorized {
                // The Mac already revoked the token, so it forgot this phone.
                answered.append(entry)
            } catch {}
        }
        return answered
    }
}

/// A `PendingForgetStorage` in memory, for tests and previews.
public final class InMemoryPendingForgets: PendingForgetStorage, @unchecked Sendable { // `list` is touched only under `lock`.
    private let lock = NSLock()
    private var list: [PairedDevice] = []
    public init() {}
    public func loadForgets() -> [PairedDevice] { lock.withLock { list } }
    public func saveForgets(_ list: [PairedDevice]) throws { lock.withLock { self.list = list } }
}
