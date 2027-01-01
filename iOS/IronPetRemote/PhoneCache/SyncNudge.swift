import Foundation
import IronPetKit

/// Asks a Mac's sync loop to sync now when that Mac says something it keeps in the synced data changed. The loop stays the one way data
/// reaches the phone, and its timer the fallback. The event socket is only the nudge, so a change on the Mac shows in about a second and
/// not after the next 60 s run. A burst of events makes one request, after `debounce`.
///
/// The socket opening or resyncing also asks for a run. The events the Mac sent while the socket was closed are lost, and without the
/// run the phone would show them only at the loop's next 60 s tick. A resumed socket does not ask, because the replay already carried them.
@MainActor
final class SyncNudge {
    /// The events that change a synced record: the inbox, automations, dashboards, meetings, a chat turn that ended, a coding session that changed, an alert that opened or closed, and the pet's mood, a bubble, the Mac's settings or its assets. Today is built from sessions, alerts and meetings, so the same events carry it.
    nonisolated static let kinds: Set<String> = [
        RemoteEvent.suggestionsChanged, RemoteEvent.automationsChanged, RemoteEvent.dashboardsChanged, RemoteEvent.meetingsChanged,
        RemoteEvent.chatState, RemoteEvent.agentsChanged, RemoteEvent.alertsChanged,
        RemoteEvent.petMood, RemoteEvent.bubbleShown, RemoteEvent.bubbleDismissed, RemoteEvent.settingsChanged, RemoteEvent.assetsChanged,
    ]

    private let events: any EventSignalSource
    private let debounce: Duration
    private let nudge: @MainActor () -> Void
    private var listening: Task<Void, Never>?
    private var pending: Task<Void, Never>?

    init(events: any EventSignalSource, debounce: Duration = .milliseconds(500), nudge: @escaping @MainActor () -> Void) {
        self.events = events
        self.debounce = debounce
        self.nudge = nudge
    }

    func start() {
        guard listening == nil else { return }
        let stream = events.signals()
        listening = Task { [weak self] in
            for await signal in stream {
                guard let self else { return }
                switch signal {
                case .connected, .resync: self.schedule()
                case .event(let event): if Self.kinds.contains(event.kind) { self.schedule() }
                case .resumed, .disconnected, .unauthorized: break
                }
            }
        }
    }

    func stop() {
        listening?.cancel(); listening = nil
        pending?.cancel(); pending = nil
    }

    private func schedule() {
        pending?.cancel()
        let wait = debounce
        pending = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self else { return }
            self.pending = nil
            self.nudge()
        }
    }
}
