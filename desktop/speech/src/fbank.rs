//! Kaldi-style filter bank features, as WeSpeaker computes them for its ResNet speaker models: 25 ms Hamming windows every 10 ms,
//! pre-emphasis 0.97, DC offset removed, a 512-point power spectrum, 80 mel bins from 20 Hz to the Nyquist frequency, natural log,
//! then the mean of each bin over the clip subtracted. The values match `torchaudio.compliance.kaldi.fbank` (see the fixture test).

use rustfft::{num_complex::Complex, FftPlanner};

pub const BINS: usize = 80;
const FRAME: usize = 400;
const SHIFT: usize = 160;
const FFT: usize = 512;
const RATE: f32 = 16_000.0;
const LOW_HZ: f32 = 20.0;
const PREEMPHASIS: f32 = 0.97;

fn mel(hz: f32) -> f32 {
    1127.0 * (1.0 + hz / 700.0).ln()
}

/// 80 triangular filters over the first 256 FFT bins (the 257th, the Nyquist bin, has weight 0, as in Kaldi).
fn mel_banks() -> Vec<[f32; FFT / 2]> {
    let fft_bin_width = RATE / FFT as f32;
    let (low, high) = (mel(LOW_HZ), mel(RATE / 2.0));
    let delta = (high - low) / (BINS as f32 + 1.0);
    (0..BINS)
        .map(|b| {
            let (left, center, right) = (low + b as f32 * delta, low + (b as f32 + 1.0) * delta, low + (b as f32 + 2.0) * delta);
            let mut row = [0.0f32; FFT / 2];
            for (k, w) in row.iter_mut().enumerate() {
                let m = mel(fft_bin_width * k as f32);
                let up = (m - left) / (center - left);
                let down = (right - m) / (right - center);
                *w = up.min(down).max(0.0);
            }
            row
        })
        .collect()
}

/// Features of 16 kHz samples in the range -1 to 1: one row of 80 values per frame. Empty when the clip is shorter than one frame.
pub fn fbank(samples: &[f32]) -> Vec<[f32; BINS]> {
    if samples.len() < FRAME {
        return Vec::new();
    }
    let frames = 1 + (samples.len() - FRAME) / SHIFT;
    let window: Vec<f32> = (0..FRAME).map(|i| 0.54 - 0.46 * (2.0 * std::f32::consts::PI * i as f32 / (FRAME as f32 - 1.0)).cos()).collect();
    let banks = mel_banks();
    let fft = FftPlanner::<f32>::new().plan_fft_forward(FFT);
    let mut rows = Vec::with_capacity(frames);
    let mut buffer = vec![Complex::new(0.0f32, 0.0); FFT];
    for f in 0..frames {
        // The model was trained on 16-bit sample values.
        let mut x: Vec<f32> = samples[f * SHIFT..f * SHIFT + FRAME].iter().map(|s| s * 32768.0).collect();
        let mean = x.iter().sum::<f32>() / FRAME as f32;
        x.iter_mut().for_each(|v| *v -= mean);
        let first = x[0];
        for i in (1..FRAME).rev() {
            x[i] -= PREEMPHASIS * x[i - 1];
        }
        x[0] -= PREEMPHASIS * first;
        for (i, slot) in buffer.iter_mut().enumerate() {
            *slot = Complex::new(if i < FRAME { x[i] * window[i] } else { 0.0 }, 0.0);
        }
        fft.process(&mut buffer);
        let power: Vec<f32> = buffer[..FFT / 2].iter().map(|c| c.norm_sqr()).collect();
        let mut row = [0.0f32; BINS];
        for (b, out) in row.iter_mut().enumerate() {
            let energy: f32 = banks[b].iter().zip(&power).map(|(w, p)| w * p).sum();
            *out = energy.max(f32::EPSILON).ln();
        }
        rows.push(row);
    }
    // Cepstral mean normalisation over the clip.
    for b in 0..BINS {
        let mean = rows.iter().map(|r| r[b]).sum::<f32>() / rows.len() as f32;
        rows.iter_mut().for_each(|r| r[b] -= mean);
    }
    rows
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The made-up chirp the fixture was computed from. `tests/fbank_fixture.json` holds rows 0, 50 and 98 of
    /// `torchaudio.compliance.kaldi.fbank(wave * 32768, num_mel_bins=80, frame_length=25, frame_shift=10, dither=0, window_type="hamming")`
    /// minus the column means, computed once with torchaudio.
    fn chirp() -> Vec<f32> {
        (0..16_000)
            .map(|i| {
                let t = i as f64 / 16_000.0;
                (0.4 * (2.0 * std::f64::consts::PI * (200.0 * t + 300.0 * t * t)).sin() + 0.1 * (2.0 * std::f64::consts::PI * 440.0 * t).sin()) as f32
            })
            .collect()
    }

    #[test]
    fn the_features_match_the_torchaudio_fixture() {
        let fixture: serde_json::Value = serde_json::from_str(include_str!("../tests/fbank_fixture.json")).unwrap();
        let rows = fbank(&chirp());
        assert_eq!(rows.len() as u64, fixture["frames"].as_u64().unwrap());
        let mut worst = 0.0f32;
        for (index, expected) in fixture["rows"].as_object().unwrap() {
            let row = &rows[index.parse::<usize>().unwrap()];
            for (a, b) in row.iter().zip(expected.as_array().unwrap()) {
                worst = worst.max((a - b.as_f64().unwrap() as f32).abs());
            }
        }
        assert!(worst < 0.05, "largest difference from torchaudio is {worst}");
    }

    #[test]
    fn a_clip_shorter_than_a_frame_has_no_features_and_means_are_removed() {
        assert!(fbank(&[0.0; 399]).is_empty());
        let rows = fbank(&chirp());
        for b in 0..BINS {
            assert!((rows.iter().map(|r| r[b]).sum::<f32>() / rows.len() as f32).abs() < 1e-3);
        }
    }
}
