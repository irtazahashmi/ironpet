#if canImport(Darwin) || canImport(Glibc)
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import IronPetCore

/// One IPv4 address of one network interface, as `getifaddrs` reports it.
package struct InterfaceAddress: Equatable {
    package var name: String
    package var ip: String

    package init(name: String, ip: String) {
        self.name = name
        self.ip = ip
    }
}

/// A line of the Network picker.
package struct NetworkAddress: Equatable, Identifiable {
    /// What `remote.address` stores: the IP, or the MagicDNS name.
    package var value: String
    /// What the picker shows: `192.168.68.51 (en0)`.
    package var label: String
    /// The local address the HTTPS listener binds. It differs from `value` only for the MagicDNS name.
    package var bindIP: String
    package var id: String { value }
}

/// Where the phone connects and what the server binds, worked out from `remote.address` and the current interfaces.
package enum RemoteEndpoint: Equatable {
    /// ironpet serves HTTPS on `bindIP`, the phone connects to `host` and pins the certificate.
    case direct(bindIP: String, host: String)
    /// The user's own front (`tailscale serve`, a tunnel) at `url` forwards to the loopback listener. The front has its own certificate.
    case front(url: String)
    /// A Tailscale name (`.ts.net`) that is not a line of the picker: Tailscale is not connected yet, or the name belongs to another computer.
    /// Only the loopback listener runs, and the controller looks again when the network changes.
    case waiting(host: String)
    /// No usable address: only the loopback listener runs.
    case none

    /// The base URL that goes into the pairing link.
    package func baseURL(port: Int) -> String? {
        switch self {
        case .direct(_, let host): return "https://\(host):\(port)"
        case .front(let url): return url
        case .waiting, .none: return nil
        }
    }

    /// The address the HTTPS listener binds, nil when there is none.
    package var bindIP: String? {
        if case .direct(let ip, _) = self { return ip }
        return nil
    }

    /// Whether the link carries the certificate hash. A front presents a certificate of its own, so a pin would fail.
    package var pinsCertificate: Bool {
        if case .direct = self { return true }
        return false
    }
}

/// What `tailscale status --json` says about this Mac.
package struct TailscaleStatus: Equatable {
    /// `Self.DNSName` without its trailing dot. Nil when Tailscale has none.
    package var magicDNS: String?
    /// The IPv4 addresses in `Self.TailscaleIPs`.
    package var ips: Set<String> = []
}

