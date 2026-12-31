import Foundation

/// A photo on a user turn, already shrunk by the app to fit the providers' limits. `mediaType` is `image/jpeg` or `image/png`.
public struct AgentImage: Equatable, Codable, Sendable {
    public var mediaType: String
    public var data: Data

    public init(mediaType: String, data: Data) {
        self.mediaType = mediaType
        self.data = data
    }
}

public struct AgentError: Error, Equatable, LocalizedError, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
