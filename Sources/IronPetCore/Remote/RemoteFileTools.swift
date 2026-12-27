import Foundation

/// What the agent of a Mac with "Run commands and change files on this Mac" on has read: the SHA-256 of each file it read or wrote,
/// per device and resolved path. `files_edit` refuses a file that is not here or whose bytes differ. It lives in memory, so a restart
/// of the app means the agent reads again before it edits.
package final class RemoteReadLedger: @unchecked Sendable {
    package init() {}

    private let lock = NSLock()
    private var hashes: [String: String] = [:]

    private func key(_ device: String, _ path: String) -> String { device + "\n" + path }

    package func record(device: String, path: String, hash: String) {
        lock.lock()
        hashes[key(device, path)] = hash
        lock.unlock()
    }

    package func hash(device: String, path: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return hashes[key(device, path)]
    }
}

/// The file tools of a Mac with the control switch on. They read and write anywhere the Mac's user can, with no folder or secret-file
/// limit. Foundation only, so the Windows and Linux build has them too.
package enum RemoteFileTools {
    package static let defaultLines = 2000
    package static let maxReplyBytes = 256 * 1024
    package static let maxFileBytes = 32 * 1024 * 1024
    package static let maxListEntries = 1000
    package static let maxDepth = 5
    package static let maxMatches = 200
    package static let maxSearchFileBytes = 2 * 1024 * 1024

    private static func fail(_ message: String) -> Result<String, RemoteFailure> { .failure(.invalid(message)) }

    // MARK: Paths

    /// An absolute path, or one that starts with `~/`, with symlinks resolved so a write goes to the target and not over the link.
    package static func resolve(_ arguments: [String: Any], key: String = "path") -> Result<String, RemoteFailure> {
        guard let raw = arguments[key] as? String, !raw.isEmpty else { return .failure(.invalid("\(key) is required")) }
        var path = raw
        if path == "~" || path.hasPrefix("~/") { path = NSHomeDirectory() + String(path.dropFirst()) }
        guard path.hasPrefix("/") else {
            return .failure(.invalid("\(key) must be an absolute path or start with ~/, not \"\(raw)\""))
        }
        return .success(URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path)
    }

    private static func hash(_ data: Data) -> String {
        RemoteHash.hex(data)
    }

    private static func isDirectory(_ path: String) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
    }

    /// The text of a file, or a failure for a missing, large or binary file.
    private static func load(_ path: String, tool: String) -> Result<(data: Data, text: String), RemoteFailure> {
        guard FileManager.default.fileExists(atPath: path) else { return .failure(RemoteFailure(status: 404, code: "not_found", message: "no file at \(path)")) }
        guard !isDirectory(path) else { return .failure(.invalid("\(path) is a folder; use files_list")) }
        let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.intValue ?? 0
        guard size <= maxFileBytes else {
            return .failure(RemoteFailure(status: 415, code: "unsupported", message: "\(tool) does not read files over \(maxFileBytes / 1_048_576) MiB"))
        }
        guard let data = FileManager.default.contents(atPath: path) else { return .failure(.invalid("could not read \(path)")) }
        guard isText(data), let text = String(data: data, encoding: .utf8) else {
            return .failure(RemoteFailure(status: 415, code: "unsupported", message: "\(tool) reads text files only; \(path) is binary"))
        }
        return .success((data, text))
    }

    private static func isText(_ data: Data) -> Bool { !data.prefix(8192).contains(0) && String(data: data, encoding: .utf8) != nil }

    // MARK: files_read

    /// `{path, offset?, limit?}`. The reply starts with "lines a-b of N". It is cut at 256 KiB and says so.
    package static func read(_ arguments: [String: Any], device: String, ledger: RemoteReadLedger) -> Result<String, RemoteFailure> {
        let path: String
        switch resolve(arguments) { case .success(let value): path = value; case .failure(let failure): return .failure(failure) }
        let loaded: (data: Data, text: String)
        switch load(path, tool: "files_read") { case .success(let value): loaded = value; case .failure(let failure): return .failure(failure) }
        ledger.record(device: device, path: path, hash: hash(loaded.data))
        let offset = (arguments["offset"] as? Int) ?? 1
        let limit = (arguments["limit"] as? Int) ?? defaultLines
        guard offset >= 1 else { return fail("offset starts at 1") }
        guard limit >= 1 else { return fail("limit must be at least 1") }
        var lines = loaded.text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        let total = lines.count
        if total == 0 { return .success("lines 0-0 of 0\n") }
        guard offset <= total else { return fail("offset \(offset) is past the end; \(path) has \(total) lines") }
        let last = min(total, offset + limit - 1)
        var body = lines[(offset - 1)..<last].joined(separator: "\n")
        var cut = false
        if body.utf8.count > maxReplyBytes {
            body = String(decoding: Array(body.utf8.prefix(maxReplyBytes)), as: UTF8.self)
            cut = true
        }
        var reply = "lines \(offset)-\(last) of \(total)\n" + body
        if cut { reply += "\n[the reply is cut at \(maxReplyBytes / 1024) KiB; read on with a larger offset]" }
        return .success(reply)
    }

    // MARK: files_write

    /// `{path, content}`. Creates the parent folders, writes atomically and keeps the file's permissions.
    package static func write(_ arguments: [String: Any], device: String, ledger: RemoteReadLedger) -> Result<String, RemoteFailure> {
        let path: String
        switch resolve(arguments) { case .success(let value): path = value; case .failure(let failure): return .failure(failure) }
        guard let content = arguments["content"] as? String else { return fail("content is required") }
        guard !isDirectory(path) else { return fail("\(path) is a folder") }
        let data = Data(content.utf8)
        do {
            try store(data, at: path)
        } catch {
            return .failure(RemoteFailure(status: 500, code: "write_failed", message: "could not write \(path): \(error.localizedDescription)"))
        }
        ledger.record(device: device, path: path, hash: hash(data))
        return .success("Wrote \(data.count) bytes to \(path)")
    }

    private static func store(_ data: Data, at path: String) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let permissions = (try? FileManager.default.attributesOfItem(atPath: path))?[.posixPermissions]
        try data.write(to: url, options: .atomic)
        if let permissions { try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: path) }
    }

    // MARK: files_edit

    /// `{path, old_text, new_text, replace_all?}`. Needs the file to be read, and unchanged since.
    package static func edit(_ arguments: [String: Any], device: String, ledger: RemoteReadLedger) -> Result<String, RemoteFailure> {
        let path: String
        switch resolve(arguments) { case .success(let value): path = value; case .failure(let failure): return .failure(failure) }
        guard let old = arguments["old_text"] as? String, !old.isEmpty else { return fail("old_text is required and cannot be empty") }
        guard let new = arguments["new_text"] as? String else { return fail("new_text is required") }
        guard old != new else { return fail("old_text and new_text are the same") }
        let replaceAll = arguments["replace_all"] as? Bool ?? false
        guard let known = ledger.hash(device: device, path: path) else {
            return .failure(RemoteFailure(status: 409, code: "not_read", message: "read \(path) with files_read before you edit it"))
        }
        let loaded: (data: Data, text: String)
        switch load(path, tool: "files_edit") { case .success(let value): loaded = value; case .failure(let failure): return .failure(failure) }
        guard hash(loaded.data) == known else {
            return .failure(RemoteFailure(status: 409, code: "changed", message: "\(path) changed since you read it; read it again before you edit"))
        }
        let count = loaded.text.components(separatedBy: old).count - 1
        guard count > 0 else { return fail("old_text was not found in \(path)") }
        guard count == 1 || replaceAll else {
            return fail("old_text was found \(count) times in \(path); add surrounding text to make it unique, or set replace_all to true")
        }
        let text = replaceAll ? loaded.text.replacingOccurrences(of: old, with: new)
                              : loaded.text.replacingOccurrences(of: old, with: new, range: loaded.text.range(of: old))
        let data = Data(text.utf8)
        do {
            try store(data, at: path)
        } catch {
            return .failure(RemoteFailure(status: 500, code: "write_failed", message: "could not write \(path): \(error.localizedDescription)"))
        }
        ledger.record(device: device, path: path, hash: hash(data))
        return .success("Edited \(path): replaced \(replaceAll ? count : 1) place\(replaceAll && count != 1 ? "s" : "")")
    }

    // MARK: files_list

    /// `{path, depth?}`. One line per entry: type (`d`, `f`, `l`), size in bytes, modified time (UTC) and the path under the folder.
    package static func list(_ arguments: [String: Any]) -> Result<String, RemoteFailure> {
        let path: String
        switch resolve(arguments) { case .success(let value): path = value; case .failure(let failure): return .failure(failure) }
        let depth = min(max((arguments["depth"] as? Int) ?? 1, 1), maxDepth)
        guard isDirectory(path) else { return .failure(RemoteFailure(status: 404, code: "not_found", message: "no folder at \(path)")) }
        let formatter = ISO8601DateFormatter()
        var lines: [String] = []
        var cut = false
        func walk(_ folder: String, prefix: String, level: Int) {
            guard !cut, let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return }
            for name in names.sorted() {
                if lines.count >= maxListEntries { cut = true; return }
                let full = folder + "/" + name
                let attributes = (try? FileManager.default.attributesOfItem(atPath: full)) ?? [:]
                let type = attributes[.type] as? FileAttributeType
                let kind = type == .typeDirectory ? "d" : type == .typeSymbolicLink ? "l" : "f"
                let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
                let modified = (attributes[.modificationDate] as? Date).map(formatter.string) ?? "-"
                lines.append("\(kind) \(kind == "d" ? "-" : String(size)) \(modified) \(prefix)\(name)\(kind == "d" ? "/" : "")")
                if kind == "d", level < depth { walk(full, prefix: prefix + name + "/", level: level + 1) }
            }
        }
        walk(path, prefix: "", level: 1)
        var reply = lines.isEmpty ? "\(path) is empty" : lines.joined(separator: "\n")
        if cut { reply += "\n[the list is cut at \(maxListEntries) entries; list a deeper folder]" }
        return .success(reply)
    }

    // MARK: files_search

    /// `{pattern, path, glob?, ignore_case?}`. Lines as `path:line: text`. Skips `.git`, binary files and files over 2 MiB.
    package static func search(_ arguments: [String: Any]) -> Result<String, RemoteFailure> {
        guard let pattern = arguments["pattern"] as? String, !pattern.isEmpty else { return fail("pattern is required") }
        let path: String
        switch resolve(arguments) { case .success(let value): path = value; case .failure(let failure): return .failure(failure) }
        let regex: NSRegularExpression
        do {
            regex = try NSRegularExpression(pattern: pattern, options: (arguments["ignore_case"] as? Bool ?? false) ? [.caseInsensitive] : [])
        } catch { return fail("pattern is not a valid regular expression: \(error.localizedDescription)") }
        var globRegex: NSRegularExpression?
        if let glob = arguments["glob"] as? String, !glob.isEmpty {
            guard let compiled = try? NSRegularExpression(pattern: globPattern(glob)) else { return fail("glob is not valid") }
            globRegex = compiled
        }
        guard FileManager.default.fileExists(atPath: path) else { return .failure(RemoteFailure(status: 404, code: "not_found", message: "nothing at \(path)")) }
        var files: [String] = []
        if isDirectory(path) {
            guard let walker = FileManager.default.enumerator(atPath: path) else { return fail("could not read \(path)") }
            while let relative = walker.nextObject() as? String {
                let name = (relative as NSString).lastPathComponent
                let full = path + "/" + relative
                if name == ".git" { walker.skipDescendants(); continue }
                guard !isDirectory(full) else { continue }
                if let globRegex {
                    let subject = globSubject(relative, glob: arguments["glob"] as? String ?? "")
                    guard globRegex.firstMatch(in: subject, range: NSRange(subject.startIndex..., in: subject)) != nil else { continue }
                }
                files.append(full)
            }
            files.sort()
        } else {
            files = [path]
        }
        var matches: [String] = []
        var cut = false
        search: for file in files {
            let size = ((try? FileManager.default.attributesOfItem(atPath: file))?[.size] as? NSNumber)?.intValue ?? 0
            guard size <= maxSearchFileBytes, let data = FileManager.default.contents(atPath: file), isText(data),
                  let text = String(data: data, encoding: .utf8) else { continue }
            for (index, line) in text.components(separatedBy: "\n").enumerated()
            where regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                if matches.count >= maxMatches { cut = true; break search }
                matches.append("\(file):\(index + 1): \(line.count > 300 ? String(line.prefix(300)) + "…" : line)")
            }
        }
        var reply = matches.isEmpty ? "no matches" : matches.joined(separator: "\n")
        if cut { reply += "\n[the search is cut at \(maxMatches) matches; narrow the path or the pattern]" }
        return .success(reply)
    }

    /// A glob with a `/` matches the path under the folder, one without matches the file name. `*` stays inside a name, `**` crosses folders.
    private static func globSubject(_ relative: String, glob: String) -> String { glob.contains("/") ? relative : (relative as NSString).lastPathComponent }

    private static func globPattern(_ glob: String) -> String {
        var out = "^"
        var index = glob.startIndex
        while index < glob.endIndex {
            let character = glob[index]
            let next = glob.index(after: index)
            switch character {
            case "*":
                if next < glob.endIndex, glob[next] == "*" {
                    let after = glob.index(after: next)
                    // "**/" also matches no folder at all, so "**/*.swift" finds a file at the top of the searched folder.
                    if after < glob.endIndex, glob[after] == "/" { out += "(.*/)?"; index = glob.index(after: after); continue }
                    out += ".*"; index = after; continue
                }
                out += "[^/]*"
            case "?": out += "[^/]"
            default: out += NSRegularExpression.escapedPattern(for: String(character))
            }
            index = next
        }
        return out + "$"
    }
}
