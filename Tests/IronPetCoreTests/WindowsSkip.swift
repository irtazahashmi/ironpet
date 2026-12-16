/// True when the tests run on Windows. Swift Testing traits take a condition, and `#if` cannot go inside an argument list.
let runsOnWindows: Bool = {
    #if os(Windows)
    return true
    #else
    return false
    #endif
}()
