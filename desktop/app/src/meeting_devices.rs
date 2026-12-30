//! The devices of a meeting recording on Windows and Linux: the microphone through cpal on both, and the other side's audio through
//! WASAPI process loopback on Windows (`loopback_windows`) or `pw-record` and `parec` on Linux (`shell-core::linux_capture`). Every
//! device writes 16 kHz mono 16-bit samples to a `TrackSink` through a `Feeder`. What a recording does with them is #1357's.

use std::sync::mpsc::{channel, Sender};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::Instant;

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{FromSample, Sample, SampleFormat, SizedSample};
use ironpet_shell_core::call_apps::CallApp;
use ironpet_shell_core::capture_audio::{TrackKind, TrackSink};
use ironpet_shell_core::meeting_capture::{Feeder, Source, Sources};

/// Whose audio the `them` track holds.
#[derive(Debug, Clone, Copy)]
pub enum Them {
    App(&'static CallApp),
    AllSystemAudio,
}

pub struct Devices {
    pub them: Them,
}

impl Sources for Devices {
    fn microphone(&self, track: TrackKind, sink: Arc<Mutex<dyn TrackSink>>, meter: Arc<Mutex<f32>>) -> Result<Box<dyn Source>, String> {
        Ok(Box::new(Microphone::start(track, sink, meter)?))
    }

    fn them(&self, sink: Arc<Mutex<dyn TrackSink>>) -> Result<Box<dyn Source>, String> {
        #[cfg(windows)]
        {
            Ok(Box::new(crate::loopback_windows::Loopback::start(self.them, sink)?))
        }
        #[cfg(target_os = "linux")]
        {
            Ok(Box::new(linux::start(self.them, sink)?))
        }
        #[cfg(not(any(windows, target_os = "linux")))]
        {
            let _ = sink;
            Err("This computer cannot record another app's audio.".into())
        }
    }
}

/// The microphone. cpal's stream cannot move between threads on every system, so a thread of its own opens it and holds it until stopped.
pub struct Microphone {
    stop: Sender<()>,
    thread: Option<JoinHandle<()>>,
}

impl Microphone {
    pub fn start(track: TrackKind, sink: Arc<Mutex<dyn TrackSink>>, meter: Arc<Mutex<f32>>) -> Result<Microphone, String> {
        let (stop, stopped) = channel::<()>();
        let (ready_tx, ready) = channel::<Result<(), String>>();
        let thread = std::thread::spawn(move || {
            let stream = open(track, sink, meter);
            match stream {
                Ok(stream) => {
                    let _ = ready_tx.send(Ok(()));
                    // Holds the stream until `stop` is sent or its sender is dropped.
                    let _ = stopped.recv();
                    drop(stream);
                }
                Err(e) => {
                    let _ = ready_tx.send(Err(e));
                }
            }
        });
        match ready.recv() {
            Ok(Ok(())) => Ok(Microphone { stop, thread: Some(thread) }),
            Ok(Err(e)) => {
                let _ = thread.join();
                Err(e)
            }
            Err(_) => Err("The microphone did not start.".into()),
        }
    }
}

impl Source for Microphone {
    fn stop(mut self: Box<Self>) {
        let _ = self.stop.send(());
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

fn open(track: TrackKind, sink: Arc<Mutex<dyn TrackSink>>, meter: Arc<Mutex<f32>>) -> Result<cpal::Stream, String> {
    let device = cpal::default_host().default_input_device().ok_or("No microphone was found. Connect one and try again.")?;
    let supported = device
        .default_input_config()
        .map_err(|e| format!("The microphone cannot be used: {e}. Check that the app may use the microphone in the system's privacy settings."))?;
    let (rate, channels) = (supported.sample_rate().0, supported.channels());
    let config = supported.config();
    let stream = match supported.sample_format() {
        SampleFormat::F32 => build::<f32>(&device, &config, track, sink, meter, rate, channels),
        SampleFormat::I16 => build::<i16>(&device, &config, track, sink, meter, rate, channels),
        SampleFormat::U16 => build::<u16>(&device, &config, track, sink, meter, rate, channels),
        SampleFormat::I32 => build::<i32>(&device, &config, track, sink, meter, rate, channels),
        other => Err(format!("The microphone gives {other:?} samples, which ironpet cannot read.")),
    }?;
    stream.play().map_err(|e| format!("The microphone did not start: {e}"))?;
    Ok(stream)
}

fn build<T>(
    device: &cpal::Device,
    config: &cpal::StreamConfig,
    track: TrackKind,
    sink: Arc<Mutex<dyn TrackSink>>,
    meter: Arc<Mutex<f32>>,
    rate: u32,
    channels: u16,
) -> Result<cpal::Stream, String>
where
    T: SizedSample,
    f32: FromSample<T>,
{
    let mut feeder = Feeder::new(track, rate, channels, sink, meter);
    let started = Instant::now();
    device
        .build_input_stream(
            config,
            move |data: &[T], _| {
                let floats: Vec<f32> = data.iter().map(|s| f32::from_sample(*s)).collect();
                feeder.feed_f32(&floats);
                feeder.keep_pace(started.elapsed().as_secs_f64());
            },
            // The device stopped (unplugged, or the system took it). The track keeps its length through `keep_pace` of the next block.
            |_| {},
            None,
        )
        .map_err(|e| format!("The microphone cannot be opened: {e}. Check that the app may use the microphone in the system's privacy settings."))
}

#[cfg(target_os = "linux")]
mod linux {
    use super::*;
    use ironpet_shell_core::call_apps::output_streams;
    use ironpet_shell_core::linux_capture::{read_streams, Capture, Source as LinuxSource, Tools};

    struct Running(Capture);

    impl Source for Running {
        fn stop(self: Box<Self>) {
            self.0.stop();
        }
    }

    pub fn start(them: Them, sink: Arc<Mutex<dyn TrackSink>>) -> Result<impl Source, String> {
        let tools = Tools::default();
        let streams = read_streams(&tools);
        let source = match them {
            Them::AllSystemAudio => LinuxSource::AllSystemAudio { pipewire: streams.is_ok() },
            Them::App(app) => {
                let streams = streams.map_err(|_| format!("Recording {} on its own needs PipeWire, and this computer does not run it.", app.name))?;
                let serials: Vec<u64> = output_streams(&streams, app).iter().filter(|s| s.running).map(|s| s.serial).collect();
                if serials.is_empty() {
                    return Err(format!("{} is not playing any sound, so there is nothing to record from it.", app.name));
                }
                LinuxSource::App { serials }
            }
        };
        Capture::start(&tools, &source, TrackKind::Them, sink).map(Running).map_err(|e| format!("The recording tool did not start: {e}"))
    }
}
