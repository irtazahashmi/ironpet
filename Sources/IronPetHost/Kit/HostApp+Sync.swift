import Foundation
import IronPetCore
import IronPetKit

extension HostApp {
    /// Runs the outbound sync to the Macs and phones this host paired to (`sync_peers`, direction `outbound`), as the Mac app does. The
    /// peer tokens are read from the host's secret store without a dialog: a peer whose token needs the user waits, and the Devices
    /// list says so (`keychain_access_needed`). It runs only while the host listens.
    func startSync() {
        let name = settings.name ?? ProcessInfo.processInfo.hostName
        api.attach(syncClients: secretStore, database: database, deviceName: { name })
    }

    func stopSync() {
        api.syncClients?.stop()
    }
}
