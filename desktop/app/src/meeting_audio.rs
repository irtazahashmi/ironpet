//! The audio player of a transcript page: decodes the meeting's m4a (AAC in an MP4 container) to mono samples, and plays them on the
//! default output with play, pause and seek. The whole file is decoded at once, so a meeting of an hour takes about 230 MB of samples at
//! 16 kHz. The Mac plays the same file with AVFoundation.

use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::Arc;

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{FromSample, SampleFormat, SizedSample, Stream};
use symphonia::core::audio::SampleBuffer;
use symphonia::core::codecs::DecoderOptions;
use symphonia::core::errors::Error as SymphoniaError;
use symphonia::core::formats::FormatOptions;
use symphonia::core::io::MediaSourceStream;
use symphonia::core::meta::MetadataOptions;
use symphonia::core::probe::Hint;

/// A decoded recording: mono samples and their rate.
pub struct Decoded {
    pub samples: Vec<f32>,
    pub rate: u32,
}

/// Decodes the bytes of an m4a file.
pub fn decode(bytes: Vec<u8>) -> Result<Decoded, String> {
    let source = MediaSourceStream::new(Box::new(std::io::Cursor::new(bytes)), Default::default());
    let mut hint = Hint::new();
    hint.with_extension("m4a");
    let probed = symphonia::default::get_probe()
        .format(&hint, source, &FormatOptions::default(), &MetadataOptions::default())
        .map_err(|e| format!("The audio is not a file ironpet can play: {e}"))?;
    let mut format = probed.format;
    let track = format.default_track().ok_or("The audio has no track.")?;
    let id = track.id;
    let rate = track.codec_params.sample_rate.ok_or("The audio does not say its sample rate.")?;
    let mut decoder = symphonia::default::get_codecs()
        .make(&track.codec_params, &DecoderOptions::default())
        .map_err(|e| format!("The audio's format is not supported: {e}"))?;
    let mut samples = Vec::new();
    loop {
        let packet = match format.next_packet() {
            Ok(p) => p,
            Err(SymphoniaError::IoError(e)) if e.kind() == std::io::ErrorKind::UnexpectedEof => break,
            Err(SymphoniaError::ResetRequired) => break,
            Err(e) => return Err(format!("The audio could not be read: {e}")),
        };
        if packet.track_id() != id {
            continue;
        }
        match decoder.decode(&packet) {
            Ok(buffer) => {
                let spec = *buffer.spec();
                let channels = spec.channels.count().max(1);
                let mut converted = SampleBuffer::<f32>::new(buffer.capacity() as u64, spec);
                converted.copy_interleaved_ref(buffer);
                for frame in converted.samples().chunks(channels) {
                    samples.push(frame.iter().sum::<f32>() / channels as f32);
                }
            }
            // A damaged packet is skipped, as players do.
            Err(SymphoniaError::DecodeError(_)) => continue,
            Err(e) => return Err(format!("The audio could not be decoded: {e}")),
        }
    }
    if samples.is_empty() {
        return Err("The audio is empty.".into());
    }
    Ok(Decoded { samples, rate })
}

/// Linear resampling of mono samples.
pub fn resample(samples: &[f32], from: u32, to: u32) -> Vec<f32> {
    if from == to || samples.is_empty() {
        return samples.to_vec();
    }
    let ratio = f64::from(from) / f64::from(to);
    let len = (samples.len() as f64 / ratio) as usize;
    (0..len)
        .map(|i| {
            let at = i as f64 * ratio;
            let (i0, frac) = (at as usize, (at - at.floor()) as f32);
            let a = samples[i0.min(samples.len() - 1)];
            let b = samples[(i0 + 1).min(samples.len() - 1)];
            a + (b - a) * frac
        })
        .collect()
}

struct Shared {
    samples: Vec<f32>,
    position: AtomicUsize,
    playing: AtomicBool,
}

/// Plays a decoded recording. Dropping it stops the sound.
pub struct Player {
    _stream: Stream,
    shared: Arc<Shared>,
    rate: u32,
}

impl Player {
    pub fn new(decoded: Decoded) -> Result<Self, String> {
        let device = cpal::default_host().default_output_device().ok_or("This computer has no speaker.")?;
        let supported = device.default_output_config().map_err(|e| format!("The speaker cannot be used: {e}"))?;
        let rate = supported.sample_rate().0;
        let channels = usize::from(supported.channels());
        let config = supported.config();
        let shared = Arc::new(Shared {
            samples: resample(&decoded.samples, decoded.rate, rate),
            position: AtomicUsize::new(0),
            playing: AtomicBool::new(false),
        });
        let stream = match supported.sample_format() {
            SampleFormat::F32 => output::<f32>(&device, &config, shared.clone(), channels),
            SampleFormat::I16 => output::<i16>(&device, &config, shared.clone(), channels),
            SampleFormat::U16 => output::<u16>(&device, &config, shared.clone(), channels),
            SampleFormat::I32 => output::<i32>(&device, &config, shared.clone(), channels),
            other => Err(format!("The speaker takes {other:?} samples, which ironpet cannot write.")),
        }?;
        stream.play().map_err(|e| format!("The speaker did not start: {e}"))?;
        Ok(Self { _stream: stream, shared, rate })
    }

