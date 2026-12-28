import Foundation
import IronPetCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// One process, as the system knows it: the pid, when it started and the file it runs. A pid alone is not enough to find a process
/// again, because the system reuses pids. The start time and the path tell a reused pid from the process that was recorded.
package struct ProcessIdentity: Codable, Equatable, Sendable {
    package init(pid: Int32, start: Int64, path: String) {
        self.pid = pid
        self.start = start
        self.path = path
    }

    package var pid: Int32
    /// Microseconds since the epoch on macOS, clock ticks since boot on Linux. Only equality counts.
    package var start: Int64
    package var path: String
}

package protocol ProcessTable: Sendable {
    func identity(of pid: Int32) -> ProcessIdentity?
}

/// The real process table: `proc_pidinfo` on macOS, `/proc` on Linux. Windows has no process groups, so it knows nothing.
package struct SystemProcessTable: ProcessTable {
    package init() {}

    package func identity(of pid: Int32) -> ProcessIdentity? {
        #if canImport(Darwin)
        var info = proc_bsdinfo()
        let size = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
        guard size == Int32(MemoryLayout<proc_bsdinfo>.size) else { return nil }
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        return ProcessIdentity(pid: pid, start: Int64(info.pbi_start_tvsec) * 1_000_000 + Int64(info.pbi_start_tvusec), path: String(cString: path))
        #elseif canImport(Glibc)
        guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
              // The name in parentheses can hold spaces, so the fields start after the last ")".
              let close = stat.lastIndex(of: ")") else { return nil }
        let fields = stat[stat.index(after: close)...].split(separator: " ")
        // `fields` starts at field 3 (state), so field 22 (starttime) is index 19.
        guard fields.count > 19, let start = Int64(fields[19]),
              let path = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/exe") else { return nil }
        return ProcessIdentity(pid: pid, start: start, path: path)
        #else
        return nil
        #endif
    }
}

/// The process groups the host started, kept in `agent-groups.json` so a host that is killed leaves a record the next one can act on.
/// Every agent and every command the host runs leads its own group, and an agent's children stay in it. The host sends a signal to the
/// group, so what an agent started goes with it. There are no process groups on Windows, so nothing is recorded there.
package final class AgentGroups: @unchecked Sendable {
    package init(file: URL, table: ProcessTable = SystemProcessTable(), signalGroup: @escaping @Sendable (Int32, Int32) -> Int32 = AgentGroups.systemSignalGroup,
                 pause: @escaping @Sendable (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) {
        self.file = file
        self.table = table
        self.signalGroup = signalGroup
        self.pause = pause
    }

    /// `killpg`, which Windows has not: there nothing is recorded, so nothing is ever signalled.
    package static let systemSignalGroup: @Sendable (Int32, Int32) -> Int32 = {
        #if os(Windows)
        _ = ($0, $1)
        return -1
        #else
        return killpg($0, $1)
        #endif
    }

    private let file: URL
    private let table: ProcessTable
    private let signalGroup: @Sendable (Int32, Int32) -> Int32
    private let pause: @Sendable (TimeInterval) -> Void
    private let lock = NSLock()
    private var entries: [ProcessIdentity] = []

    /// The records on disk, for a test.
    package var recorded: [ProcessIdentity] { lock.lock(); defer { lock.unlock() }; return entries }

    /// Records the group that `pid` leads. Does nothing when the system cannot name the process.
    package func record(pid: Int32) {
        #if !os(Windows)
        guard pid > 1, let identity = table.identity(of: pid) else { return }
        lock.lock()
        entries.removeAll { $0.pid == pid }
        entries.append(identity)
        save()
        lock.unlock()
        #endif
    }

    /// The leader `pid` ended. Its record goes unless members of its group still run, which `stopAll` must still reach.
    package func leaderExited(pid: Int32) {
        lock.lock()
        defer { lock.unlock() }
        guard entries.contains(where: { $0.pid == pid }) else { return }
        if signalGroup(pid, 0) == 0 { return }
        entries.removeAll { $0.pid == pid }
        save()
    }

    /// At start: stops the groups a host that died left behind. A group counts only while its leader still has the recorded start time
    /// and path, so a pid the system gave to another process since is left alone. Returns the pids it signalled.
    @discardableResult
    package func sweep(grace: TimeInterval = 2) -> [Int32] {
        lock.lock()
        let old = (try? JSONDecoder().decode([ProcessIdentity].self, from: Data(contentsOf: file))) ?? []
        entries = []
        save()
        lock.unlock()
        let alive = old.filter { table.identity(of: $0.pid) == $0 }
        stop(groups: alive.map(\.pid), grace: grace) { [table] pid in table.identity(of: pid) == alive.first { $0.pid == pid } }
        return alive.map(\.pid)
    }

    /// SIGTERM to every group this host started, SIGKILL after `grace` seconds to what is left.
    package func stopAll(grace: TimeInterval = 2) {
        lock.lock()
        let groups = entries.map(\.pid)
        entries = []
        save()
        lock.unlock()
        stop(groups: groups, grace: grace) { [signalGroup] pid in signalGroup(pid, 0) == 0 }
    }

    private func stop(groups: [Int32], grace: TimeInterval, stillThere: (Int32) -> Bool) {
        guard !groups.isEmpty else { return }
        for group in groups { _ = signalGroup(group, SIGTERM) }
        var waited: TimeInterval = 0
        while waited < grace, groups.contains(where: stillThere) {
            pause(0.1)
            waited += 0.1
        }
        // The group is checked once more, so a pid that left meanwhile is not signalled.
        for group in groups where stillThere(group) { _ = signalGroup(group, SIGKILL) }
    }

    private func save() {
        #if !os(Windows)
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: file, options: .atomic)
        #endif
    }
}

/// Starts every process through `inner` and records the group each one leads.
package struct GroupRecordingSpawner: ProcessSpawner {
    package init(inner: ProcessSpawner, groups: AgentGroups) {
        self.inner = inner
        self.groups = groups
    }

    private let inner: ProcessSpawner
    private let groups: AgentGroups

    package var isSupported: Bool { inner.isSupported }

    package func shell(command: String, environment: [String: String]?) throws -> RunningProcess {
        try spawn(.shell(command, environment: environment))
    }

    package func spawn(_ spec: ProcessSpec) throws -> RunningProcess {
        let process = try inner.spawn(spec)
        if spec.ownProcessGroup {
            let pid = process.pid, groups = groups
            groups.record(pid: pid)
            process.whenExited { _ in groups.leaderExited(pid: pid) }
        }
        return process
    }
}
