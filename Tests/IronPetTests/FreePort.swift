import Darwin
@testable import IronPetMacServer

/// A loopback TCP port the kernel has just handed out, for tests that start an `EventServer`.
/// The app, another worktree's xctest and the 20-port scan in `EventServer.start` can all hold a fixed range such as 47400...47419,
/// so tests ask the kernel for a free port (bind to port 0) and pass that as the preferred port.
func freeLoopbackPort() -> UInt16 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return UInt16.random(in: 48_000...58_000) }
    defer { close(fd) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    address.sin_port = 0
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let named = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
    }
    guard bound == 0, named == 0 else { return UInt16.random(in: 48_000...58_000) }
    return UInt16(bigEndian: address.sin_port)
}
