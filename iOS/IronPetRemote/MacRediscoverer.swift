import Foundation
import IronPetKit
import os

/// Finds a paired Mac again after its address changed. When the Mac has not answered for 10 s, the phone browses `_ironpet._tcp` for
/// up to 5 s, at most once a minute. A service moves the pairing only when `MacRediscovery` accepts it: the same node id and the stored pin.
@MainActor
final class MacRediscoverer {
    /// The shortest time between two browses.
    static let minimumInterval: TimeInterval = 60

    private let model: AppModel
    private let now: () -> Date
    private let browse: () async -> [FoundService]
    private let fingerprint: (FoundService) async throws -> String
    private var lastBrowse: Date?
    private var running = false
    private static let logger = Logger(subsystem: "com.ironpet.remote", category: "rediscovery")

    init(model: AppModel, now: @escaping () -> Date = Date.init,
         browse: @escaping () async -> [FoundService] = { await MacBrowser().browse(for: 5) },
         fingerprint: @escaping (FoundService) async throws -> String = { try await MacRediscovery.presentedFingerprint(of: $0) }) {
        self.model = model; self.now = now; self.browse = browse; self.fingerprint = fingerprint
    }

    /// Whether a browse may start now: none runs and the last one began a minute ago or more.
    func mayBrowse() -> Bool {
        guard !running else { return false }
        guard let lastBrowse else { return true }
        return now().timeIntervalSince(lastBrowse) >= Self.minimumInterval
    }

    /// The paired Mac `deviceID` has not answered for 10 s. Returns true when its address changed.
    @discardableResult
    func macUnanswered(deviceID: String) async -> Bool {
        guard mayBrowse(), let paired = model.pairings.devices.first(where: { $0.deviceID == deviceID }) else { return false }
        running = true
        lastBrowse = now()
        defer { running = false }
        let found = await browse()
        let decision = await MacRediscovery.decide(paired: paired, found: found, fingerprint: fingerprint, log: { Self.logger.info("\($0, privacy: .public)") })
        guard case .move(let url) = decision else { return false }
        return model.moveEndpoint(deviceID: deviceID, to: url)
    }
}
