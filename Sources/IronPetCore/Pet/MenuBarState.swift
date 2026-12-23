import Foundation

/// Pure state for the macOS menu bar icon in menu bar mode (`window.showPet == false`).
package struct MenuBarState: Equatable, Sendable {
    package enum Activity: String, Equatable, Sendable {
        case idle
        case listening
        case working
        case recording
        case needsAttention

        package var label: String {
            switch self {
            case .idle: return "Idle"
            case .listening: return "Listening"
            case .working: return "Working"
            case .recording: return "Recording meeting"
            case .needsAttention: return "Needs attention"
            }
        }

        /// Fallback SF Symbol when the pet silhouette cannot be rendered.
        package var fallbackSymbol: String {
            switch self {
            case .idle: return "pawprint.fill"
            case .listening: return "waveform"
            case .working: return "sparkles"
            case .recording: return "record.circle"
            case .needsAttention: return "bell.badge.fill"
            }
        }

        /// Whether the icon draws a small status indicator dot in the corner.
        package var showsIndicator: Bool {
            self != .idle
        }
    }

    package let petName: String
    package let activity: Activity
    package let attentionCount: Int

    package init(petName: String, activity: Activity, attentionCount: Int) {
        self.petName = petName
        self.activity = activity
        self.attentionCount = max(0, attentionCount)
    }

    /// Computes the menu bar state from the pet's current mood, desktop helper activity, meeting recording, and attention count.
    package static func make(
        petName: String,
        mood: PetMood,
        badge: Int,
        inboxCount: Int = 0,
        desktopActive: Bool = false,
        meetingRecording: Bool = false
    ) -> MenuBarState {
        let moodAttention = [.needsInput, .failed, .done].contains(mood) ? max(0, badge) : 0
        let totalAttention = moodAttention + max(0, inboxCount)
        let activity: Activity
        if meetingRecording {
            activity = .recording
        } else if mood == .needsInput || mood == .failed {
            activity = .needsAttention
        } else if mood == .listening || mood == .attentive {
            activity = .listening
        } else if desktopActive || mood == .working {
            activity = .working
        } else if totalAttention > 0 {
            activity = .needsAttention
        } else {
            activity = .idle
        }
        return MenuBarState(petName: petName, activity: activity, attentionCount: totalAttention)
    }

    /// Short count shown beside the menu bar icon, or empty when nothing needs attention.
    package var badgeText: String {
        guard attentionCount > 0 else { return "" }
        return attentionCount > 99 ? "99+" : "\(attentionCount)"
    }

    /// VoiceOver label and tooltip describing the pet's current state.
    package var accessibilityLabel: String {
        let name = petName.isEmpty ? "IronPet" : petName
        if attentionCount > 0 {
            let itemWord = attentionCount == 1 ? "item needs attention" : "items need attention"
            if activity == .needsAttention {
                return "\(name) — \(attentionCount) \(itemWord)"
            }
            return "\(name) — \(activity.label), \(attentionCount) \(itemWord)"
        }
        return "\(name) — \(activity.label)"
    }
}
