import Foundation
import IronPetKit

/// Finds where speech starts and ends in the microphone's loudness, one frame at a time. Loudness is
/// `PCMConverter.level`: 0 at -50 dB and below, 1 at 0 dB. The start threshold sits above the room's noise floor, which
/// it follows while nobody speaks, so a fan or a busy café does not count as talking.
package struct VoiceActivity {
    package init(tuning: Tuning = Tuning()) { self.tuning = tuning }

    package struct Tuning {
        package init(
            startHold: TimeInterval = 0.12,
            minStartLevel: Float = 0.36,
            startMargin: Float = 0.18,
            maxStartLevel: Float = 0.9,
            endDrop: Float = 0.08,
            pauseAboveFloor: Float? = nil,
            hangover: TimeInterval = 0.7,
            minSpeech: TimeInterval = 0.3,
            maxUtterance: TimeInterval = 30,
            bargeInLevel: Float = 0.55,
            bargeInHold: TimeInterval = 0.25
        ) {
            self.startHold = startHold
            self.minStartLevel = minStartLevel
            self.startMargin = startMargin
            self.maxStartLevel = maxStartLevel
            self.endDrop = endDrop
            self.pauseAboveFloor = pauseAboveFloor
            self.hangover = hangover
            self.minSpeech = minSpeech
            self.maxUtterance = maxUtterance
            self.bargeInLevel = bargeInLevel
            self.bargeInHold = bargeInHold
        }

        /// Speech starts once the level stays above the start threshold this long.
        package var startHold: TimeInterval = 0.12
        /// The lowest start threshold, about -32 dB.
        package var minStartLevel: Float = 0.36
        /// How far above the noise floor speech must be to start.
        package var startMargin: Float = 0.18
        /// The start threshold never rises above this, about -5 dB, however loud the room is. A hot USB microphone
        /// idles near 0 dB, and a threshold of floor plus margin would then sit above anything the input can reach.
        package var maxStartLevel: Float = 0.9
        /// Below this, relative to the start threshold, a frame counts as a pause.
        package var endDrop: Float = 0.08
        /// When set, a pause is also never below the noise floor plus this, and the floor keeps following the quietest
        /// stretch of each second during speech. Without it a steady room noise above `startLevel - endDrop` never reads as a
        /// pause, and speech that began before the floor was learned, or before the room got louder, runs to `maxUtterance`.
        package var pauseAboveFloor: Float?
        /// An utterance ends after this much pause. Shorter pauses are a breath between words.
        package var hangover: TimeInterval = 0.7
        /// Less voiced time than this is a cough or a click and is dropped.
        package var minSpeech: TimeInterval = 0.3
        /// An utterance is cut here even if the talking goes on, so one upload stays small.
        package var maxUtterance: TimeInterval = 30
        /// While the pet speaks, the user must be this loud, for this long, to interrupt. Echo cancellation leaves some
        /// of the pet's own voice in the signal, and it must not interrupt itself.
        package var bargeInLevel: Float = 0.55
        package var bargeInHold: TimeInterval = 0.25

        /// For the wake word, heard from a MacBook's own microphone about 60 cm away. Speech there is around -40 dB,
        /// which is 0.2 on the level scale and below the conversation's -32 dB minimum. The start threshold is -43 dB
        /// at lowest and otherwise 0.06 (3 dB) above the noise floor, so a steady fan at -45 dB stays below it. A pause is
        /// 0.1 (5 dB) above the floor, so the same fan counts as a pause and the utterance ends about a second after the last word.
        package static let wakeWord = Tuning(minStartLevel: 0.14, startMargin: 0.06, pauseAboveFloor: 0.1)
    }

    /// A sound that rose above the noise floor but never reached the start threshold, so it was not taken for speech.
    package struct NearMiss: Equatable {
        package var peak: Float
        package var noiseFloor: Float
        package var startLevel: Float
        /// The room is so loud that the start threshold sits at its cap, and `peak` is the current level.
        package var capped = false
    }

    package enum Event: Equatable {
        case started
        /// The utterance ended; `voiced` is how long it was, without the closing pause.
        case ended(voiced: TimeInterval)
        /// Too short to be speech.
        case discarded
    }

    package var tuning = Tuning()
    /// True while the pet's voice is playing, which raises the bar for speech to start.
    package var playback = false
    package private(set) var isSpeaking = false
    package private(set) var noiseFloor: Float = 0.1
    private var above: TimeInterval = 0
    private var length: TimeInterval = 0
    private var pause: TimeInterval = 0
    private var peak: Float = 0
    private var quietFor: TimeInterval = 0
    private var pendingMiss: NearMiss?
    private var cappedFor: TimeInterval = 0
    /// The quietest frame of the current second of speech, for following the floor while speaking.
    private var blockLow: Float = 1
    private var blockTime: TimeInterval = 0
    private static let floorBlock: TimeInterval = 1
    /// How often a capped threshold is reported, so a hot microphone does not fill the log.
    private static let cappedReportInterval: TimeInterval = 5

    /// The last sound that came close to the start threshold without reaching it. Reading it clears it.
    package mutating func takeNearMiss() -> NearMiss? {
        defer { pendingMiss = nil }
        return pendingMiss
    }

    package var startLevel: Float {
        let normal = max(tuning.minStartLevel, min(noiseFloor + tuning.startMargin, tuning.maxStartLevel))
        return playback ? max(normal, tuning.bargeInLevel) : normal
    }

    /// Feeds one frame: its level and how long it lasts. Returns what changed, if anything.
    package mutating func feed(level: Float, duration: TimeInterval) -> Event? {
        if isSpeaking { return continueSpeech(level: level, duration: duration) }
        if level >= startLevel {
            above += duration
            if above >= (playback ? tuning.bargeInHold : tuning.startHold) {
                isSpeaking = true
                length = above
                pause = 0
                above = 0
                return .started
            }
        } else {
            noteQuietFrame(level: level, duration: duration)
            above = 0
            // A slow average that falls faster than it rises, so one loud moment does not lift the floor for long.
            let rate: Float = level < noiseFloor ? 0.05 : 0.005
            noiseFloor += (level - noiseFloor) * rate
        }
        return nil
    }

    /// Remembers a rise above the noise floor that stays under the start threshold, and reports it once it dies down.
    private mutating func noteQuietFrame(level: Float, duration: TimeInterval) {
        if noiseFloor + tuning.startMargin > tuning.maxStartLevel {
            cappedFor += duration
            if cappedFor >= Self.cappedReportInterval {
                pendingMiss = NearMiss(peak: level, noiseFloor: noiseFloor, startLevel: startLevel, capped: true)
                cappedFor = 0
            }
        } else {
            cappedFor = 0
        }
        if level >= noiseFloor + tuning.startMargin / 2 {
            peak = max(peak, level)
            quietFor = 0
        } else if peak > 0 {
            quietFor += duration
            if quietFor >= 0.2 {
                pendingMiss = NearMiss(peak: peak, noiseFloor: noiseFloor, startLevel: startLevel)
                peak = 0
                quietFor = 0
            }
        }
    }

    private mutating func continueSpeech(level: Float, duration: TimeInterval) -> Event? {
        length += duration
        followFloorWhileSpeaking(level: level, duration: duration)
        var pauseLevel = startLevel - tuning.endDrop
        if let margin = tuning.pauseAboveFloor { pauseLevel = max(pauseLevel, noiseFloor + margin) }
        if level >= pauseLevel { pause = 0 } else { pause += duration }
        guard pause >= tuning.hangover || length >= tuning.maxUtterance else { return nil }
        let voiced = length - pause
        reset()
        return voiced >= tuning.minSpeech ? .ended(voiced: voiced) : .discarded
    }

    /// Moves the floor halfway to the quietest frame of each second of speech. A room that got louder, or a floor that was
    /// never learned, comes up within a few seconds, while speech with gaps between words keeps it near the room.
    private mutating func followFloorWhileSpeaking(level: Float, duration: TimeInterval) {
        guard tuning.pauseAboveFloor != nil else { return }
        blockLow = min(blockLow, level)
        blockTime += duration
        guard blockTime >= Self.floorBlock else { return }
        noiseFloor += (blockLow - noiseFloor) * 0.5
        blockLow = 1
        blockTime = 0
    }

    /// Forgets the noise floor, for a new input device whose level differs from the last one. The next sounds set it again.
    package mutating func resetNoiseFloor() {
        noiseFloor = 0.1
        reset()
    }

    /// Forgets the utterance in progress, keeping the noise floor.
    package mutating func reset() {
        peak = 0
        quietFor = 0
        isSpeaking = false
        above = 0
        length = 0
        pause = 0
        blockLow = 1
        blockTime = 0
    }
}

