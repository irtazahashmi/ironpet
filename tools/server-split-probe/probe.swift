// Probe for issue 1272: measures what changes when the ironpet server runs as its own process on a Mac.
// One executable, three modes. measure.sh builds it into app bundles and drives it.
//
//   app mode     (the bundle's main executable, started with `open`): SMAppService calls, Keychain saves and reads,
//                the client loop, the update test. Usage: probe app <command> [args] --out <file>
//   server mode  (`--server`, or a helper app whose bundle id ends in .helper): a line protocol on 127.0.0.1.
//   tool mode    (`tool <command>`, run from the shell): socket requests, window list, responsible pid, signature.
//
// The probe never touches the login keychain. Items live in a keychain file of its own in the work folder, which is not on the
// keychain search list. Every read uses kSecUseAuthenticationUIFail, so a prompt shows up as errSecInteractionNotAllowed.

import CoreGraphics
import Darwin
import Foundation
import Security
import ServiceManagement

#if TAG_V1
let buildTag = "v1"
#elseif TAG_V2B
let buildTag = "v2b"
#else
let buildTag = "v2"
#endif

// MARK: Arguments and logging

let args = CommandLine.arguments
func opt(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

let workDir = opt("--work") ?? "/private/tmp/ironpet-proto1272-\(getuid())"

func nowMs() -> Int { Int((Date().timeIntervalSince1970 * 1000).rounded()) }

func jsonString(_ d: Any) -> String {
    guard JSONSerialization.isValidJSONObject(d),
          let data = try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys, .withoutEscapingSlashes]),
          let s = String(data: data, encoding: .utf8) else { return "{}" }
    return s
}

let logLock = NSLock()
func appendLine(_ line: String, to path: String) {
    logLock.lock(); defer { logLock.unlock() }
    guard let data = (line + "\n").data(using: .utf8) else { return }
    if let h = FileHandle(forWritingAtPath: path) {
        h.seekToEndOfFile(); h.write(data); h.closeFile()
    } else {
        FileManager.default.createFile(atPath: path, contents: data)
    }
}

func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

// MARK: Process facts

/// The process macOS blames for this process's TCC access. Private API, looked up at run time.
func responsiblePid(_ pid: pid_t) -> Int {
    typealias Fn = @convention(c) (pid_t) -> pid_t
    guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return -1 }
    return Int(unsafeBitCast(sym, to: Fn.self)(pid))
}

func processName(_ pid: Int) -> String {
    var buf = [CChar](repeating: 0, count: 4096)
    let n = proc_pidpath(Int32(pid), &buf, UInt32(buf.count))
    return n > 0 ? String(cString: buf) : "?"
}

