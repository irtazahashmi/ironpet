#if os(Windows)
/// Windows has no `pid_t`. The code that names a process id keeps its POSIX type name.
package typealias pid_t = Int32
#endif
