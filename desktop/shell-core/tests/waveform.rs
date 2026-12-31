//! The recording bars on a speech fixture and on silence, through the same path the microphone takes.

use ironpet_shell_core::voice::{parse_wav, to_i16, Resampler};
use ironpet_shell_core::waveform::{bar_height, Waveform, BAR_SAMPLES};

const TALL: f32 = 28.0;

fn speech() -> Vec<i16> {
    let wav = parse_wav(include_bytes!("fixtures/speech-16k-mono.wav")).expect("the fixture is a WAV file");
    assert_eq!((wav.rate, wav.channels), (16_000, 1));
    to_i16(&wav.samples)
}

fn heights(samples: &[i16]) -> Vec<f32> {
    let mut wave = Waveform::default();
    wave.push(samples);
    wave.bars.iter().map(|level| bar_height(*level, TALL)).collect()
}

#[test]
fn speech_bars_spread_over_most_of_the_range() {
    let bars = heights(&speech());
    assert!(bars.len() >= 60, "{} bars", bars.len());
    let (low, high) = bars.iter().fold((f32::MAX, 0.0f32), |(l, h), b| (l.min(*b), h.max(*b)));
    assert!(high >= TALL * 0.7, "the loudest bar is {high} of {TALL}");
    assert!(low <= TALL * 0.35, "the quietest bar is {low} of {TALL}");
    // The bars move from one to the next, they are not a flat row.
    let moving = bars.windows(2).filter(|w| (w[0] - w[1]).abs() > 1.0).count();
    assert!(moving * 3 >= bars.len(), "{moving} of {} bars changed", bars.len());
}

#[test]
fn silence_bars_sit_at_three_points_and_do_not_move() {
    let bars = heights(&vec![0i16; 16_000 * 3]);
    assert_eq!(bars.len(), 75);
    assert!(bars.iter().all(|b| *b == 3.0), "{bars:?}");
    // A quiet room (about -60 dB) is silence as well.
    let room: Vec<i16> = (0..16_000 * 3).map(|i| (((i * 7919) % 65) as i16) - 32).collect();
    assert!(heights(&room).iter().all(|b| *b == 3.0));
}

#[test]
fn a_48k_stereo_float_device_gives_the_same_bars_as_16k_mono() {
    let mono = speech();
    // The device's stream: 48 kHz, two channels, each sample repeated three times.
    let device: Vec<f32> = mono.iter().flat_map(|s| std::iter::repeat_n(f32::from(*s) / 32768.0, 6)).collect();
    let mut resampler = Resampler::new(48_000, 16_000, 2);
    let mut through = Vec::new();
    for block in device.chunks(1_024) {
        through.extend(to_i16(&resampler.process(block)));
    }
    let (direct, resampled) = (heights(&mono), heights(&through));
    assert!(resampled.len().abs_diff(direct.len()) <= 2, "{} against {}", resampled.len(), direct.len());
    let high = |bars: &[f32]| bars.iter().copied().fold(0.0, f32::max);
    assert!((high(&direct) - high(&resampled)).abs() < 3.0);
}

#[test]
fn a_bar_falls_to_70_percent_of_the_one_before() {
    let mut wave = Waveform::default();
    wave.push(&vec![20_000; BAR_SAMPLES]);
    let loud = wave.bars[0];
    wave.push(&vec![0; BAR_SAMPLES * 2]);
    assert!((wave.bars[1] - loud * 0.7).abs() < 1e-4);
    assert!((wave.bars[2] - loud * 0.49).abs() < 1e-4);
}
