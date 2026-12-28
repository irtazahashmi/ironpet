import Foundation
import IronPetCore
import IronPetMacServer

/// While the chat is open, polls Wispr Flow's history for dictations addressed to ironpet and hands each one over once.
@MainActor
final class WisprBridge {
    static let database = WisprHistory.defaultDatabase

    var onDictation: ((String) -> Void)?
    private let history = WisprHistory()
    private var timer: Timer?
    private var lastRowID: Int64 = 0

    static var isAvailable: Bool { WisprHistory().isAvailable }

    func start() {
        guard history.isAvailable, timer == nil else { return }
        lastRowID = history.newestRow()
        timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func poll() {
        let found = history.dictations(after: lastRowID, app: Bundle.main.bundleIdentifier ?? "dev.ironpet.app")
        lastRowID = found.cursor
        for text in found.texts { onDictation?(text) }
    }
}
