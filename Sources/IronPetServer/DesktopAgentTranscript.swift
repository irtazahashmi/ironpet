import Foundation

/// The words in the body of `POST /v1/desktop-agent/start` when the client sends text instead of a clip. Kept apart from the route file,
/// which is main-thread code.
enum DesktopAgentTranscript {
    static func words(in body: Data) -> String {
        ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["transcript"] as? String ?? ""
    }
}
