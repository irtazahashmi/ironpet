import Foundation

/// Whether `path` starts at a root: `/` on the Mac and Linux, and also a drive letter (`C:/` or `C:\`) or `\\` on Windows.
package func isAbsolutePath(_ path: String) -> Bool {
    if path.hasPrefix("/") { return true }
    #if os(Windows)
    let bytes = Array(path.utf8.prefix(3))
    if bytes.count == 3, bytes[1] == UInt8(ascii: ":"), bytes[2] == UInt8(ascii: "/") || bytes[2] == UInt8(ascii: "\\"),
       (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(bytes[0] & 0xDF) { return true }
    return path.hasPrefix("\\\\")
    #else
    return false
    #endif
}
