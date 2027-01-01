//! The recording bars on a speech fixture and on silence, through the same path the microphone takes.

use ironpet_shell_core::voice::{parse_wav, to_i16, wav_f32, MicInput, RawCapture, Resampler, CAPTURE_SECONDS};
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

// The microphone path from the device's own format.
//
// `fixtures/speech-48k-f32.wav` is 1.3 s of speech at 48 kHz, f32, mono, the raw format of a Mac microphone. It was made with
//   say -o s.wav --file-format=WAVE --data-format=LEF32@48000 "Hello, quick note."
// and cut to its first 62400 samples with a 44-byte header (format tag 3). The tests add 0.5 s of a -60 dB noise floor at each end,
// as a real room has, so the file stays small.

const RATE: u32 = 48_000;
/// Frames per buffer, as cpal hands them over on macOS.
const BUFFER_FRAMES: usize = 512;
const PAD: usize = RATE as usize / 2;

/// A quiet room of about -60 dB (RMS 0.001), the same numbers on every run.
fn noise(len: usize, seed: u32) -> Vec<f32> {
    let mut x = seed.wrapping_mul(2_654_435_761).max(1);
    (0..len)
        .map(|_| {
            x ^= x << 13;
            x ^= x >> 17;
            x ^= x << 5;
            (x as f32 / u32::MAX as f32 - 0.5) * 2.0 * 0.001 * 3f32.sqrt()
        })
        .collect()
}

fn fixture() -> Vec<f32> {
    let wav = parse_wav(include_bytes!("fixtures/speech-48k-f32.wav")).expect("the fixture is a WAV file");
    assert_eq!((wav.rate, wav.channels), (RATE, 1));
    wav.samples
}

/// The speech with a noise floor around it. The speech starts at sample `PAD`.
fn mono() -> Vec<f32> {
    let speech = fixture();
    let (head, tail) = (noise(PAD, 1), noise(PAD, 2));
    let mut out = head;
    out.extend(speech.iter().zip(noise(speech.len(), 3)).map(|(s, n)| s + n));
    out.extend(tail);
    out
}

/// Mono samples as a device with `channels` channels gives them: `make(frame, sample, channel)`.
fn device(mono: &[f32], channels: usize, make: impl Fn(usize, f32, usize) -> f32) -> Vec<f32> {
    mono.iter().enumerate().flat_map(|(i, s)| (0..channels).map(move |c| (i, *s, c))).map(|(i, s, c)| make(i, s, c)).collect()
}

/// The bar levels of a device stream, through the entry point the microphone calls and `Waveform::push`.
fn bars(stream: &[f32], rate: u32, channels: u16) -> Vec<f32> {
    let mut input = MicInput::new(rate, channels);
    let mut wave = Waveform::default();
    for buffer in stream.chunks(BUFFER_FRAMES * usize::from(channels)) {
        wave.push(&input.push(buffer));
    }
    wave.bars.iter().copied().collect()
}

fn points(levels: &[f32]) -> Vec<f32> {
    levels.iter().map(|l| bar_height(*l, TALL)).collect()
}

/// The Mac's formula on the original floats: the RMS of each 40 ms in decibels, -50 dB is 0 and 0 dB is 1.
#[allow(unknown_lints, clippy::chunks_exact_to_as_chunks)]
fn envelope(mono: &[f32]) -> Vec<f32> {
    mono.chunks_exact(RATE as usize / 25)
        .map(|w| {
            let mean_square = w.iter().map(|s| s * s).sum::<f32>() / w.len() as f32;
            ((10.0 * mean_square.max(1e-10).log10() + 50.0) / 50.0).clamp(0.0, 1.0)
        })
        .collect()
}

fn pearson(a: &[f32], b: &[f32]) -> f32 {
    let n = a.len() as f32;
    let (ma, mb) = (a.iter().sum::<f32>() / n, b.iter().sum::<f32>() / n);
    let cov: f32 = a.iter().zip(b).map(|(x, y)| (x - ma) * (y - mb)).sum();
    let (va, vb): (f32, f32) = (a.iter().map(|x| (x - ma).powi(2)).sum(), b.iter().map(|y| (y - mb).powi(2)).sum());
    cov / (va * vb).sqrt()
}

/// Bars of the speech part: from the first window of the words to the last.
fn speech_range(len: usize) -> std::ops::Range<usize> {
    let first = PAD / (RATE as usize / 25);
    first..(first + fixture().len() / (RATE as usize / 25)).min(len)
}

#[test]
fn a_48k_mono_float_microphone_gives_bars_that_follow_the_voice() {
    let original = mono();
    let levels = bars(&original, RATE, 1);
    let env = envelope(&original);
    let range = speech_range(levels.len().min(env.len()));
    let (bar, env) = (&levels[range.clone()], &env[range]);
    let heights = points(bar);
    let loud = heights.iter().copied().fold(0.0, f32::max);
    let risen = heights.iter().filter(|h| **h > 3.0).count();
    let below = bar.iter().zip(env).map(|(b, e)| e - b).fold(f32::MIN, f32::max);
    let above = bar.iter().zip(env).map(|(b, e)| b - e).fold(f32::MIN, f32::max);
    let correlation = pearson(bar, env);
    eprintln!("mono 48k: {} bars, {risen} above 3 pt, loudest {loud:.1} of {TALL}, furthest below the envelope {below:.3}, furthest above {above:.3}, correlation {correlation:.3}", bar.len());
    assert!(risen * 2 >= bar.len(), "{risen} of {} bars above 3 pt", bar.len());
    assert!(loud >= TALL * 0.7, "the loudest bar is {loud} of {TALL}");
    assert!(below <= 0.05, "a bar sits {below} below the envelope");
    assert!(correlation >= 0.8, "correlation {correlation}");
}

