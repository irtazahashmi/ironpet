//! The microphone and the speaker of the chat's voice buttons, through cpal. What the audio means (frames, the five minute cap, the
//! resampling, the WAV reading) is in `ironpet_shell_core::voice`. This file only moves samples between a device and a channel.

use std::collections::VecDeque;
use std::sync::mpsc::{channel, Receiver, Sender};
use std::sync::{Arc, Mutex};

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{FromSample, Sample, SampleFormat, SizedSample, Stream};
use ironpet_shell_core::voice::{parse_wav, MicInput, RawCapture};

/// What the microphone thread reports.
pub enum MicEvent {
    /// 16 kHz mono samples.
    Samples(Vec<i16>),
    /// The device stopped.
    Failed(String),
}

/// An open microphone. Dropping it stops the device.
pub struct Mic {
    _stream: Stream,
    pub events: Receiver<MicEvent>,
    capture: Option<Capture>,
}

/// `IRONPET_MIC_CAPTURE`: where the first ten seconds of the device's stream go, and what has been kept of them.
type Capture = (std::path::PathBuf, Arc<Mutex<RawCapture>>);

impl Drop for Mic {
    fn drop(&mut self) {
        if let Some((path, capture)) = &self.capture {
            let wav = capture.lock().unwrap_or_else(|e| e.into_inner()).finish();
            save_capture(path, wav);
        }
    }
}

fn save_capture(path: &std::path::Path, wav: Option<Vec<u8>>) {
    if let Some(wav) = wav {
        match std::fs::write(path, wav) {
            Ok(()) => eprintln!("ironpet: microphone capture written to {}", path.display()),
            Err(e) => eprintln!("ironpet: microphone capture to {} failed: {e}", path.display()),
        }
    }
}

impl Mic {
    pub fn start() -> Result<Self, String> {
        let device = cpal::default_host()
            .default_input_device()
            .ok_or("No microphone was found. Connect one and try again.")?;
        let supported = device
            .default_input_config()
            .map_err(|e| format!("The microphone cannot be used: {e}. Check that the app may use the microphone in the system's privacy settings."))?;
        let (tx, events) = channel();
        let rate = supported.sample_rate().0;
        let channels = supported.channels();
        let config = supported.config();
        eprintln!(
            "ironpet: microphone {:?}, {:?} samples, {channels} channels, {rate} Hz",
            device.name().unwrap_or_else(|_| "unknown".into()),
            supported.sample_format()
        );
        let capture: Option<Capture> = std::env::var_os("IRONPET_MIC_CAPTURE")
            .filter(|p| !p.is_empty())
            .map(|p| (p.into(), Arc::new(Mutex::new(RawCapture::new(rate, channels)))));
        let raw = capture.clone();
        let stream = match supported.sample_format() {
            SampleFormat::F32 => input::<f32>(&device, &config, tx, rate, channels, raw),
            SampleFormat::I16 => input::<i16>(&device, &config, tx, rate, channels, raw),
            SampleFormat::U16 => input::<u16>(&device, &config, tx, rate, channels, raw),
            SampleFormat::I32 => input::<i32>(&device, &config, tx, rate, channels, raw),
            other => Err(format!("The microphone gives {other:?} samples, which ironpet cannot read.")),
        }?;
        stream.play().map_err(|e| format!("The microphone did not start: {e}"))?;
        Ok(Self { _stream: stream, events, capture })
    }
}

fn input<T>(
    device: &cpal::Device,
    config: &cpal::StreamConfig,
    tx: Sender<MicEvent>,
    rate: u32,
    channels: u16,
    capture: Option<Capture>,
) -> Result<Stream, String>
where
    T: SizedSample,
    f32: FromSample<T>,
{
    let mut input = MicInput::new(rate, channels);
    let failed = tx.clone();
    device
        .build_input_stream(
            config,
            move |data: &[T], _| {
                let floats: Vec<f32> = data.iter().map(|s| f32::from_sample(*s)).collect();
                if let Some((path, capture)) = &capture {
                    // Only memory until the ten seconds are full, then one write.
                    let full = capture.lock().unwrap_or_else(|e| e.into_inner()).push(&floats);
                    save_capture(path, full);
                }
                let samples = input.push(&floats);
                if !samples.is_empty() {
                    let _ = tx.send(MicEvent::Samples(samples));
                }
            },
            move |e| {
                let _ = failed.send(MicEvent::Failed(format!("The microphone stopped: {e}")));
            },
            None,
        )
        .map_err(|e| format!("The microphone cannot be opened: {e}. Check that the app may use the microphone in the system's privacy settings."))
}

/// An open speaker. It plays what `play` queues, in order, and `stop` drops the rest.
pub struct Speaker {
    _stream: Stream,
    queue: Arc<Mutex<VecDeque<f32>>>,
    rate: u32,
}

impl Speaker {
    pub fn open() -> Result<Self, String> {
        let device = cpal::default_host().default_output_device().ok_or("No speaker was found.")?;
        let supported = device.default_output_config().map_err(|e| format!("The speaker cannot be used: {e}"))?;
        let rate = supported.sample_rate().0;
        let channels = usize::from(supported.channels());
        let config = supported.config();
        let queue = Arc::new(Mutex::new(VecDeque::new()));
        let stream = match supported.sample_format() {
            SampleFormat::F32 => output::<f32>(&device, &config, queue.clone(), channels),
            SampleFormat::I16 => output::<i16>(&device, &config, queue.clone(), channels),
            SampleFormat::U16 => output::<u16>(&device, &config, queue.clone(), channels),
            SampleFormat::I32 => output::<i32>(&device, &config, queue.clone(), channels),
            other => Err(format!("The speaker takes {other:?} samples, which ironpet cannot write.")),
        }?;
        stream.play().map_err(|e| format!("The speaker did not start: {e}"))?;
        Ok(Self { _stream: stream, queue, rate })
    }

    /// Queues one WAV after what is playing.
    pub fn play(&self, wav: &[u8]) -> Result<(), String> {
        let samples = parse_wav(wav)?.to_mono(self.rate);
        if let Ok(mut queue) = self.queue.lock() {
            queue.extend(samples);
        }
        Ok(())
    }

    pub fn stop(&self) {
        if let Ok(mut queue) = self.queue.lock() {
            queue.clear();
        }
    }

    /// True while queued audio is left.
    pub fn playing(&self) -> bool {
        self.queue.lock().map(|q| !q.is_empty()).unwrap_or(false)
    }
}

fn output<T>(device: &cpal::Device, config: &cpal::StreamConfig, queue: Arc<Mutex<VecDeque<f32>>>, channels: usize) -> Result<Stream, String>
where
    T: SizedSample + FromSample<f32>,
{
    device
        .build_output_stream(
            config,
            move |data: &mut [T], _| {
                let mut queue = queue.lock().unwrap_or_else(|e| e.into_inner());
                for frame in data.chunks_mut(channels) {
                    let sample = T::from_sample(queue.pop_front().unwrap_or(0.0));
                    frame.fill(sample);
                }
            },
            |_| {},
            None,
        )
        .map_err(|e| format!("The speaker cannot be opened: {e}"))
}
