import Foundation
#if canImport(IronPetRemoteNetwork)
import IronPetRemoteNetwork
#endif
import IronPetCore

/// What `GET /v1/server` says about the phone listener: the address the Mac app's listener would bind for `remote.address`, from the
/// same rule (`RemoteNetwork.endpoint`). The host itself listens on 127.0.0.1 only. The desktop app starts the HTTPS front there.
package enum HostPhone {
    /// `enabled` is false when `remote.enabled` is off, when `remote.address` is a front URL or when no address is usable.
    package static func describe(remote: Config.Remote, interfaces: [(name: String, ip: String)], magicDNS: String? = nil,
                                 tailscaleIPs: Set<String> = []) -> [String: Any] {
        #if canImport(IronPetRemoteNetwork)
        let lines = RemoteNetwork.addresses(from: interfaces.map { InterfaceAddress(name: $0.name, ip: $0.ip) }, magicDNS: magicDNS, tailscaleIPs: tailscaleIPs)
        let endpoint = RemoteNetwork.endpoint(setting: remote.address, addresses: lines)
        let bind = endpoint.bindIP
        return ["enabled": remote.enabled && bind != nil, "address": bind ?? "", "port": remote.port]
        #else
        return ["enabled": false, "address": "", "port": remote.port]
        #endif
    }

    /// The same for this computer's own interfaces and Tailscale.
    package static func current(remote: Config.Remote) async -> [String: Any] {
        #if canImport(IronPetRemoteNetwork)
        let status = await RemoteNetwork.readTailscale()
        return describe(remote: remote, interfaces: RemoteNetwork.interfaces().map { ($0.name, $0.ip) }, magicDNS: status?.magicDNS, tailscaleIPs: status?.ips ?? [])
        #else
        return describe(remote: remote, interfaces: [])
        #endif
    }
}
