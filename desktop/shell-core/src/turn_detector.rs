//! Finds the end of a spoken message in the microphone's loudness. A port of the Mac's `VoiceTurnDetector` (IronPetKit), without the
//! barge-in part. Loudness is 0 at -50 dB and below and 1 at 0 dB. The speech threshold sits above the room's noise floor, which it
//! follows while nobody speaks, so a fan does not count as talking.

/// Seconds of silence after speech that end a message. The Mac's default of `voiceMode.endPauseSeconds`.
pub const DEFAULT_END_PAUSE: f64 = 2.5;
/// Seconds with nothing said that end a turn. The Mac's default of `voiceMode.silenceSeconds`.
pub const DEFAULT_SILENCE: f64 = 20.0;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Turn {
    /// Something was said and the pause after it reached the end pause.
    EndMessage,
    /// Nothing was said for the silence limit.
    GiveUp,
}

/// The loudness of 16-bit samples on the 0 to 1 scale.
pub fn level(samples: &[i16]) -> f32 {
    if samples.is_empty() {
        return 0.0;
    }
    let mean_square = samples.iter().map(|&s| (f32::from(s) / 32768.0).powi(2)).sum::<f32>() / samples.len() as f32;
    let decibels = 10.0 * mean_square.max(1e-10).log10();
    ((decibels + 50.0) / 50.0).clamp(0.0, 1.0)
}

#[derive(Debug, Clone)]
pub struct TurnDetector {
    pub end_pause: f64,
    pub silence: f64,
    min_level: f32,
    margin: f32,
    start_hold: f64,
    min_speech: f64,
    has_speech: bool,
    noise_floor: f32,
    above: f64,
    voiced: f64,
    quiet: f64,
    finished: bool,
}

impl TurnDetector {
    pub fn new(end_pause: f64, silence: f64) -> Self {
        Self {
            end_pause,
            silence,
            min_level: 0.2,
            margin: 0.12,
            start_hold: 0.12,
            min_speech: 0.3,
            has_speech: false,
            noise_floor: 0.05,
            above: 0.0,
            voiced: 0.0,
            quiet: 0.0,
            finished: false,
        }
    }

    pub fn has_speech(&self) -> bool {
        self.has_speech
    }

    fn threshold(&self) -> f32 {
        self.min_level.max(self.noise_floor + self.margin)
    }

    /// Feeds one chunk: its loudness and its length in seconds. Returns an action once, then nothing more.
    pub fn feed(&mut self, level: f32, duration: f64) -> Option<Turn> {
        if self.finished {
            return None;
        }
        let loud = level >= self.threshold();
        if loud {
            self.above += duration;
            if self.above >= self.start_hold {
                self.voiced += duration;
                if self.voiced >= self.min_speech {
                    self.has_speech = true;
                }
            }
            if self.has_speech {
                self.quiet = 0.0;
            }
        } else {
            self.above = 0.0;
            // A slow average that falls faster than it rises, so one loud moment does not lift the floor for long.
            self.noise_floor += (level - self.noise_floor) * if level < self.noise_floor { 0.05 } else { 0.005 };
            self.quiet += duration;
        }
        if self.has_speech {
            if self.quiet >= self.end_pause {
                self.finished = true;
                return Some(Turn::EndMessage);
            }
            return None;
        }
        // Before any speech the whole wait counts, even a click that stayed below the minimum.
        if self.quiet >= self.silence {
            self.finished = true;
            return Some(Turn::GiveUp);
        }
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn run(detector: &mut TurnDetector, level: f32, seconds: f64) -> Option<Turn> {
        let mut result = None;
        for _ in 0..(seconds / 0.1).round() as usize {
            result = result.or(detector.feed(level, 0.1));
        }
        result
    }

    #[test]
    fn the_level_scale_runs_from_silence_to_full_scale() {
        assert_eq!(level(&[]), 0.0);
        assert_eq!(level(&[0; 160]), 0.0);
        assert!((level(&[i16::MAX; 160]) - 1.0).abs() < 0.01);
        // About -20 dB.
        assert!((level(&[3277; 160]) - 0.6).abs() < 0.02);
    }

    #[test]
    fn speech_then_the_end_pause_ends_the_message_once() {
        let mut d = TurnDetector::new(2.0, 20.0);
        assert_eq!(run(&mut d, 0.7, 1.0), None);
        assert!(d.has_speech());
        assert_eq!(run(&mut d, 0.02, 1.5), None);
        // Speech again resets the pause.
        assert_eq!(run(&mut d, 0.7, 0.5), None);
        assert_eq!(run(&mut d, 0.02, 2.1), Some(Turn::EndMessage));
        assert_eq!(d.feed(0.7, 0.1), None, "it reports once");
    }

    #[test]
    fn nothing_said_gives_up_after_the_silence_limit_and_a_click_does_not_count_as_speech() {
        let mut d = TurnDetector::new(2.5, 5.0);
        // 0.1 s above the threshold is a click.
        assert_eq!(d.feed(0.9, 0.1), None);
        assert!(!d.has_speech());
        assert_eq!(run(&mut d, 0.02, 4.0), None);
        assert_eq!(run(&mut d, 0.02, 1.2), Some(Turn::GiveUp));
    }

    #[test]
    fn a_steady_noise_raises_the_floor_so_it_is_not_taken_for_speech() {
        let mut d = TurnDetector::new(2.5, 60.0);
        // 0.25 is above the minimum of 0.2 until the floor catches up with it.
        run(&mut d, 0.25, 0.1);
        for _ in 0..4000 {
            d.feed(0.1, 0.1);
        }
        assert!(!d.has_speech());
    }
}
