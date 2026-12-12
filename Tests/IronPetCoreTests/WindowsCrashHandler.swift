// TEMPORARY: prints where a crashing test process died on Windows. Remove once the QuickJS tests pass there.
#if os(Windows)
import WinSDK
import Foundation

private func ironpetCrashFilter(_ info: UnsafeMutablePointer<_EXCEPTION_POINTERS>?) -> LONG {
    guard let info, let record = info.pointee.ExceptionRecord, let context = info.pointee.ContextRecord else { return 0 }
    let base = UInt64(UInt(bitPattern: GetModuleHandleW(nil)))
    var size: UInt64 = 0
    if base != 0 {
        let header = UnsafeRawPointer(bitPattern: UInt(base))!
        let peOffset = Int(header.load(fromByteOffset: 0x3C, as: UInt32.self))
        size = UInt64(header.load(fromByteOffset: peOffset + 24 + 56, as: UInt32.self))
    }
    var text = "CRASH code=0x\(String(record.pointee.ExceptionCode, radix: 16)) rip=0x\(String(context.pointee.Rip, radix: 16)) base=0x\(String(base, radix: 16)) size=0x\(String(size, radix: 16))\n"
    text += "CRASH rip_rva=0x\(String(context.pointee.Rip &- base, radix: 16))\n"
    let rsp = UnsafePointer<UInt64>(bitPattern: UInt(context.pointee.Rsp))
    if let rsp {
        var hits: [String] = []
        for i in 0..<4000 {
            let value = rsp[i]
            if value >= base && value < base + size { hits.append("0x" + String(value - base, radix: 16)) }
            if hits.count >= 60 { break }
        }
        text += "CRASH stack_rvas=" + hits.joined(separator: " ") + "\n"
    }
    FileHandle.standardError.write(Data(text.utf8))
    return 0
}

let ironpetCrashHandlerInstalled: Bool = {
    SetUnhandledExceptionFilter(ironpetCrashFilter)
    return true
}()
#else
let ironpetCrashHandlerInstalled = true
#endif
