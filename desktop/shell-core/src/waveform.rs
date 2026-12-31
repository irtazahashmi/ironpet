//! The bars of a voice note recording. The same numbers as the Mac's `LevelBuffer` (IronPetKit): 25 bars a second, each the loudest
//! moment of its 40 ms on the `turn_detector::level` scale, falling to 70% of the bar before when the voice drops, and a bar is at
//! least 3 points tall.

use std::collections::VecDeque;

use crate::turn_detector;

/// 16-bit samples at 16 kHz in one bar.
pub const BAR_SAMPLES: usize = 16_000 / 25;
/// Bars kept, as the Mac keeps them.
pub const KEPT: usize = 400;
/// The width of a bar, which is also the least height of one.
pub const BAR_WIDTH: f32 = 3.0;

/// The bars of a recording, newest last.
#[derive(Default)]
pub struct Waveform {
    pub bars: VecDeque<f32>,
    peak: f32,
    samples: usize,
}

impl Waveform {
    /// Adds 16 kHz mono samples, which `voice_io::Mic` hands over after it mixed down and resampled the device's stream.
    pub fn push(&mut self, mut samples: &[i16]) {
        while !samples.is_empty() {
            let (now, rest) = samples.split_at(samples.len().min(BAR_SAMPLES - self.samples));
            samples = rest;
            // The loudest part of the 40 ms, so a short sound is not averaged away.
            self.peak = self.peak.max(turn_detector::level(now));
            self.samples += now.len();
            if self.samples == BAR_SAMPLES {
                let bar = self.peak.max(self.bars.back().copied().unwrap_or(0.0) * 0.7);
                self.bars.push_back(bar);
                if self.bars.len() > KEPT {
                    self.bars.pop_front();
                }
                (self.peak, self.samples) = (0.0, 0);
            }
        }
    }
}

/// The height of a bar of `level` (0 to 1) in an area `tall` points high.
pub fn bar_height(level: f32, tall: f32) -> f32 {
    (level * tall).max(BAR_WIDTH)
}