func describeSigningInfo(_ code: SecStaticCode) -> [String: Any] {
    var info: CFDictionary?
    let st = SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
    guard st == errSecSuccess, let d = info as? [String: Any] else { return ["error": "signing information \(st)"] }
    var out: [String: Any] = [:]
    out["identifier"] = d[kSecCodeInfoIdentifier as String] as? String ?? "none"
    if let u = d[kSecCodeInfoUnique as String] as? Data { out["cdhash"] = hex(u) }
    out["team"] = d[kSecCodeInfoTeamIdentifier as String] as? String ?? "none"
    let flags = (d[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
    out["adhoc"] = flags & 0x2 != 0
    out["hardenedRuntime"] = flags & 0x10000 != 0
    if let certs = d[kSecCodeInfoCertificates as String] as? [SecCertificate], let leaf = certs.first {
        out["leaf"] = SecCertificateCopySubjectSummary(leaf) as String? ?? "?"
    }
    var req: SecRequirement?
    if SecCodeCopyDesignatedRequirement(code, [], &req) == errSecSuccess, let req {
        var text: CFString?
        if SecRequirementCopyString(req, [], &text) == errSecSuccess, let text { out["designatedRequirement"] = text as String }
    }
    return out
}

func ownSignature() -> [String: Any] {
    var me: SecCode?
    var code: SecStaticCode?
    guard SecCodeCopySelf([], &me) == errSecSuccess, let me, SecCodeCopyStaticCode(me, [], &code) == errSecSuccess, let code else {
        return ["error": "SecCodeCopySelf failed"]
    }
    return describeSigningInfo(code)
}

func signature(of path: String) -> [String: Any] {
    var code: SecStaticCode?
    guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code else {
        return ["error": "no static code for \(path)"]
    }
    return describeSigningInfo(code)
}

func selfFacts() -> [String: Any] {
    let pid = getpid()
    let resp = responsiblePid(pid)
    return [
        "pid": Int(pid), "ppid": Int(getppid()), "buildTag": buildTag,
        "exe": Bundle.main.executablePath ?? "?",
        "bundleId": Bundle.main.bundleIdentifier ?? "none",
        "responsiblePid": resp, "responsibleExe": processName(resp),
        "ironpetRoot": ProcessInfo.processInfo.environment["IRONPET_ROOT"] ?? "unset",
        "signature": ownSignature(),
    ]
}

// MARK: Throwaway keychain

let kcAccount = "probe"
func kcFile() -> String { workDir + "/probe.keychain-db" }
func kcPassFile() -> String { workDir + "/kc.pw" }

func statusName(_ s: OSStatus) -> String {
    switch s {
    case errSecSuccess: return "errSecSuccess"
    case errSecInteractionNotAllowed: return "errSecInteractionNotAllowed"
    case errSecItemNotFound: return "errSecItemNotFound"
    case errSecUserCanceled: return "errSecUserCanceled"
    case errSecAuthFailed: return "errSecAuthFailed"
    case errSecDuplicateItem: return "errSecDuplicateItem"
    default: return (SecCopyErrorMessageString(s, nil) as String?) ?? "OSStatus \(s)"
    }
}

func createKeychain() -> SecKeychain? {
    try? FileManager.default.createDirectory(atPath: workDir, withIntermediateDirectories: true)
    let pw = "proto-not-a-secret-pw-" + UUID().uuidString
    try? pw.write(toFile: kcPassFile(), atomically: true, encoding: .utf8)
    chmod(kcPassFile(), 0o600)
    var kc: SecKeychain?
    let st = SecKeychainCreate(kcFile(), UInt32(pw.utf8.count), pw, false, nil, &kc)
    guard st == errSecSuccess, let kc else { return nil }
    var settings = SecKeychainSettings(version: UInt32(SEC_KEYCHAIN_SETTINGS_VERS1), lockOnSleep: false, useLockInterval: false,
                                       lockInterval: UInt32(Int32.max))
    SecKeychainSetSettings(kc, &settings)
    return kc
}

func openKeychain() -> SecKeychain? {
    guard let pw = try? String(contentsOfFile: kcPassFile(), encoding: .utf8) else { return nil }
    var kc: SecKeychain?
    guard SecKeychainOpen(kcFile(), &kc) == errSecSuccess, let kc else { return nil }
    SecKeychainUnlock(kc, UInt32(pw.utf8.count), pw, true)
    return kc
}

func keychainRead(_ service: String) -> [String: Any] {
    // The file keychain ignores kSecUseAuthenticationUIFail for its access list prompts when the query names a search list.
    // This process-wide switch makes it fail with errSecInteractionNotAllowed instead of showing a dialog.
    SecKeychainSetUserInteractionAllowed(false)
    guard let kc = openKeychain() else { return ["status": -1, "name": "throwaway keychain missing"] }
    let q: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: kcAccount,
        kSecReturnData as String: true, kSecMatchSearchList as String: [kc],
        kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail,
    ]
    var r: AnyObject?
    let st = SecItemCopyMatching(q as CFDictionary, &r)
    var out: [String: Any] = ["service": service, "status": Int(st), "name": statusName(st)]
    if let data = r as? Data { out["value"] = String(data: data, encoding: .utf8) ?? "?" }
    return out
}

/// `trusted` is nil for the default access (only the saving binary). A list adds those binaries to the item's access list.
func keychainSave(_ service: String, value: String, trusted: [String]?) -> [String: Any] {
    SecKeychainSetUserInteractionAllowed(false)
    guard let kc = openKeychain() else { return ["status": -1, "name": "throwaway keychain missing"] }
    SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                   kSecAttrAccount as String: kcAccount, kSecMatchSearchList as String: [kc]] as CFDictionary)
    var item: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: kcAccount,
        kSecValueData as String: Data(value.utf8), kSecUseKeychain as String: kc,
    ]
    if let trusted {
        var apps: [SecTrustedApplication] = []
        var me: SecTrustedApplication?
        if SecTrustedApplicationCreateFromPath(nil, &me) == errSecSuccess, let me { apps.append(me) }
        for path in trusted {
            var t: SecTrustedApplication?
            if SecTrustedApplicationCreateFromPath(path, &t) == errSecSuccess, let t { apps.append(t) }
        }
        var access: SecAccess?
        let st = SecAccessCreate("proto1272 item" as CFString, apps as CFArray, &access)
        guard st == errSecSuccess, let access else { return ["service": service, "status": Int(st), "name": "SecAccessCreate " + statusName(st)] }
        item[kSecAttrAccess as String] = access
    }
    let st = SecItemAdd(item as CFDictionary, nil)
    return ["service": service, "status": Int(st), "name": statusName(st), "trustedCount": trusted?.count ?? 0]
}

