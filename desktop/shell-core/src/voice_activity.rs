//! Finds where speech starts and ends in the microphone's loudness, one frame at a time. A port of the Mac's `VoiceActivity` with
//! the wake word tuning, plus the cutter that keeps a lead-in and collects the samples of one utterance. Loudness is `level` of
//! `turn_detector`: 0 at -50 dB and below, 1 at 0 dB. The start threshold sits above the room's noise floor, which it follows
//! while nobody speaks, so a fan or a busy café does not count as talking.

pub const SAMPLE_RATE: u32 = 16_000;

#[derive(Debug, Clone, Copy)]
pub struct Tuning {
    pub start_hold: f64,
    pub min_start_level: f32,
    pub start_margin: f32,
    pub max_start_level: f32,
    pub end_drop: f32,
    pub hangover: f64,
    pub min_speech: f64,
    pub max_utterance: f64,
}

impl Tuning {
    /// For the wake word, heard from a laptop's own microphone about 60 cm away. Speech there is around -40 dB, which is 0.2 on the
    /// level scale. The start threshold is -43 dB at lowest and otherwise 0.06 above the noise floor.
    pub const WAKE_WORD: Tuning = Tuning {
        start_hold: 0.12,
        min_start_level: 0.14,
        start_margin: 0.06,
        max_start_level: 0.9,
        end_drop: 0.08,
        hangover: 0.7,
        min_speech: 0.3,
        max_utterance: 30.0,
    };
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Event {
    Started,
    /// The utterance ended. `voiced` is how long it was, without the closing pause.
    Ended { voiced: f64 },
    /// Too short to be speech.
    Discarded,
}

#[derive(Debug, Clone)]
pub struct VoiceActivity {
    pub tuning: Tuning,
    speaking: bool,
    noise_floor: f32,
    above: f64,
    length: f64,
    pause: f64,
}

impl VoiceActivity {
    pub fn new(tuning: Tuning) -> Self {
        Self { tuning, speaking: false, noise_floor: 0.1, above: 0.0, length: 0.0, pause: 0.0 }
    }

    pub fn is_speaking(&self) -> bool {
        self.speaking
    }

    pub fn noise_floor(&self) -> f32 {
        self.noise_floor
    }

    pub fn start_level(&self) -> f32 {
        (self.noise_floor + self.tuning.start_margin).min(self.tuning.max_start_level).max(self.tuning.min_start_level)
    }

    /// Feeds one frame: its level and how long it lasts. Returns what changed, if anything.
    pub fn feed(&mut self, level: f32, duration: f64) -> Option<Event> {
        if self.speaking {
            return self.continue_speech(level, duration);
        }
        if level >= self.start_level() {
            self.above += duration;
            if self.above >= self.tuning.start_hold {
                self.speaking = true;
                self.length = self.above;
                self.pause = 0.0;
                self.above = 0.0;
                return Some(Event::Started);
            }
        } else {
            self.above = 0.0;
            // A slow average that falls faster than it rises, so one loud moment does not lift the floor for long.
            let rate = if level < self.noise_floor { 0.05 } else { 0.005 };
            self.noise_floor += (level - self.noise_floor) * rate;
        }
        None
    }

    fn continue_speech(&mut self, level: f32, duration: f64) -> Option<Event> {
        self.length += duration;
        if level >= self.start_level() - self.tuning.end_drop {
            self.pause = 0.0;
        } else {
            self.pause += duration;
        }
        if self.pause < self.tuning.hangover && self.length < self.tuning.max_utterance {
            return None;
        }
        let voiced = self.length - self.pause;
        self.reset();
        Some(if voiced >= self.tuning.min_speech { Event::Ended { voiced } } else { Event::Discarded })
    }

    /// Forgets the utterance in progress, keeping the noise floor.
    pub fn reset(&mut self) {
        self.speaking = false;
        self.above = 0.0;
        self.length = 0.0;
        self.pause = 0.0;
    }
}

/// What the cutter hands back.
#[derive(Debug, Clone, PartialEq)]
pub enum Cut {
    Started,
    /// The whole utterance, 16 kHz mono.
    Finished(Vec<i16>),
    Discarded,
}

/// Cuts the microphone's stream into utterances: keeps a short lead-in so the first syllable is not lost and collects the samples
/// while `VoiceActivity` says someone is speaking.
#[derive(Debug, Clone)]
pub struct UtteranceCutter {
    pub activity: VoiceActivity,
    lead: Vec<i16>,
    utterance: Vec<i16>,
}

/// Audio kept from before speech was detected: the detector needs `start_hold` to be sure.
pub const LEAD_IN: f64 = 0.35;

impl UtteranceCutter {
    pub fn new(tuning: Tuning) -> Self {
        Self { activity: VoiceActivity::new(tuning), lead: Vec::new(), utterance: Vec::new() }
    }

