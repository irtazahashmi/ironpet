import Foundation
import IronPetKit
import Observation

/// IronPet Macs announced on the local network as `_ironpet._tcp` (issue 704). A Mac announces its name and port only. Pairing with one
/// still needs the user to press Allow on that Mac, so a name in this list proves nothing about who answers.
@MainActor @Observable
final class MacBrowser: NSObject {
    struct Found: Identifiable, Equatable {
        var id: String { name }
        var name: String
        var baseURL: URL
        /// The TXT key `node` of the announcement, when the Mac sends one.
        var nodeID: String?
        var service: FoundService { FoundService(name: name, baseURL: baseURL, nodeID: nodeID) }
    }

    private(set) var macs: [Found] = []
    /// Set when the network refuses the search, for example when Local Network access is off for this app.
    private(set) var failure: String?
    @ObservationIgnored private var browser: NetServiceBrowser?
    @ObservationIgnored private var resolving: [String: NetService] = [:]

    func start() {
        guard browser == nil else { return }
        let browser = NetServiceBrowser()
        browser.delegate = self
        browser.searchForServices(ofType: "_ironpet._tcp.", inDomain: "local.")
        self.browser = browser
    }

    func stop() {
        browser?.stop()
        browser = nil
        resolving.values.forEach { $0.stop() }
        resolving = [:]
    }

    fileprivate func found(_ service: NetService) {
        guard resolving[service.name] == nil else { return }
        service.delegate = self
        resolving[service.name] = service
        service.resolve(withTimeout: 5)
    }

    fileprivate func lost(_ name: String) {
        resolving[name]?.stop()
        resolving[name] = nil
        macs.removeAll { $0.name == name }
    }

    fileprivate func resolved(_ service: NetService) {
        guard var host = service.hostName, service.port > 0 else { return }
        if host.hasSuffix(".") { host.removeLast() }
        var parts = URLComponents()
        parts.scheme = "https"; parts.host = host; parts.port = service.port
        guard let url = parts.url else { return }
        macs.removeAll { $0.name == service.name }
        let txt = service.txtRecordData().map { NetService.dictionary(fromTXTRecord: $0) } ?? [:]
        let node = txt["node"].flatMap { String(data: $0, encoding: .utf8) }.flatMap { $0.isEmpty ? nil : $0 }
        macs.append(Found(name: service.name, baseURL: url, nodeID: node))
        macs.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

extension MacBrowser: NetServiceBrowserDelegate, NetServiceDelegate {
    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        Task { @MainActor in self.found(service) }
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        let name = service.name
        Task { @MainActor in self.lost(name) }
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        Task { @MainActor in self.failure = "This phone could not look for Macs. Allow IronPet under Settings > Privacy > Local Network." }
    }

    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        Task { @MainActor in self.resolved(sender) }
    }
}

extension MacBrowser {
    /// Browses for at most `seconds` and returns what resolved. For finding a paired Mac again after its address changed.
    func browse(for seconds: Double) async -> [FoundService] {
        start()
        try? await Task.sleep(for: .seconds(seconds))
        let all = macs.map(\.service)
        stop()
        return all
    }
}