// MARK: Sockets

func connectLocal(_ port: Int, timeout: Double) -> Int32? {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1_000_000))
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(port).bigEndian
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    if rc != 0 { close(fd); return nil }
    return fd
}

func readLine(_ fd: Int32) -> String? {
    var out = Data()
    var byte: UInt8 = 0
    while out.count < 65536 {
        let n = read(fd, &byte, 1)
        if n <= 0 { return out.isEmpty ? nil : String(data: out, encoding: .utf8) }
        if byte == 10 { break }
        out.append(byte)
    }
    return String(data: out, encoding: .utf8)
}

func writeAll(_ fd: Int32, _ s: String) {
    let bytes = Array((s + "\n").utf8)
    var off = 0
    while off < bytes.count {
        let n = bytes[off...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        if n <= 0 { return }
        off += n
    }
}

/// Returns the reply line, "REFUSED" when nothing listens, "TIMEOUT" when no reply came in time.
func request(port: Int, line: String, timeout: Double) -> String {
    guard let fd = connectLocal(port, timeout: timeout) else { return "REFUSED" }
    defer { close(fd) }
    writeAll(fd, line)
    return readLine(fd) ?? "TIMEOUT"
}

// MARK: Server mode

func listFolder(_ path: String) -> [String: Any] {
    guard let d = opendir(path) else { return ["errno": Int(errno), "error": String(cString: strerror(errno))] }
    defer { closedir(d) }
    var n = 0
    while let e = readdir(d) {
        let name = withUnsafePointer(to: &e.pointee.d_name) { $0.withMemoryRebound(to: CChar.self, capacity: 1024) { String(cString: $0) } }
        if name != "." && name != ".." { n += 1 }
    }
    return ["count": n]
}

/// Lists through `/bin/ls`, which the server starts. The responsible pid of the child is read right after it starts.
func listThroughChild(_ path: String) -> [String: Any] {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/ls")
    p.arguments = ["-A", path]
    let out = Pipe(), err = Pipe()
    p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
    do { try p.run() } catch { return ["error": "could not start /bin/ls: \(error)"] }
    let child = p.processIdentifier
    var result: [String: Any] = ["childPid": Int(child)]
    let resp = responsiblePid(child)
    result["childResponsiblePid"] = resp
    result["childResponsibleExe"] = processName(resp)
    let data = out.fileHandleForReading.readDataToEndOfFile()
    let errData = err.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    result["exit"] = Int(p.terminationStatus)
    if p.terminationStatus == 0 {
        result["count"] = data.filter { $0 == 10 }.count
    } else {
        let text = String(data: errData, encoding: .utf8) ?? ""
        result["error"] = text.split(separator: ":").last.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? text
    }
    return result
}

var sleepChild: Process?

func handle(_ line: String, log: String, method: String) -> String {
    let parts = line.split(separator: " ", maxSplits: 3).map(String.init)
    guard let cmd = parts.first else { return "{}" }
    switch cmd {
    case "ping": return "pong \(getpid())"
    case "info": return jsonString(selfFacts().merging(["method": method]) { a, _ in a })
    case "kread": return jsonString(keychainRead(parts.count > 1 ? parts[1] : ""))
    case "dfile": return jsonString(["dataFile": (try? String(contentsOfFile: workDir + "/data/state.txt", encoding: .utf8)) ?? "unreadable", "buildTag": buildTag])
    case "kput":
        // K4: the saving app passes the value over the socket and the server saves its own item.
        let r = keychainSave("proto1272.k4-server-" + method, value: parts.count > 1 ? parts[1] : "", trusted: nil)
        return jsonString(r)
    case "list":
        let path = parts.count > 1 ? parts[1] : "/"
        let viaChild = parts.count > 2 && parts[2] == "child"
        var r = viaChild ? listThroughChild(path) : listFolder(path)
        r["path"] = path; r["mode"] = viaChild ? "child" : "direct"; r["pid"] = Int(getpid()); r["responsiblePid"] = responsiblePid(getpid())
        r["responsibleExe"] = processName(r["responsiblePid"] as? Int ?? -1)
        return jsonString(r)
    case "child":
        // child [process|spawn]: `process` uses Foundation.Process, `spawn` uses plain posix_spawn.
        let kind = parts.count > 1 ? parts[1] : "process"
        var pid: pid_t = 0
        if kind == "spawn" {
            var fa: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&fa)
            posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
            posix_spawn_file_actions_addopen(&fa, 1, "/dev/null", O_WRONLY, 0)
            posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, 0)
            let argv: [UnsafeMutablePointer<CChar>?] = [strdup("sleep"), strdup("600"), nil]
            if posix_spawn(&pid, "/bin/sleep", &fa, nil, argv, environ) != 0 { return "{\"error\":\"posix_spawn failed\"}" }
        } else {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sleep"); p.arguments = ["600"]
            p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return "{\"error\":\"\(error)\"}" }
            sleepChild = p
            pid = p.processIdentifier
        }
        return jsonString(["childPid": Int(pid), "serverPid": Int(getpid()), "kind": kind,
                           "childPgid": Int(getpgid(pid)), "serverPgid": Int(getpgrp()), "childSid": Int(getsid(pid)), "serverSid": Int(getsid(0))])
    case "quit":
        appendLine(jsonString(["ts": nowMs(), "ev": "exit", "code": 0]), to: log)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { exit(0) }
        return "bye"
    case "crash":
        appendLine(jsonString(["ts": nowMs(), "ev": "exit", "code": 1]), to: log)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { exit(1) }
        return "bye"
    default: return "{\"error\":\"unknown command\"}"
    }
}

