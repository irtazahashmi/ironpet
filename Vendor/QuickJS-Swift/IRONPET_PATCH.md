# Local copy of QuickJS-Swift 1.0.0

Copied from https://github.com/zqqf16/QuickJS-Swift at revision 5f13d42d81c308d5b70786340c0cd113b78e6315 (tests and CI files left out).

One change, in `Sources/QuickJSC/quickjs.c`: `build_backtrace` holds its own reference to the error object while it runs.
Without it, a script that fills the memory limit with small objects crashes the process with SIGSEGV. The backtrace code
needs small allocations, those fail at the limit, and the new out of memory error frees the error object being filled in.
See `AutomationScriptTests.testRunningOutOfMemoryOnSmallObjectsFailsWithoutCrashing`.

Remove this directory and go back to the upstream package once upstream QuickJS fixes `build_backtrace`.

## Windows

One change in `Sources/QuickJSC/quickjs.c`: `JSClosureVar.closure_type` is a `uint8_t` bit field, not a `JSClosureTypeEnum` one. On Windows clang an enum is a signed `int`, so a 3 bit field read back 4 to 7 as negative values, and `js_closure2` took its `default: abort()` for every module that imports one (`import ... from "host"`).


The package builds on Windows with the Swift toolchain (clang, UCRT), which has none of the POSIX headers QuickJS includes. The C sources are unchanged for this. `Sources/QuickJSC/win_compat/` holds replacement headers, found only when building for Windows (`headerSearchPath` in `Package.swift` with a `.windows` condition):

- `pthread.h`: mutexes on `SRWLOCK`, condition variables on `CONDITION_VARIABLE`, detached threads on `_beginthreadex`.
- `sys/time.h`: `gettimeofday` and `clock_gettime`.
- `unistd.h`: the `io.h`, `direct.h` and `process.h` names, `ssize_t`, `mode_t`, the `S_IS*` macros, `lstat` as `stat`, `usleep`.
- `dirent.h`: `opendir`, `readdir` and `closedir` on `FindFirstFileW`.
- `utime.h`: `utime` as `_utime`.
