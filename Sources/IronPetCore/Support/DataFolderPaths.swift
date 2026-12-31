import Foundation
import IronPetKit

/// Dashboards and automations that came from another computer name their scripts under that computer's data folder, for example
/// `/Users/olduser/.ironpet/scripts/claude-usage.sh`. This rewrites such a path to the same file under this server's data folder.
///
/// A path is rewritten only when the old file does not exist and the new one does, so a script that really lives at the old place is
/// left alone, and so is a path with no counterpart here. Running it again changes nothing.
///
/// What it touches: each dashboard's `manifest.json` and `main.js`, `dashboards/approvals.json`, and `automations.json`. The approvals
/// match a command line by its prefix and an automation's approval is a hash of its command, so both are rewritten with the files and a
/// dashboard stays approved and an automation does not ask again. The change log is not told: the rewrite changes the values it already
/// holds in place, because a peer with another home folder would take the new path as an edit and rewrite it back.
package enum DataFolderPaths {
    /// What one run changed.
    package struct Result: Equatable {
        package var files = 0
        package var automationApprovals = 0
        package var loggedValues = 0

        package var isEmpty: Bool { files == 0 && automationApprovals == 0 && loggedValues == 0 }
    }

    /// An absolute path with a hidden `.ironpet` folder in it: a home folder, then `.ironpet`, then at least one more part. A slash may be
    /// written `\/` in a JSON string. `~` and `$HOME` forms have no home folder before `.ironpet` and are not matched.
    private static let pattern: NSRegularExpression? = {
        let part = #"[^\s"'\\/:;,()<>|&`]+"#
        let slash = #"\\?/"#
        return try? NSRegularExpression(pattern: "(?<![~\\w$])(?:\(slash)\(part))+\(slash)\\.ironpet(?:\(slash)\(part))+")
    }()

    /// `text` with each old data folder path rewritten to `root`, when the old file is missing and the new one is there. `exists`
    /// answers for a path and is replaced in tests.
    package static func rewritten(_ text: String, root: URL, exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> String {
        guard text.contains(".ironpet"), let pattern else { return text }
        let source = text as NSString
        var result = text
        let matches = pattern.matches(in: text, range: NSRange(location: 0, length: source.length))
        for match in matches.reversed() {
            let found = source.substring(with: match.range)
            let escaped = found.contains("\\/")
            let old = found.replacingOccurrences(of: "\\/", with: "/")
            guard let marker = old.range(of: "/.ironpet/") else { continue }
            let new = root.path + "/" + old[marker.upperBound...]
            guard old != new, !old.hasPrefix(root.path + "/"), !exists(old), exists(new) else { continue }
            let replacement = escaped ? new.replacingOccurrences(of: "/", with: "\\/") : new
            guard let range = Range(match.range, in: result) else { continue }
            result.replaceSubrange(range, with: replacement)
        }
        return result
    }

    /// Fixes the paths in the data folder `root` and in the change log and approvals of `database`. Call it before the dashboard and
    /// automation stores read their files. `database` nil fixes the files only.
    @discardableResult
    package static func rewrite(root: URL = Paths.root, database: Database? = nil,
                                exists: @escaping (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> Result {
        var result = Result()
        let fileManager = FileManager.default
        var files: [URL] = []
        let dashboards = root.appendingPathComponent("dashboards", isDirectory: true)
        let folders = (try? fileManager.contentsOfDirectory(at: dashboards, includingPropertiesForKeys: nil)) ?? []
        for folder in folders where (try? folder.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            files.append(folder.appendingPathComponent("manifest.json"))
            files.append(folder.appendingPathComponent("main.js"))
        }
        files.append(dashboards.appendingPathComponent("approvals.json"))
        let automations = root.appendingPathComponent("automations.json")
        files.append(automations)

        var automationsBefore: [String: String] = [:]
        var automationsAfter: [String: String] = [:]
        for file in files {
            guard let data = try? Data(contentsOf: file), let text = String(data: data, encoding: .utf8) else { continue }
            let fixed = rewritten(text, root: root, exists: exists)
            guard fixed != text else { continue }
            if file == automations {
                automationsBefore = risks(in: data)
                automationsAfter = risks(in: Data(fixed.utf8))
            }
            do {
                try Data(fixed.utf8).write(to: file, options: .atomic)
                result.files += 1
            } catch {
                NSLog("ironpet: could not fix the paths in \(file.path): \(error.localizedDescription)")
            }
        }
        guard let database else { return result }
        result.automationApprovals = carryApprovals(database, from: automationsBefore, to: automationsAfter)
        result.loggedValues = rewriteLogged(database, root: root, exists: exists)
        return result
    }

    /// The risk text of each automation in the file, by id: what its approval is a hash of.
    private static func risks(in data: Data) -> [String: String] {
        guard let file = try? JSONDecoder().decode(AutomationFile.self, from: data) else { return [:] }
        return Dictionary(file.automations.compactMap { automation in automation.riskText.map { (automation.id, $0) } }, uniquingKeysWith: { first, _ in first })
    }

    /// An automation approved or rejected for its old text is approved or rejected for the new one.
    private static func carryApprovals(_ database: Database, from before: [String: String], to after: [String: String]) -> Int {
        var changed = 0
        for (id, old) in before {
            guard let new = after[id], new != old else { continue }
            let oldHash = AutomationState.hash(old), newHash = AutomationState.hash(new)
            do {
                try database.write { db in
                    guard let row = try db.rows("SELECT approved, rejected FROM automation_approvals WHERE automation = ?", [id]).first else { return }
                    let approved = (row[0] as? String) == oldHash ? newHash : row[0] as? String
                    let rejected = (row[1] as? String) == oldHash ? newHash : row[1] as? String
                    guard approved != (row[0] as? String) || rejected != (row[1] as? String) else { return }
                    try db.execute("UPDATE automation_approvals SET approved = ?, rejected = ? WHERE automation = ?", [approved, rejected, id])
                    changed += 1
                }
            } catch {
                NSLog("ironpet: could not carry the approval of automation \(id) to its new paths: \(error.localizedDescription)")
            }
        }
        return changed
    }

    /// The values the change log holds for dashboards and automations, with the same rewrite. The versions stay, and no change is added,
    /// so the files and the log agree and nothing is sent to a peer.
    private static func rewriteLogged(_ database: Database, root: URL, exists: @escaping (String) -> Bool) -> Int {
        do {
            return try database.write { db in
                guard (try? db.rows("SELECT 1 FROM sync_versions LIMIT 1")) != nil else { return 0 }
                var changed = 0
                let rows = try db.rows("SELECT record_type, record_id, field, value FROM sync_versions WHERE record_type IN (?, ?) AND value LIKE '%.ironpet%'",
                                       [SyncLog.dashboard, SyncLog.automation])
                for row in rows {
                    guard let type = row[0] as? String, let id = row[1] as? String, let field = row[2] as? String, let value = row[3] as? String else { continue }
                    let fixed = rewritten(value, root: root, exists: exists)
                    guard fixed != value else { continue }
                    try db.execute("UPDATE sync_versions SET value = ? WHERE record_type = ? AND record_id = ? AND field = ?", [fixed, type, id, field])
                    changed += 1
                }
                return changed
            }
        } catch {
            NSLog("ironpet: could not fix the paths in the change log: \(error.localizedDescription)")
            return 0
        }
    }
}