func runServer(port: Int, method: String) -> Never {
    try? FileManager.default.createDirectory(atPath: workDir, withIntermediateDirectories: true)
    let log = "\(workDir)/server-\(method).jsonl"
    var start = selfFacts()
    start["ts"] = nowMs(); start["ev"] = "start"; start["method"] = method; start["port"] = port
    appendLine(jsonString(start), to: log)
    signal(SIGPIPE, SIG_IGN)
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var yes: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(port).bigEndian
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    var bound = -1
    for _ in 0..<50 {
        bound = Int(withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } })
        if bound == 0 { break }
        usleep(100_000)
    }
    guard bound == 0, listen(fd, 16) == 0 else {
        appendLine(jsonString(["ts": nowMs(), "ev": "bind-failed", "errno": Int(errno)]), to: log)
        exit(2)
    }
    appendLine(jsonString(["ts": nowMs(), "ev": "listening", "port": port]), to: log)
    while true {
        let c = accept(fd, nil, nil)
        if c < 0 { continue }
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        Thread.detachNewThread {
            if let line = readLine(c) {
                if !line.hasPrefix("ping") { appendLine(jsonString(["ts": nowMs(), "ev": "request", "line": line]), to: log) }
                writeAll(c, handle(line, log: log, method: method))
            }
            close(c)
        }
    }
}

