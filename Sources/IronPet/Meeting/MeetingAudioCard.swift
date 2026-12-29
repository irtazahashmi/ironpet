import AVFoundation
import IronPetCore
import IronPetKit
import SwiftUI

/// Plays a meeting's compressed audio: play and pause, a position slider and the time. The file is made the first time it is played (a
/// meeting this Mac recorded has only WAV chunks until then), so the first press shows a spinner.
@MainActor
final class MeetingAudioPlayer: ObservableObject {
    enum Phase: Equatable { case idle, preparing, ready, failed(String) }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var playing = false
    @Published var position: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private var player: AVAudioPlayer?
    /// The mono copy that plays a stereo recording, deleted when playback stops.
    private var playbackCopy: URL?
    private var timer: Timer?
    /// Counts `stop` calls, so a load that finishes after one is dropped.
    private var generation = 0

    /// Plays or pauses. `file` returns the audio file; it runs once.
    func toggle(file: @escaping () async throws -> URL) {
        if let player {
            if playing { pause() } else { start(player) }
            return
        }
        guard phase != .preparing else { return }
        phase = .preparing
        let started = generation
        Task {
            do {
                let url = try await file()
                guard started == generation else { return }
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
                playbackCopy = copy
                self.player = player
                duration = player.duration
                phase = .ready
                start(player)
            } catch {
                guard started == generation else { return }
                phase = .failed((error as? APIError)?.message ?? error.localizedDescription)
            }
        }
    }

    func seek(to time: TimeInterval) {
        position = time
        player?.currentTime = time
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        player?.stop()
        player = nil
        generation += 1
        AACMeetingAudio.discard(playbackCopy)
        playbackCopy = nil
        playing = false
        position = 0
        duration = 0
        phase = .idle
    }

    private func start(_ player: AVAudioPlayer) {
        guard player.play() else { phase = .failed("The audio could not be played."); return }
        playing = true
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let player = self.player else { return }
                self.position = player.currentTime
                if !player.isPlaying { self.playing = false; self.timer?.invalidate(); self.timer = nil }
            }
        }
    }

    private func pause() {
        player?.pause()
        playing = false
        timer?.invalidate()
        timer = nil
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds))
        return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, total % 3600 / 60, total % 60) : String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// The audio of a meeting on its page: a player when the file is here, a notice naming the device when it has not synced yet.
struct MeetingAudioCard: View {
    let state: MeetingsAPI.AudioState
    let symbol: String?
    let file: () async throws -> URL
    @StateObject private var player = MeetingAudioPlayer()

    var body: some View {
        switch state {
        case .none:
            EmptyView()
        case .waiting(let device):
            notice(symbol: symbol ?? "desktopcomputer", text: "The audio has not synced yet from \(device).", identifier: "meeting-audio-waiting")
        case .removed:
            notice(symbol: "clock.arrow.circlepath", text: "The recording was removed after the time set in Keep recordings. The transcript and summary stay.",
                   identifier: "meeting-audio-removed")
        case .ready:
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Button { player.toggle(file: file) } label: {
                        if player.phase == .preparing {
                            ProgressView().controlSize(.small).frame(width: 18, height: 18)
                        } else {
                            Image(systemName: player.playing ? "pause.fill" : "play.fill").frame(width: 18, height: 18)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel(player.playing ? "Pause audio" : "Play audio")
                    Slider(value: Binding(get: { player.position }, set: { player.seek(to: $0) }), in: 0...max(player.duration, 1))
                        .controlSize(.small)
                        .disabled(player.phase != .ready)
                        .accessibilityLabel("Audio position")
                    Text("\(MeetingAudioPlayer.clock(player.position)) / \(MeetingAudioPlayer.clock(player.duration))")
                        .scaledFont(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
                if case .failed(let message) = player.phase {
                    Text(message).scaledFont(.caption).foregroundStyle(.red)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardMaterial()
            .onDisappear { player.stop() }
        }
    }

    private func notice(symbol: String, text: String, identifier: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(.secondary)
            Text(text).scaledFont(.callout).foregroundStyle(.secondary)
            Spacer()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }
}