/// Cuts the microphone's stream into utterances: keeps a short lead-in so the first syllable is not lost, collects the
/// samples while `VoiceActivity` says someone is speaking, and hands back a WAV when they stop.
package struct UtteranceCutter {
    package init(tuning: VoiceActivity.Tuning = VoiceActivity.Tuning()) { activity = VoiceActivity(tuning: tuning) }

    package enum Cut: Equatable {
        case started
        /// The first part of an utterance that is still going, cut at a quiet moment so it can be transcribed now.
        case piece(Data)
        /// The end of the utterance: all of it, or what is left after the pieces already handed out.
        case finished(Data)
        case discarded
    }

    /// Audio kept from before speech was detected: the detector needs `startHold` to be sure.
    package static let leadIn: TimeInterval = 0.35

    package var activity: VoiceActivity
    private var lead: [Int16] = []
    private var utterance = PieceCutter()

    package var isSpeaking: Bool { activity.isSpeaking }

    package mutating func feed(_ samples: [Int16], level: Float) -> Cut? {
        let duration = Double(samples.count) / Double(WAV.sampleRate)
        let event = activity.feed(level: level, duration: duration)
        switch event {
        case .started:
            utterance.append(lead + samples)
            lead = []
            return .started
        case .ended:
            utterance.append(samples)
            return .finished(utterance.flush() ?? WAV.encode([]))
        case .discarded:
            utterance.reset()
            return .discarded
        case nil:
            guard activity.isSpeaking else {
                lead += samples
                let keep = Int(Self.leadIn * Double(WAV.sampleRate))
                if lead.count > keep { lead.removeFirst(lead.count - keep) }
                return nil
            }
            return utterance.feed(samples).map(Cut.piece)
        }
    }

    /// Ends the utterance in progress now and returns what is left of it, or nil when nobody was speaking.
    package mutating func flush() -> Data? {
        guard activity.isSpeaking else {
            reset()
            return nil
        }
        let wav = utterance.flush()
        reset()
        return wav
    }

    /// Drops the utterance in progress, for when listening stops.
    package mutating func reset() {
        activity.reset()
        lead = []
        utterance.reset()
    }
}