// MARK: App mode

func spawnDetached(_ exe: String, _ argv: [String]) -> pid_t? {
    var attr: posix_spawnattr_t?
    posix_spawnattr_init(&attr)
    posix_spawnattr_setflags(&attr, Int16(0x0400)) // POSIX_SPAWN_SETSID: no controlling terminal, own session
    var fa: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&fa)
    posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_addopen(&fa, 1, "/dev/null", O_WRONLY, 0)
    posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, 0)
    let all = [exe] + argv
    let cargs: [UnsafeMutablePointer<CChar>?] = all.map { strdup($0) } + [nil]
    defer { cargs.forEach { free($0) } }
    var pid: pid_t = 0
    let rc = posix_spawn(&pid, exe, &fa, &attr, cargs, environ)
    return rc == 0 ? pid : nil
}

func serviceStatusName(_ s: SMAppService.Status) -> String {
    switch s {
    case .notRegistered: return "notRegistered"
    case .enabled: return "enabled"
    case .requiresApproval: return "requiresApproval"
    case .notFound: return "notFound"
    @unknown default: return "unknown(\(s.rawValue))"
    }
}

func service(kind: String, name: String) -> SMAppService {
    kind == "login" ? SMAppService.loginItem(identifier: name) : SMAppService.agent(plistName: name)
}

func errorFacts(_ e: Error) -> [String: Any] {
    let ns = e as NSError
    return ["domain": ns.domain, "code": ns.code, "message": ns.localizedDescription]
}

/// The client loop: pings every 100 ms and logs each change between up and down with the time. With `spawn` it also starts the
/// server itself (launch method L0) and starts it again after a crash, never after a clean exit.
func runClient(name: String, port: Int, spawn: Bool) -> Never {
    try? FileManager.default.createDirectory(atPath: workDir, withIntermediateDirectories: true)
    let log = "\(workDir)/client-\(name).jsonl"
    let stop = "\(workDir)/client-\(name).stop"
    try? FileManager.default.removeItem(atPath: stop)
    var facts = selfFacts()
    facts["ts"] = nowMs(); facts["ev"] = "client-start"; facts["name"] = name
    appendLine(jsonString(facts), to: log)
    var child: pid_t = 0
    func startServer() {
        guard spawn, let exe = Bundle.main.executablePath else { return }
        if let pid = spawnDetached(exe, ["--server", "--port", "\(port)", "--method", "l0", "--work", workDir]) {
            child = pid
            appendLine(jsonString(["ts": nowMs(), "ev": "spawned", "serverPid": Int(pid), "responsibleOfServer": responsiblePid(pid)]), to: log)
        }
    }
    startServer()
    var up: Bool? = nil
    var lastPid = ""
    while !FileManager.default.fileExists(atPath: stop) {
        if spawn, child > 0 {
            var status: Int32 = 0
            if waitpid(child, &status, WNOHANG) == child {
                let clean = (status & 0x7f) == 0 && ((status >> 8) & 0xff) == 0
                appendLine(jsonString(["ts": nowMs(), "ev": "server-exited", "status": Int(status), "clean": clean]), to: log)
                child = 0
                if !clean { startServer() }
            }
        }
        let reply = request(port: port, line: "ping", timeout: 0.3)
        let isUp = reply.hasPrefix("pong")
        if isUp != up || (isUp && reply != lastPid) {
            appendLine(jsonString(["ts": nowMs(), "ev": isUp ? "up" : "down", "reply": reply]), to: log)
            up = isUp; lastPid = isUp ? reply : ""
        }
        usleep(100_000)
    }
    appendLine(jsonString(["ts": nowMs(), "ev": "client-stop"]), to: log)
    exit(0)
}