    pub fn feed(&mut self, samples: &[i16], level: f32) -> Option<Cut> {
        let duration = samples.len() as f64 / f64::from(SAMPLE_RATE);
        match self.activity.feed(level, duration) {
            Some(Event::Started) => {
                self.utterance = std::mem::take(&mut self.lead);
                self.utterance.extend_from_slice(samples);
                Some(Cut::Started)
            }
            Some(Event::Ended { .. }) => {
                self.utterance.extend_from_slice(samples);
                Some(Cut::Finished(std::mem::take(&mut self.utterance)))
            }
            Some(Event::Discarded) => {
                self.utterance.clear();
                Some(Cut::Discarded)
            }
            None => {
                if self.activity.is_speaking() {
                    self.utterance.extend_from_slice(samples);
                } else {
                    self.lead.extend_from_slice(samples);
                    let keep = (LEAD_IN * f64::from(SAMPLE_RATE)) as usize;
                    if self.lead.len() > keep {
                        self.lead.drain(..self.lead.len() - keep);
                    }
                }
                None
            }
        }
    }

    /// Drops the utterance in progress, for when listening stops.
    pub fn reset(&mut self) {
        self.activity.reset();
        self.lead.clear();
        self.utterance.clear();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn frames(activity: &mut VoiceActivity, level: f32, seconds: f64) -> Vec<Event> {
        let mut out = Vec::new();
        for _ in 0..(seconds * 100.0) as usize {
            out.extend(activity.feed(level, 0.01));
        }
        out
    }

    #[test]
    fn speech_starts_after_the_hold_and_ends_after_the_hangover() {
        let mut a = VoiceActivity::new(Tuning::WAKE_WORD);
        assert!(frames(&mut a, 0.05, 1.0).is_empty());
        assert_eq!(frames(&mut a, 0.5, 0.2), vec![Event::Started]);
        let ended = frames(&mut a, 0.5, 1.0).len() + frames(&mut a, 0.02, 1.0).len();
        assert_eq!(ended, 1);
        assert!(!a.is_speaking());
    }

    #[test]
    fn a_click_is_discarded_and_a_steady_fan_never_starts() {
        let mut a = VoiceActivity::new(Tuning::WAKE_WORD);
        frames(&mut a, 0.05, 1.0);
        assert_eq!(frames(&mut a, 0.5, 0.13), vec![Event::Started]);
        assert_eq!(frames(&mut a, 0.02, 1.0), vec![Event::Discarded]);
        let mut fan = VoiceActivity::new(Tuning::WAKE_WORD);
        assert!(frames(&mut fan, 0.12, 20.0).is_empty(), "a steady 0.12 stays below floor plus margin once the floor settles");
    }

    #[test]
    fn a_talking_that_never_stops_is_cut_at_the_longest_utterance() {
        let mut a = VoiceActivity::new(Tuning::WAKE_WORD);
        let events = frames(&mut a, 0.6, 31.0);
        assert!(matches!(events[1], Event::Ended { voiced } if (voiced - 30.0).abs() < 0.1), "cut at 30 s: {events:?}");
    }

    #[test]
    fn the_cutter_keeps_a_lead_in_and_returns_the_utterance() {
        let mut cutter = UtteranceCutter::new(Tuning::WAKE_WORD);
        let quiet = vec![1i16; 160];
        for _ in 0..100 {
            cutter.feed(&quiet, 0.05);
        }
        let loud = vec![9000i16; 160];
        let mut done = None;
        for _ in 0..40 {
            if let Some(Cut::Finished(s)) = cutter.feed(&loud, 0.6) {
                done = Some(s);
            }
        }
        for _ in 0..100 {
            if let Some(Cut::Finished(s)) = cutter.feed(&quiet, 0.02) {
                done = Some(s);
            }
        }
        let samples = done.expect("an utterance");
        assert!(samples.len() > (LEAD_IN * 16_000.0) as usize, "lead-in plus speech, {} samples", samples.len());
        assert_eq!(samples[0], 1, "it opens with the lead-in");
    }
}
