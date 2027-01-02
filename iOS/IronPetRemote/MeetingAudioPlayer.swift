import AVFoundation
import IronPetKit
import Observation
import SwiftUI

/// Plays one meeting's compressed audio: play and pause, a position slider and the time.
@MainActor @Observable
final class MeetingAudioPlayer {
    private(set) var playing = false
    private(set) var failed = false
    var position: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var timer: Timer?

    @ObservationIgnored private var playbackCopy: URL?
    @ObservationIgnored private var loading = false
    /// Counts `stop` calls, so a load that finishes after one is dropped.
    @ObservationIgnored private var generation = 0

    func load(_ url: URL) {
        guard player == nil, !loading else { return }
        loading = true
        let started = generation
        Task {
            defer { if started == generation { loading = false } }
            do {
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
                // A call is stereo, the microphone left and the other side right. Playing a mono copy puts every voice in both ears.
                let copy = try await Task.detached { try AACMeetingAudio.centeredCopy(of: url) }.value
                guard started == generation else {
                    AACMeetingAudio.discard(copy)
                    return
                }
                let player: AVAudioPlayer
                do { player = try AVAudioPlayer(contentsOf: copy ?? url) } catch {
                    AACMeetingAudio.discard(copy)
                    throw error
                }
                player.prepareToPlay()
                playbackCopy = copy
                self.player = player
                duration = player.duration
            } catch {
                if started == generation { failed = true }
            }
        }
    }

    func toggle() {
        guard let player else { return }
        if playing {
            player.pause()
            playing = false
            timer?.invalidate()
        } else {
            // `play()` activates the session; only MicSession.swift calls `setActive` (MicRecoveryTests checks that).
            guard player.play() else { failed = true; return }
            playing = true
            timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let player = self.player else { return }
                    self.position = player.currentTime
                    if !player.isPlaying { self.playing = false; self.timer?.invalidate() }
                }
            }
        }
    }

    func seek(to time: TimeInterval) {
        position = time
        player?.currentTime = time
    }

    func stop() {
        timer?.invalidate()
        player?.stop()
        player = nil
        AACMeetingAudio.discard(playbackCopy)
        playbackCopy = nil
        generation += 1
        loading = false
        playing = false
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds))
        return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, total % 3600 / 60, total % 60) : String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// Where a meeting's audio stands on this phone.
enum MeetingAudioState: Equatable {
    case none
    case ready(URL)
    /// Another device recorded the meeting and its audio has not arrived. Names that device.
    case waiting(device: String)
    /// The Keep recordings limit removed the audio from this phone, or the meeting is older than the limit and its audio was never fetched.
    case removed
}

/// The audio section of a meeting: a player when the file is here, a notice naming the recording device when it has not synced yet.
/// The notice follows the offline strip of the chat (design 03): a device icon, one line in secondary text, on a grouped background.
struct MeetingAudioSection: View {
    let state: MeetingAudioState
    let deviceSymbol: String?
    @State private var player = MeetingAudioPlayer()

    var body: some View {
        switch state {
        case .none:
            EmptyView()
        case .waiting(let device):
            Section("Audio") {
                Label {
                    Text("The audio has not synced yet from \(device).").foregroundStyle(.secondary)
                } icon: {
                    Image(systemName: deviceSymbol ?? "desktopcomputer").foregroundStyle(.secondary)
                }
                .font(.subheadline)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("The audio has not synced yet from \(device).")
                .accessibilityIdentifier("meeting-audio-waiting")
            }
        case .removed:
            Section("Audio") {
                Label {
                    Text("The recording was removed after the time set in Keep recordings. The transcript and summary stay.").foregroundStyle(.secondary)
                } icon: {
                    Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary)
                }
                .font(.subheadline)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("meeting-audio-removed")
            }
        case .ready(let url):
            Section("Audio") {
                HStack(spacing: 12) {
                    Button { player.toggle() } label: {
                        Image(systemName: player.playing ? "pause.fill" : "play.fill").frame(width: 28, height: 28)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(player.playing ? "Pause audio" : "Play audio")
                    .accessibilityIdentifier("meeting-audio-play")
                    Slider(value: Binding(get: { player.position }, set: { player.seek(to: $0) }), in: 0...max(player.duration, 1))
                        .accessibilityLabel("Audio position")
                    Text("\(MeetingAudioPlayer.clock(player.position)) / \(MeetingAudioPlayer.clock(player.duration))")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
                if player.failed { Text("The audio could not be played.").font(.footnote).foregroundStyle(.red) }
            }
            .task(id: url) { player.stop(); player.load(url) }
            .onDisappear { player.stop() }
        }
    }
}