func runApp(_ cmd: String, _ rest: [String]) -> [String: Any] {
    switch cmd {
    case "info":
        return selfFacts()
    case "kcreate":
        return ["created": createKeychain() != nil, "file": kcFile()]
    case "ksave":
        // ksave <service> <value> [trusted path...]
        guard rest.count >= 2 else { return ["error": "usage"] }
        let trusted = rest.count > 2 ? Array(rest[2...]).filter { !$0.hasPrefix("--") } : nil
        return keychainSave(rest[0], value: rest[1], trusted: trusted?.isEmpty == true ? nil : trusted)
    case "kread":
        return keychainRead(rest.first ?? "")
    case "register", "unregister", "status":
        // <cmd> <agent|login> <plist name or helper bundle id>
        guard rest.count >= 2 else { return ["error": "usage"] }
        let svc = service(kind: rest[0], name: rest[1])
        var out: [String: Any] = ["kind": rest[0], "name": rest[1], "before": serviceStatusName(svc.status)]
        if cmd == "register", svc.status != .notRegistered {
            // A registration left by an earlier build of this bundle id is stale: start from a clean one.
            out["resetFirst"] = true
            try? svc.unregister()
        }
        do {
            if cmd == "register" { try svc.register() } else if cmd == "unregister" { try svc.unregister() }
            out["ok"] = true
        } catch {
            out["ok"] = false; out["error"] = errorFacts(error)
        }
        out["status"] = serviceStatusName(svc.status)
        return out
    case "spawn":
        // L0 without a supervisor: start the server as a detached child and return. <spawn> <port>
        guard let port = rest.first, let exe = Bundle.main.executablePath else { return ["error": "usage"] }
        let pid = spawnDetached(exe, ["--server", "--port", port, "--method", "l0", "--work", workDir])
        return ["serverPid": Int(pid ?? -1), "responsibleOfServer": pid.map { responsiblePid($0) } ?? -1]
    case "handover":
        // K4: read the item the app saved and pass the value to the server over the socket.
        guard let port = rest.first.flatMap({ Int($0) }) else { return ["error": "usage"] }
        let read = keychainRead("proto1272.k4-app")
        guard let value = read["value"] as? String else { return ["appRead": read, "error": "app could not read its own item"] }
        let reply = request(port: port, line: "kput \(value)", timeout: 5)
        return ["appRead": read, "serverSaveReply": reply]
    case "upd-v1":
        // The old build: one process. Saves an item and writes a data file.
        let save = keychainSave("proto1272.upd", value: "proto-not-a-secret-upd", trusted: nil)
        let dataDir = workDir + "/data"
        try? FileManager.default.createDirectory(atPath: dataDir, withIntermediateDirectories: true)
        try? "data written by \(buildTag)".write(toFile: dataDir + "/state.txt", atomically: true, encoding: .utf8)
        return ["save": save, "buildTag": buildTag]
    case "upd-read":
        let data = try? String(contentsOfFile: workDir + "/data/state.txt", encoding: .utf8)
        return ["item": keychainRead("proto1272.upd"), "dataFile": data ?? "unreadable", "buildTag": buildTag, "exe": Bundle.main.executablePath ?? "?"]
    default:
        return ["error": "unknown app command \(cmd)"]
    }
}

// MARK: Tool mode

