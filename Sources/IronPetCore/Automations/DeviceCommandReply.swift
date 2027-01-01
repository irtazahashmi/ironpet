import Foundation
import IronPetKit

/// Reads the answer of a `shell_exec` call. It has no main-actor marker, so its JSON parsing stays off the main thread's list.
enum DeviceCommandReply {
    /// The device's answer: a JSON text `{code, signal, stdout, stderr, timedOut, truncated}`, or its refusal text.
    static func decode(_ result: RemoteToolResult, device: String) -> DeviceCommandResult {
        if result.isError {
            return .failure(result.text, device: device)
        }
        guard let object = (try? JSONSerialization.jsonObject(with: Data(result.text.utf8))) as? [String: Any], object["stdout"] != nil || object["code"] != nil else {
            return .failure("\(device) answered with something this server could not read", device: device)
        }
        let code = (object["code"] as? Int).map { Int32(truncatingIfNeeded: $0) }
        return DeviceCommandResult(result: CommandResult(code: code, stdout: object["stdout"] as? String ?? "", stderr: object["stderr"] as? String ?? "",
                                                         truncated: object["truncated"] as? Bool ?? false, timedOut: object["timedOut"] as? Bool ?? false),
                                   device: device)
    }
}
