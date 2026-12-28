import Foundation

extension PetAPI {
    /// The mood and badge of a pet that has no window of its own: the coding-agent sessions and the open alerts, combined as the Mac pet
    /// combines them. The most urgent mood wins and the badge counts what shares it.
    package static func state(agents: AgentsAPI, alerts: AlertsAPI) -> PetState {
        let summary = agents.summary
        let watched: PetMood? = summary.status == .idle ? nil : summary.status.mood
        let signals = alerts.summary
        let order: [PetMood] = [.idle, .sleeping, .listening, .working, .done, .failed, .needsInput]
        guard let mood = [watched, signals?.mood].compactMap({ $0 }).max(by: { (order.firstIndex(of: $0) ?? 0) < (order.firstIndex(of: $1) ?? 0) }) else {
            return PetState(mood: PetMood.idle.rawValue, badge: 0)
        }
        let badge = (mood == watched ? summary.count : 0) + (mood == signals?.mood ? signals?.count ?? 0 : 0)
        return PetState(mood: mood.rawValue, badge: badge)
    }

    /// Makes `state()` follow the sessions and the alerts, and publishes `pet.mood` when it changes. Keep the returned tokens as long as
    /// the pet should follow.
    package func follow(agents: AgentsAPI, alerts: AlertsAPI) -> [ChangeToken] {
        stateProvider = { Self.state(agents: agents, alerts: alerts) }
        var last = Self.state(agents: agents, alerts: alerts)
        let refresh: @MainActor () -> Void = { [weak self, weak agents, weak alerts] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let agents, let alerts else { return }
                    let next = Self.state(agents: agents, alerts: alerts)
                    guard next != last else { return }
                    last = next
                    self.events?.publish(.petMood, id: next.mood)
                }
            }
        }
        return [agents.changes.observe(refresh), alerts.changes.observe(refresh)]
    }
}
