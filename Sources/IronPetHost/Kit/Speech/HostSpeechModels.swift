import Foundation
import IronPetCore
import IronPetKit

/// The speech models of a Windows or Linux server, for Settings, Models and Settings, Voice in the desktop app. The files live in the
/// helper's folder and the helper downloads them, so this object keeps the state the helper reports and the progress of each download.
@MainActor
package final class HostSpeechModels: SpeechModelsControl {
    /// One row: the id the desktop app uses, the helper's model id, and the words for Voice.
    struct Entry {
        var row: String
        var model: String
        var title: String
        var modelName: String
        var required: Bool
    }

    static let entries: [Entry] = [
        Entry(row: ModelsPage.whisperSmall, model: "whisper-small", title: "Speech to text", modelName: "Whisper Small", required: true),
        Entry(row: ModelsPage.whisperTurbo, model: "whisper-turbo", title: "Speech to text, most accurate", modelName: "Whisper Large v3 Turbo", required: false),
        Entry(row: ModelsPage.supertonic, model: "supertonic-3", title: "Spoken replies", modelName: "Supertonic-3", required: true),
        Entry(row: ModelsPage.speakers, model: "speakers", title: "Speaker names", modelName: "WeSpeaker ResNet34", required: false),
    ]

    private struct Reported {
        var state = "notDownloaded"
        var bytes: Int64 = 0
        var onDisk: Int64 = 0
        var message: String?
    }

    private let helper: SpeechHelperTransport
    private let isAvailable: () -> Bool
    private var reported: [String: Reported] = [:]
    private var fractions: [String: Double] = [:]
    private var failures: [String: String] = [:]
    private var tasks: [String: Task<Void, Never>] = [:]
    private var refreshedAt: Date?
    private var refreshing = false
    /// Called after a download ends, so the host can load what it needs. Set once at start.
    package var onChange: (@MainActor () -> Void)?

    package init(helper: SpeechHelperTransport, isAvailable: @escaping () -> Bool = { true }) {
        self.helper = helper
        self.isAvailable = isAvailable
    }

    package var catalog: ModelsCatalog { .windowsLinux }
    package var supported: Bool { isAvailable() }
    package var unsupportedMessage: String { "On-device speech is not available on this computer: the speech helper is not installed." }
    package var preparing: Bool { false }

    private func entry(_ row: String) -> Entry? { Self.entries.first { $0.row == row } }

    private func state(_ entry: Entry) -> ModelsPageState {
        if let fraction = fractions[entry.row] { return .downloading(fraction: fraction) }
        if let message = failures[entry.row] { return .failed(message) }
        switch reported[entry.model]?.state {
        case "ready": return .ready
        case "downloading": return .downloading(fraction: 0)
        case "failed": return .failed(reported[entry.model]?.message ?? "The download failed.")
        default: return .notDownloaded
        }
    }

    /// The answer of a status request that the main thread waits for.
    private final class Answer: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String: Any]?
        var value: [String: Any]? { lock.lock(); defer { lock.unlock() }; return stored }
        func set(_ value: [String: Any]?) { lock.lock(); stored = value; lock.unlock() }
    }

    /// Reads the helper's status. The first call waits up to three seconds, so Settings does not open with every model "not downloaded".
    /// Later calls return what is known and read the status again in the background.
    private func refreshIfStale() {
        guard isAvailable(), !refreshing else { return }
        if let at = refreshedAt, Date().timeIntervalSince(at) < 2 { return }
        refreshing = true
        let helper = helper
        if refreshedAt == nil {
            let answer = Answer()
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                answer.set(try? await helper.request("status"))
                done.signal()
            }
            _ = done.wait(timeout: .now() + 3)
            apply(status: answer.value)
        } else {
            Task { [weak self] in
                let answer = try? await helper.request("status")
                self?.apply(status: answer)
            }
        }
    }

    private func apply(status: [String: Any]?) {
        refreshing = false
        refreshedAt = Date()
        guard let models = status?["models"] as? [[String: Any]] else { return }
        for item in models {
            guard let id = item["id"] as? String else { continue }
            reported[id] = Reported(state: item["state"] as? String ?? "notDownloaded", bytes: (item["bytes"] as? NSNumber)?.int64Value ?? 0,
                                    onDisk: (item["bytes_on_disk"] as? NSNumber)?.int64Value ?? 0, message: item["message"] as? String)
        }
    }

    package var rows: [SpeechModelRow] {
        refreshIfStale()
        return Self.entries.filter { $0.row != ModelsPage.speakers }.map { entry in
            var row = SpeechModelRow(id: entry.row, title: entry.title, modelName: entry.modelName, state: "notDownloaded",
                                     bytesOnDisk: reported[entry.model]?.onDisk ?? 0, estimatedBytes: reported[entry.model]?.bytes ?? 0, required: entry.required)
            switch state(entry) {
            case .notDownloaded: break
            case .downloading(let fraction): row.state = "downloading"; row.fraction = fraction
            case .ready: row.state = "ready"
            case .failed(let message): row.state = "failed"; row.message = message
            }
            return row
        }
    }

    /// The speech to text models that are downloaded, Small first. It is the default, and the faster of the two on a processor.
    package var engines: [(id: String, name: String)] {
        refreshIfStale()
        return Self.entries.filter { [ModelsPage.whisperSmall, ModelsPage.whisperTurbo].contains($0.row) && state($0) == .ready }.map { entry in
            let id = entry.row == ModelsPage.whisperSmall ? SpeechModelID.whisperSmall : SpeechModelID.whisperTurbo
            return (id.rawValue, entry.modelName)
        }
    }

    package func download(_ id: String?) {
        if let id { downloadModel(id); return }
        for entry in Self.entries where entry.required && state(entry) != .ready { downloadModel(entry.row) }
    }

    package func cancel() { for row in tasks.keys { cancelModel(row) } }

    package func remove(_ id: String?) async {
        if let id { await removeModel(id); return }
        for entry in Self.entries { await removeModel(entry.row) }
    }

    package func warmUp(engine: String) async {}

    // MARK: Settings > Models

    package func modelStates() -> [String: ModelsPageState] {
        refreshIfStale()
        return Dictionary(uniqueKeysWithValues: Self.entries.map { ($0.row, state($0)) })
    }

    package func modelBytes() -> [String: Int64] {
        Dictionary(uniqueKeysWithValues: Self.entries.map { ($0.row, reported[$0.model]?.onDisk ?? 0) })
    }

    package func downloadModel(_ id: String) {
        guard let entry = entry(id), tasks[id] == nil else { return }
        failures[id] = nil
        fractions[id] = 0
        let helper = helper
        tasks[id] = Task { [weak self] in
            var failure: String?
            do {
                _ = try await helper.request("download", ["model": entry.model]) { progress in
                    let bytes = (progress["bytes"] as? NSNumber)?.doubleValue ?? 0
                    let total = (progress["total"] as? NSNumber)?.doubleValue ?? 0
                    guard total > 0 else { return }
                    Task { @MainActor in self?.fractions[id] = min(1, bytes / total) }
                }
            } catch let error as SpeechHelperError where error.code == "cancelled" {
                failure = nil
            } catch {
                failure = (error as? SpeechHelperError)?.message ?? error.localizedDescription
            }
            await MainActor.run { self?.finished(id, failure: failure) }
        }
    }

    private func finished(_ id: String, failure: String?) {
        tasks[id] = nil
        fractions[id] = nil
        failures[id] = failure
        refreshedAt = .distantPast
        onChange?()
    }

    package func cancelModel(_ id: String) {
        guard let entry = entry(id) else { return }
        let helper = helper
        Task { _ = try? await helper.request("cancel", ["target": entry.model]) }
    }

    package func removeModel(_ id: String) async {
        guard let entry = entry(id) else { return }
        _ = try? await helper.request("remove", ["model": entry.model])
        reported[entry.model] = Reported()
        failures[id] = nil
        refreshedAt = .distantPast
        onChange?()
    }

    package func speechModelChosen(engine: String) async {}
}