    pub fn playing(&self) -> bool {
        self.shared.playing.load(Ordering::Relaxed)
    }

    /// Plays from the current position, or from the start when it ended.
    pub fn toggle(&self) {
        if self.playing() {
            self.shared.playing.store(false, Ordering::Relaxed);
        } else {
            if self.shared.position.load(Ordering::Relaxed) >= self.shared.samples.len() {
                self.shared.position.store(0, Ordering::Relaxed);
            }
            self.shared.playing.store(true, Ordering::Relaxed);
        }
    }

    pub fn duration(&self) -> f64 {
        self.shared.samples.len() as f64 / f64::from(self.rate)
    }

    pub fn position(&self) -> f64 {
        self.shared.position.load(Ordering::Relaxed).min(self.shared.samples.len()) as f64 / f64::from(self.rate)
    }

    /// Moves to a share of the recording, 0 to 1.
    pub fn seek(&self, share: f64) {
        let at = (share.clamp(0.0, 1.0) * self.shared.samples.len() as f64) as usize;
        self.shared.position.store(at, Ordering::Relaxed);
    }

    /// True once playback reached the end and stopped.
    pub fn ended(&self) -> bool {
        !self.playing() && self.shared.position.load(Ordering::Relaxed) >= self.shared.samples.len()
    }
}

fn output<T>(device: &cpal::Device, config: &cpal::StreamConfig, shared: Arc<Shared>, channels: usize) -> Result<Stream, String>
where
    T: SizedSample + FromSample<f32>,
{
    device
        .build_output_stream(
            config,
            move |data: &mut [T], _| {
                let playing = shared.playing.load(Ordering::Relaxed);
                let mut at = shared.position.load(Ordering::Relaxed);
                for frame in data.chunks_mut(channels) {
                    let sample = if playing && at < shared.samples.len() {
                        at += 1;
                        shared.samples[at - 1]
                    } else {
                        0.0
                    };
                    frame.fill(T::from_sample(sample));
                }
                if playing {
                    shared.position.store(at, Ordering::Relaxed);
                    if at >= shared.samples.len() {
                        shared.playing.store(false, Ordering::Relaxed);
                    }
                }
            },
            |_| {},
            None,
        )
        .map_err(|e| format!("The speaker cannot be opened: {e}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resampling_keeps_the_length_in_seconds_and_the_ends() {
        let ramp: Vec<f32> = (0..16_000).map(|i| i as f32 / 16_000.0).collect();
        let up = resample(&ramp, 16_000, 48_000);
        assert_eq!(up.len(), 48_000);
        assert!((up[0] - 0.0).abs() < 1e-6);
        assert!((up[24_000] - 0.5).abs() < 1e-3);
        assert_eq!(resample(&ramp, 16_000, 16_000), ramp);
        assert!(resample(&[], 8_000, 48_000).is_empty());
    }

    /// A made-up call, 1 s of tone in the left channel only, then 1 s in the right channel only. The player mixes the channels to one,
    /// so both voices are heard and both ears get the same signal.
    #[test]
    fn a_stereo_recording_is_mixed_to_the_middle() {
        let decoded = decode(include_bytes!("testdata/stereo-left-then-right.m4a").to_vec()).expect("decodes");
        assert_eq!(decoded.rate, 16_000);
        let level = |part: &[f32]| (part.iter().map(|s| s * s).sum::<f32>() / part.len() as f32).sqrt();
        let left_only = level(&decoded.samples[2_000..14_000]);
        let right_only = level(&decoded.samples[18_000..30_000]);
        assert!(left_only > 0.05, "the left-only voice is heard: {left_only}");
        assert!(right_only > 0.05, "the right-only voice is heard: {right_only}");
        assert!((left_only - right_only).abs() < 0.03, "both sides at the same level: {left_only} and {right_only}");
    }

    #[test]
    fn bytes_that_are_not_audio_fail_with_a_message() {
        let error = decode(b"not really audio".to_vec()).err().expect("an error");
        assert!(error.starts_with("The audio is not a file ironpet can play"), "{error}");
    }
}
