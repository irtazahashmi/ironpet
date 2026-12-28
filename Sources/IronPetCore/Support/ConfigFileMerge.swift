import Foundation

/// Keeps the settings of `config.json` that this build does not know when the server saves. It lives apart from `Config` so that
/// file's main-thread IO count does not grow.
enum ConfigFileMerge {
    /// `encoded` (the new config as JSON) plus every key of the file that neither it nor `previous` (the old config as JSON) holds,
    /// at the top level and nested. Returns `encoded` itself when the file has no such key or is not a JSON object.
    static func keepingUnknownKeys(of file: URL, in encoded: Data, previous: Data) -> Data {
        guard let existingData = try? Data(contentsOf: file),
              let existing = (try? JSONSerialization.jsonObject(with: existingData)) as? [String: Any],
              let new = (try? JSONSerialization.jsonObject(with: encoded)) as? [String: Any],
              let old = (try? JSONSerialization.jsonObject(with: previous)) as? [String: Any] else { return encoded }
        let kept = overlay(new, over: Config.migrated(existing), previous: old)
        if NSDictionary(dictionary: kept).isEqual(to: new) { return encoded }
        return (try? JSONSerialization.data(withJSONObject: kept, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? encoded
    }

    private static func overlay(_ new: [String: Any], over existing: [String: Any], previous: [String: Any]) -> [String: Any] {
        var result = new
        for (key, value) in existing {
            if let current = new[key] {
                if let nested = current as? [String: Any], let existingNested = value as? [String: Any] {
                    result[key] = overlay(nested, over: existingNested, previous: previous[key] as? [String: Any] ?? [:])
                }
            } else if previous[key] == nil {
                result[key] = value
            }
        }
        return result
    }
}
