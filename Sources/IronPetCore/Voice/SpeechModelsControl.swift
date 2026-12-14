import Foundation

/// One on-device speech model, as Settings → Voice → Speech models shows it.
package struct SpeechModelRow: Equatable {
    package init(id: String, title: String, modelName: String, state: String, fraction: Double = 0, message: String? = nil,
                 bytesOnDisk: Int64 = 0, estimatedBytes: Int64 = 0, required: Bool) {
        self.id = id; self.title = title; self.modelName = modelName; self.state = state; self.fraction = fraction
        self.message = message; self.bytesOnDisk = bytesOnDisk; self.estimatedBytes = estimatedBytes; self.required = required
    }

    package var id: String
    package var title: String
    package var modelName: String
    /// `notDownloaded`, `downloading`, `ready` or `failed`.
    package var state: String
    package var fraction: Double
    package var message: String?
    package var bytesOnDisk: Int64
    package var estimatedBytes: Int64
    /// Voice needs this model. The optional one (Whisper) downloads from its own row.
    package var required: Bool
}

/// The models that let voice run on the host itself. Only a host that has them attaches one (the Mac app does), and the desktop app
/// shows the rows from `GET /v1/settings/speech-models`.
@MainActor
package protocol SpeechModelsControl: AnyObject {
    /// False on a computer that cannot run the models. `unsupportedMessage` says why.
    var supported: Bool { get }
    var unsupportedMessage: String { get }
    /// Whisper is being prepared for this device.
    var preparing: Bool { get }
    var rows: [SpeechModelRow] { get }
    /// The transcription engines that are downloaded, as `(id, name)`. The default is always first.
    var engines: [(id: String, name: String)] { get }
    /// Starts the download of `id`, or of every required model that is not ready when nil.
    func download(_ id: String?)
    func cancel()
    /// Deletes `id`, or every model when nil.
    func remove(_ id: String?) async
    /// Loads the engine so the first dictation does not wait for it.
    func warmUp(engine: String) async
}
