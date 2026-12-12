import Foundation
import NIOCore
import NIOPosix

/// Finds the address a phone on the same network reaches this machine at.
package enum HostNetwork {
    /// The IPv4 address the machine sends from to the internet, found by connecting a UDP socket, which sends no packet. Nil when
    /// the machine has no route (offline), and the host then listens on 127.0.0.1 only.
    package static func primaryIPv4() async -> String? {
        do {
            let channel = try await DatagramBootstrap(group: MultiThreadedEventLoopGroup.singleton).connect(host: "192.0.2.1", port: 9).get()
            defer { channel.close(promise: nil) }
            guard case .v4(let address)? = channel.localAddress, let ip = address.host as String?, ip != "0.0.0.0", !ip.hasPrefix("127."), !ip.hasPrefix("169.254.") else {
                return nil
            }
            return ip
        } catch {
            return nil
        }
    }
}
