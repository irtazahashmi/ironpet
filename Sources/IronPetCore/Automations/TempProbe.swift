import Foundation

// TEMPORARY: progress marks for the Windows crash hunt. Removed once the QuickJS tests pass there.
func ironpetProbe(_ text: String) { FileHandle.standardError.write(Data("PROBE \(text)\n".utf8)) }
