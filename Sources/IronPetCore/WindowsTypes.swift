#if os(Windows)
/// Windows has no `pid_t`. The code that names a process id keeps its POSIX type name.
package typealias pid_t = Int32
/// The signal number `ProcessSpawner.signalGroup` takes. Windows has no signals; the host's spawner maps it to terminating the process.
package let SIGKILL: Int32 = 9
#endif