package enum RemoteNetwork {
    /// The IPv4 addresses of every interface that is up and is not loopback or link-local.
    package static func interfaces() -> [InterfaceAddress] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var found: [InterfaceAddress] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            guard let address = entry.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            // IFF_UP and IFF_LOOPBACK, which have the same values on macOS and Linux.
            let flags = UInt32(truncatingIfNeeded: entry.ifa_flags)
            guard flags & 0x1 != 0, flags & 0x8 == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(address, socklen_t(MemoryLayout<sockaddr_in>.size), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            guard result == 0 else { continue }
            let ip = String(cString: host)
            guard !ip.hasPrefix("169.254.") else { continue }
            found.append(InterfaceAddress(name: String(cString: entry.ifa_name), ip: ip))
        }
        return found
    }

    /// Whether `ip` is a Tailscale address. When Tailscale reported its own addresses, only those count, because another VPN can use
    /// 100.64.0.0/10 too. Without them, the range check decides: Tailscale hands out addresses from 100.64.0.0/10 (carrier-grade NAT space).
    package static func isTailscale(_ ip: String, known: Set<String> = []) -> Bool {
        if !known.isEmpty { return known.contains(ip) }
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
    }

    package static func isIPv4(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { part in Int(part).map { (0...255).contains($0) && String($0) == part } ?? false }
    }

    /// The picker's lines: Tailscale addresses first, then `en*` (Wi-Fi and Ethernet), then everything else (bridges, other VPNs). Each group
    /// keeps the order the system lists it in. The MagicDNS name, when Tailscale reported one, follows the Tailscale addresses.
    /// `tailscaleIPs` are the addresses Tailscale reported for itself. Empty means unknown, and the 100.64.0.0/10 range decides.
    package static func addresses(from interfaces: [InterfaceAddress], magicDNS: String? = nil, tailscaleIPs: Set<String> = []) -> [NetworkAddress] {
        func isTailscale(_ ip: String) -> Bool { Self.isTailscale(ip, known: tailscaleIPs) }
        func rank(_ item: InterfaceAddress) -> Int { isTailscale(item.ip) ? 0 : item.name.hasPrefix("en") ? 1 : 2 }
        var seen = Set<String>()
        let ordered = interfaces.filter { seen.insert($0.ip).inserted }.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
        var list = ordered.map { NetworkAddress(value: $0.ip, label: "\($0.ip) (\($0.name))", bindIP: $0.ip) }
        if let name = magicDNS, !name.isEmpty, let tailscale = ordered.first(where: { isTailscale($0.ip) }) {
            let after = ordered.prefix { isTailscale($0.ip) }.count
            list.insert(NetworkAddress(value: name, label: "\(name) (MagicDNS)", bindIP: tailscale.ip), at: after)
        }
        return list
    }

    /// The MagicDNS name (`Self.DNSName`, which ends in a dot) and the IPv4 addresses (`Self.TailscaleIPs`) from `tailscale status --json`. Nil when the JSON has no `Self`.
    package static func status(statusJSON: Data) -> TailscaleStatus? {
        guard let root = try? JSONSerialization.jsonObject(with: statusJSON) as? [String: Any],
              let me = root["Self"] as? [String: Any] else { return nil }
        var name = me["DNSName"] as? String ?? ""
        while name.hasSuffix(".") { name.removeLast() }
        let ips = (me["TailscaleIPs"] as? [String] ?? []).filter(isIPv4)
        return TailscaleStatus(magicDNS: name.isEmpty ? nil : name, ips: Set(ips))
    }

    /// Where the Tailscale command line tool can be. The app's PATH is short, so the usual places are tried.
    package static let tailscalePaths = ["/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]

    /// Asks Tailscale for this Mac's MagicDNS name and addresses in one run. Nil when Tailscale is missing, stopped or slow (two seconds).
    package static func readTailscale() async -> TailscaleStatus? {
        await Task.detached { () -> TailscaleStatus? in
            guard let path = tailscalePaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = ["status", "--json"]
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return nil }
            let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 2, execute: timeout)
            let data = out.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            timeout.cancel()
            return process.terminationStatus == 0 ? status(statusJSON: data) : nil
        }.value
    }

    /// Whether `text` is a Tailscale MagicDNS name: `.ts.net` for current tailnets, `.beta.tailscale.net` for old ones.
    package static func isTailscaleName(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.hasSuffix(".ts.net") || lower.hasSuffix(".beta.tailscale.net")
    }

    /// Turns the saved `remote.address` into what the server binds and the link says.
    /// - empty: the first line of the picker
    /// - a line of the picker: that line
    /// - `http://` or `https://`: the user's own front, which forwards to the loopback listener
    /// - an IPv4 address: bind it (never 0.0.0.0 or 127.x), even if the picker does not list it now
    /// - a Tailscale name that is not a line of the picker: waiting for Tailscale, loopback only
    /// - any other text: a host name served by a front, taken as `https://<text>`
    package static func endpoint(setting: String, addresses: [NetworkAddress]) -> RemoteEndpoint {
        let text = setting.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            guard let first = addresses.first else { return .none }
            return .direct(bindIP: first.bindIP, host: first.value)
        }
        if let line = addresses.first(where: { $0.value == text }) { return .direct(bindIP: line.bindIP, host: line.value) }
        let lower = text.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            var url = text
            while url.hasSuffix("/") { url.removeLast() }
            return .front(url: url)
        }
        if isIPv4(text) {
            // 0.0.0.0 would listen on every interface, and 127.x is the loopback listener's own address.
            return text == "0.0.0.0" || text.hasPrefix("127.") ? .none : .direct(bindIP: text, host: text)
        }
        if isTailscaleName(text) { return .waiting(host: text) }
        return .front(url: "https://\(text)")
    }
}

#endif