func runTool(_ rest: [String]) {
    guard let cmd = rest.first else { return }
    switch cmd {
    case "now": print(nowMs())
    case "req":
        // req <port> <timeout seconds> <line...>
        guard rest.count >= 4, let port = Int(rest[1]), let t = Double(rest[2]) else { print("usage"); exit(64) }
        print(request(port: port, line: rest[3...].joined(separator: " "), timeout: t))
    case "resp":
        guard let pid = rest.count > 1 ? Int(rest[1]) : nil else { exit(64) }
        let r = responsiblePid(pid_t(pid))
        print(jsonString(["pid": pid, "responsiblePid": r, "responsibleExe": processName(r)]))
    case "sig":
        print(jsonString(signature(of: rest.count > 1 ? rest[1] : "")))
    case "windows":
        // Owner names of on-screen windows need no permission. Dialogs sit above layer 0.
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        var counts: [String: Int] = [:]
        for w in list where (w[kCGWindowLayer as String] as? Int ?? 0) > 0 {
            counts["\(w[kCGWindowOwnerName as String] as? String ?? "?"):\(w[kCGWindowLayer as String] as? Int ?? 0)", default: 0] += 1
        }
        print(jsonString(counts))
    default: print("unknown tool command"); exit(64)
    }
}

// MARK: Entry

/// The probe reads no ironpet data. Still, a run never gets near the real ~/.ironpet: the variables name a throwaway folder in the work
/// folder, and a value inside ~/.ironpet stops the run. A job that launchd starts without them (the L3 helper) gets the default.
func guardIronpetRoot() {
    let real = (NSHomeDirectory() as NSString).appendingPathComponent(".ironpet")
    for (name, leaf) in [("IRONPET_ROOT", "ironpet-root"), ("IRONPET_DESKTOP_CONFIG", "ironpet-desktop-config")] {
        let value = ProcessInfo.processInfo.environment[name] ?? ""
        let path = value.isEmpty ? workDir + "/" + leaf : value
        let std = URL(fileURLWithPath: path).standardizedFileURL.path
        if std == real || std.hasPrefix(real + "/") {
            FileHandle.standardError.write(Data("refusing to run: \(name) is inside ~/.ironpet\n".utf8))
            exit(64)
        }
        if value.isEmpty { setenv(name, path, 1) }
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }
}
if !(args.count > 1 && args[1] == "tool") { guardIronpetRoot() }

setvbuf(stdout, nil, _IOLBF, 0)
if args.count > 1, args[1] == "tool" {
    runTool(Array(args.dropFirst(2)))
    exit(0)
}
if args.contains("--server") {
    runServer(port: Int(opt("--port") ?? "") ?? 47960, method: opt("--method") ?? "server")
}
if let id = Bundle.main.bundleIdentifier, id.hasSuffix(".helper") {
    // L3: the login item helper is started by launchd without arguments. Its port and method come from its Info.plist.
    let port = (Bundle.main.object(forInfoDictionaryKey: "Proto1272Port") as? NSNumber)?.intValue ?? 47964
    runServer(port: port, method: (Bundle.main.object(forInfoDictionaryKey: "Proto1272Method") as? String) ?? "l3")
}
if args.count > 2, args[1] == "app" {
    if args[2] == "client" {
        runClient(name: opt("--name") ?? "client", port: Int(opt("--port") ?? "") ?? 47960, spawn: args.contains("--spawn"))
    }
    var rest = Array(args.dropFirst(3))
    for flag in ["--out", "--work"] {
        if let i = rest.firstIndex(of: flag), i + 1 < rest.count { rest.removeSubrange(i...(i + 1)) }
    }
    var result = runApp(args[2], rest)
    result["ts"] = nowMs()
    let text = jsonString(result)
    if let out = opt("--out") { try? text.write(toFile: out, atomically: true, encoding: .utf8) }
    print(text)
    exit(0)
}
print("usage: probe app <command> | probe --server --port N | probe tool <command>")
exit(64)
