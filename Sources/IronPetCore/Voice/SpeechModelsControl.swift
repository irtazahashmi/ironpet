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

    // MARK: Settings > Models

    /// The state of every row of Settings > Models, keyed by `ModelsPage` row id (`transcription`, `whisper`, `whisperLargeV3`,
    /// `speech`, `supertonic`, `speakers`). Reads the disk first, so a model that is already there shows as ready.
    func modelStates() -> [String: ModelsPageState]
    /// The bytes each downloaded row takes on disk, keyed like `modelStates`.
    func modelBytes() -> [String: Int64]
    /// Starts the download of exactly the row `id`. Never downloads another one.
    func downloadModel(_ id: String)
    /// Stops the download of exactly the row `id`.
    func cancelModel(_ id: String)
    /// Deletes exactly the row `id`.
    func removeModel(_ id: String) async
    /// Tells the host that spoken replies now use the text-to-speech model `engine`, so it frees the other one.
    func speechModelChosen(engine: String) async
    /// Which models Settings, Models lists. The Mac's list is the default.
    var catalog: ModelsCatalog { get }
}

extension SpeechModelsControl {
    package var catalog: ModelsCatalog { .mac }
}