fn assert_like_mono(name: &str, stream: &[f32], channels: u16) {
    let reference = points(&bars(&mono(), RATE, 1));
    let got = points(&bars(stream, RATE, channels));
    let worst = reference.iter().zip(&got).map(|(a, b)| (a - b).abs()).fold(0.0, f32::max);
    let loud = got.iter().copied().fold(0.0, f32::max);
    eprintln!("{name}: {} bars against {}, loudest {loud:.1} of {TALL}, furthest from mono {worst:.1} pt", got.len(), reference.len());
    assert_eq!(got.len(), reference.len(), "{name}");
    assert!(worst <= 3.0, "{name}: a bar is {worst} pt from the mono bar");
}

#[test]
fn two_identical_channels_give_the_mono_bars() {
    let stream = device(&mono(), 2, |_, s, _| s);
    assert_like_mono("2 channels, identical", &stream, 2);
}

#[test]
fn two_channels_with_inverted_polarity_give_the_mono_bars() {
    let stream = device(&mono(), 2, |_, s, c| if c == 0 { s } else { -s });
    assert_like_mono("2 channels, channel 1 inverted", &stream, 2);
}

#[test]
fn four_channels_with_the_voice_on_the_first_give_the_mono_bars() {
    let stream = device(&mono(), 4, |_, s, c| if c == 0 { s } else { s * 0.001 });
    assert_like_mono("4 channels, voice on channel 0, others at -60 dB", &stream, 4);
}

#[test]
fn silence_in_the_device_format_is_three_points_and_does_not_blink() {
    let room = |n: usize| noise(n, 5);
    let cases: [(&str, u32, u16, Vec<f32>); 4] = [
        ("zeros, 48 kHz, 2 channels", 48_000, 2, vec![0.0; 48_000 * 2 * 3]),
        ("zeros, 44.1 kHz, 1 channel", 44_100, 1, vec![0.0; 44_100 * 3]),
        ("-60 dB floor, 48 kHz, 2 channels", 48_000, 2, room(48_000 * 2 * 3)),
        ("-60 dB floor, 44.1 kHz, 1 channel", 44_100, 1, room(44_100 * 3)),
    ];
    for (name, rate, channels, stream) in cases {
        let heights = points(&bars(&stream, rate, channels));
        assert!(heights.len() >= 70, "{name}: {} bars", heights.len());
        assert!(heights.iter().all(|h| *h == 3.0), "{name}: {heights:?}");
    }
}

#[test]
fn one_channel_is_the_path_the_microphone_always_took() {
    let input = mono();
    let mut today = Resampler::new(RATE, 16_000, 1);
    let mut entry = MicInput::new(RATE, 1);
    for buffer in input.chunks(BUFFER_FRAMES) {
        assert_eq!(entry.push(buffer), to_i16(&today.process(buffer)));
    }
}

#[test]
fn the_raw_capture_is_a_wav_that_reads_back_and_stops_after_ten_seconds() {
    let (rate, channels) = (44_100u32, 2u16);
    let mut capture = RawCapture::new(rate, channels);
    let buffer: Vec<f32> = (0..1_024).map(|i| i as f32 / 2_048.0 - 0.25).collect();
    let per_second = rate as usize * usize::from(channels);
    let mut written = None;
    let mut fed = 0;
    while written.is_none() && fed < per_second * 11 {
        written = capture.push(&buffer);
        fed += buffer.len();
    }
    let file = written.expect("ten seconds fill the capture");
    let wav = parse_wav(&file).expect("the capture is a WAV file");
    assert_eq!((wav.rate, wav.channels), (rate, channels));
    assert_eq!(wav.samples.len(), per_second * CAPTURE_SECONDS);
    assert_eq!(wav.samples[..buffer.len()], buffer[..]);
    // Nothing more comes out once it is written.
    assert!(capture.push(&buffer).is_none());
    assert!(capture.finish().is_none());
}

#[test]
fn a_shorter_recording_is_written_once_when_it_ends_and_an_empty_one_not_at_all() {
    let mut capture = RawCapture::new(48_000, 1);
    assert!(capture.finish().is_none());
    assert!(capture.push(&[0.5; 480]).is_none());
    let wav = parse_wav(&capture.finish().expect("what was kept")).expect("a WAV file");
    assert_eq!((wav.rate, wav.channels, wav.samples.len()), (48_000, 1, 480));
    assert!(capture.finish().is_none());
    assert_eq!(parse_wav(&wav_f32(16_000, 2, &[0.25, -0.25])).expect("a WAV file").samples, vec![0.25, -0.25]);
}
