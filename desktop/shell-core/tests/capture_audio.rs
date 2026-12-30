//! The conversion to 16 kHz mono 16-bit, with sine waves as input.

use ironpet_shell_core::capture_audio::{level, mix, RawReader, Resampler, TrackKind, TRACK_RATE};

fn sine(rate: u32, channels: usize, hz: f32, seconds: f32) -> Vec<f32> {
    (0..(rate as f32 * seconds) as usize).flat_map(|i| std::iter::repeat((2.0 * std::f32::consts::PI * hz * i as f32 / rate as f32).sin() * 0.5).take(channels)).collect()
}

/// The frequency of a signal, from its zero crossings.
fn hz(samples: &[i16]) -> f32 {
    let crossings = samples.windows(2).filter(|w| w[0] < 0 && w[1] >= 0).count();
    crossings as f32 * TRACK_RATE as f32 / samples.len() as f32
}

fn rms(samples: &[i16]) -> f32 {
    (samples.iter().map(|s| (*s as f32).powi(2)).sum::<f32>() / samples.len() as f32).sqrt() / 32768.0
}

#[test]
fn forty_eight_kilohertz_stereo_becomes_sixteen_kilohertz_mono() {
    let mut r = Resampler::new(48_000, 2);
    let out = r.push_f32(&sine(48_000, 2, 440.0, 2.0));
    // Two seconds in, 32 000 samples out, less the filter's delay.
    assert!((out.len() as i64 - 32_000).abs() < 64, "{}", out.len());
    let body = &out[1000..out.len() - 100];
    assert!((hz(body) - 440.0).abs() < 8.0, "{}", hz(body));
    assert!((rms(body) - 0.5 / 2f32.sqrt()).abs() < 0.03, "{}", rms(body));
}

#[test]
fn blocks_of_any_size_give_the_samples_of_one_long_block() {
    let input = sine(44_100, 1, 300.0, 1.0);
    let whole = Resampler::new(44_100, 1).push_f32(&input);
    let mut split = Resampler::new(44_100, 1);
    let mut parts = Vec::new();
    for block in input.chunks(333) {
        parts.extend(split.push_f32(block));
    }
    assert_eq!(whole, parts);
}

#[test]
fn a_tone_above_eight_kilohertz_does_not_fold_back() {
    let out = Resampler::new(48_000, 1).push_f32(&sine(48_000, 1, 11_000.0, 1.0));
    assert!(rms(&out[500..]) < 0.02, "{}", rms(&out[500..]));
}

#[test]
fn sixteen_kilohertz_mono_passes_through() {
    let input = sine(16_000, 1, 500.0, 1.0);
    let out = Resampler::new(16_000, 1).push_f32(&input);
    assert!((out.len() as i64 - 16_000).abs() < 64);
    assert!((hz(&out[200..]) - 500.0).abs() < 8.0);
    assert!(rms(&out[200..out.len() - 100]) > 0.3);
}

#[test]
fn sixteen_bit_input_is_read_like_float_input() {
    let floats = sine(32_000, 1, 400.0, 0.5);
    let ints: Vec<i16> = floats.iter().map(|f| (f * 32768.0) as i16).collect();
    let a = Resampler::new(32_000, 1).push_f32(&floats);
    let b = Resampler::new(32_000, 1).push_i16(&ints);
    assert_eq!(a.len(), b.len());
    assert!(a.iter().zip(&b).all(|(x, y)| (*x as i32 - *y as i32).abs() < 4));
}

#[test]
fn raw_bytes_keep_a_split_sample_for_the_next_block() {
    let mut reader = RawReader::default();
    let bytes: Vec<u8> = [1i16, -2, 300, -32768].iter().flat_map(|s| s.to_le_bytes()).collect();
    let mut got = reader.push(&bytes[..3]);
    got.extend(reader.push(&bytes[3..4]));
    got.extend(reader.push(&bytes[4..]));
    assert_eq!(got, [1, -2, 300, -32768]);
}

#[test]
fn level_is_the_peak_and_mixing_adds_with_a_limit() {
    assert_eq!(level(&[]), 0.0);
    assert!((level(&[100, -16384, 5]) - 0.5).abs() < 1e-6);
    assert_eq!(level(&[i16::MIN]), 1.0);
    assert_eq!(mix(&[&[1, 2, 3], &[10]]), [11, 2, 3]);
    assert_eq!(mix(&[&[30000], &[30000]]), [32767]);
    assert_eq!(mix(&[]), Vec::<i16>::new());
}

#[test]
fn tracks_have_the_names_of_the_recording_protocol() {
    assert_eq!([TrackKind::Me, TrackKind::Them, TrackKind::Room].map(TrackKind::wire), ["me", "them", "room"]);
}
