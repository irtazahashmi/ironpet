import Foundation

/// Sets an environment variable of this process. Windows has `_putenv_s` where POSIX has `setenv`.
func setEnvironment(_ name: String, _ value: String) {
    #if os(Windows)
    _ = _putenv_s(name, value)
    #else
    setenv(name, value, 1)
    #endif
}
