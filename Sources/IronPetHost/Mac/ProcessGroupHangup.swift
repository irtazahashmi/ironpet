import Foundation

/// Ends what a terminal started, the way a closing terminal does: SIGHUP first, SIGKILL after a grace period for what is still alive.
/// A pseudo-terminal child is a session leader, so its process id is also its group id. An interactive shell puts each background job
/// in a group of its own, so the group alone misses `sleep 60 &`. The members of the terminal are therefore every process whose
/// controlling terminal is the pseudo-terminal, plus the group. A process that left with `setsid` (a tmux server, `nohup` plus
/// `setsid`) has no controlling terminal any more, so it is not a member and keeps running.
package enum ProcessGroupHangup {
    package static let grace: TimeInterval = 2

    /// A process and when it started, so a pid that was reused during the grace period is not killed by mistake.
    /// Two members are equal when pid and start time match. `group` is where the process was when it was listed.
    package struct Member: Hashable {
        package var pid: pid_t
        package var startSeconds: Int
        package var startMicroseconds: Int
        package var group: pid_t

        package static func == (lhs: Member, rhs: Member) -> Bool {
            lhs.pid == rhs.pid && lhs.startSeconds == rhs.startSeconds && lhs.startMicroseconds == rhs.startMicroseconds
        }

        package func hash(into hasher: inout Hasher) {
            hasher.combine(pid)
            hasher.combine(startSeconds)
            hasher.combine(startMicroseconds)
        }
    }

    /// The device number of the pseudo-terminal's slave side, which is what each member has as its controlling terminal.
    package static func slaveDevice(master: Int32) -> dev_t? {
        guard master >= 0, let name = ptsname(master) else { return nil }
        var info = stat()
        return stat(name, &info) == 0 ? info.st_rdev : nil
    }

    /// Every process on the machine, with its controlling terminal. The table can grow between the size query and the read, so a
    /// read that fails with ENOMEM retries with a larger buffer.
    private static func processes() -> [kinfo_proc] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        let stride = MemoryLayout<kinfo_proc>.stride
        for _ in 0..<5 {
            var size = 0
            guard sysctl(&mib, 3, nil, &size, nil, 0) == 0 else { return [] }
            var list = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 64)
            size = list.count * stride
            if sysctl(&mib, 3, &list, &size, nil, 0) == 0 { return Array(list.prefix(size / stride)) }
            if errno != ENOMEM { return [] }
        }
        return []
    }

    private static func member(_ process: kinfo_proc) -> Member {
        Member(pid: process.kp_proc.p_pid, startSeconds: Int(process.kp_proc.p_starttime.tv_sec),
               startMicroseconds: Int(process.kp_proc.p_starttime.tv_usec), group: process.kp_eproc.e_pgid)
    }

    /// The processes that belong to a terminal: those whose controlling terminal is `device`, and those in process group `group`.
    /// Neither the app itself nor pid 1 and below ever belong.
    package static func members(onTTY device: dev_t?, group: pid_t = 0) -> [Member] {
        processes().filter { process in
            let pid = process.kp_proc.p_pid
            guard pid > 1, pid != getpid() else { return false }
            return (device.map { process.kp_eproc.e_tdev == $0 } ?? false) || (group > 1 && process.kp_eproc.e_pgid == group)
        }.map(member)
    }

    /// Whether any process of the group still exists, a zombie included.
    package static func isAlive(group: pid_t) -> Bool { group > 1 && killpg(group, 0) == 0 }

    /// Sends SIGHUP to every process of the terminal now, and SIGKILL after `grace` seconds to what is still alive.
    /// The members are listed before anything is signalled, because the kernel drops the controlling terminal of the others once the
    /// session leader exits. Nothing is signalled by number alone. After the grace period a process gets SIGKILL only if its pid and
    /// start time still match the list, and the group gets `killpg` only while a listed member of it is still that same process, so a
    /// pid or a terminal number that was reused meanwhile is left alone. `finished` runs after the SIGKILL step.
    package static func hangUp(group: pid_t, tty: dev_t? = nil, grace: TimeInterval = ProcessGroupHangup.grace,
                       queue: DispatchQueue = .global(qos: .utility), finished: (@Sendable () -> Void)? = nil) {
        let snapshot = members(onTTY: tty, group: group)
        guard !snapshot.isEmpty else { finished?(); return }
        // Only a group that has a listed member is the terminal's own group, whatever the number was reused for since.
        let ownGroup = group > 1 && snapshot.contains { $0.group == group }
        if ownGroup { killpg(group, SIGHUP) }
        for member in snapshot { kill(member.pid, SIGHUP) }
        queue.asyncAfter(deadline: .now() + grace) {
            let live = Set(processes().map(member))
            let survivors = snapshot.filter { live.contains($0) }
            if ownGroup, survivors.contains(where: { $0.group == group }) { killpg(group, SIGKILL) }
            for member in survivors { kill(member.pid, SIGKILL) }
            finished?()
        }
    }
}
