import Foundation

/// Announces the remote API on the local network as `_ironpet._tcp`, so a phone can list this Mac under "Pair with another server" (issue 704).
/// The announcement holds the Mac's name and port and nothing secret. A phone that finds it still needs the user to press Allow here.
@MainActor
package final class BonjourAdvertiser {
    package static let serviceType = "_ironpet._tcp."

    private var service: NetService?
    package private(set) var advertisedPort: Int?

    package init() {}

    /// Starts announcing `name` on `port`, or stops when `port` is nil. Calling it again with the same values changes nothing.
    package func update(name: String, port: Int?) {
        if let port, port == advertisedPort, service?.name == name { return }
        stop()
        guard let port else { return }
        let service = NetService(domain: "", type: Self.serviceType, name: name, port: Int32(port))
        service.setTXTRecord(NetService.data(fromTXTRecord: ["v": Data("1".utf8)]))
        service.publish()
        self.service = service
        advertisedPort = port
    }

    package func stop() {
        service?.stop()
        service = nil
        advertisedPort = nil
    }
}
