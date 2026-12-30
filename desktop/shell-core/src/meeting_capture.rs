//! The capture plumbing of a meeting on Windows and Linux: what a device callback does with its samples, and how a recording starts and
//! stops its sources as one. The devices are behind `Source`, so a test records a fake one. The microphone and the Windows loopback are
//! in the app; the Linux tools are `linux_capture`.

use std::sync::{Arc, Mutex};

use crate::capture_audio::{level, Resampler, TrackClock, TrackKind, TrackSink};

/// Receives the samples of one device and writes them to the sink as one track, at 16 kHz mono. A device callback owns one.
pub struct Feeder {
    track: TrackKind,
    resampler: Resampler,
    sink: Arc<Mutex<dyn TrackSink>>,
    meter: Arc<Mutex<f32>>,
    clock: TrackClock,
}

impl Feeder {
    pub fn new(track: TrackKind, rate: u32, channels: u16, sink: Arc<Mutex<dyn TrackSink>>, meter: Arc<Mutex<f32>>) -> Self {
        Feeder { track, resampler: Resampler::new(rate, channels), sink, meter, clock: TrackClock::new() }
    }

    pub fn feed_f32(&mut self, interleaved: &[f32]) {
        let out = self.resampler.push_f32(interleaved);
        self.send(out);
    }

    pub fn feed_i16(&mut self, interleaved: &[i16]) {
        let out = self.resampler.push_i16(interleaved);
        self.send(out);
    }

    /// Writes silence when the device has delivered less than the clock says, so the track stays as long as the meeting. A device that
    /// delivers nothing while its app is silent (loopback capture) needs this. Call it about every 100 ms with the seconds since the
    /// track began.
    pub fn keep_pace(&mut self, elapsed_secs: f64) {
        let gap = self.clock.silence_needed(elapsed_secs);
        if gap > 0 {
            self.sink.lock().unwrap().write(self.track, &vec![0i16; gap]);
        }
    }

    fn send(&mut self, out: Vec<i16>) {
        if out.is_empty() {
            return;
        }
        self.clock.wrote(out.len());
        *self.meter.lock().unwrap() = level(&out);
        self.sink.lock().unwrap().write(self.track, &out);
    }
}

/// A running device or process that feeds a track. Stopping it ends its callbacks, so no sample arrives after `stop` returns.
pub trait Source: Send {
    fn stop(self: Box<Self>);
}

/// What a recording needs from the computer. The app implements it with cpal, WASAPI and the Linux tools; tests with fakes.
pub trait Sources {
    /// The microphone, as the `me` track, or as `room` for a recording of a room.
    fn microphone(&self, track: TrackKind, sink: Arc<Mutex<dyn TrackSink>>, meter: Arc<Mutex<f32>>) -> Result<Box<dyn Source>, String>;
    /// The `them` track: one app's audio, or all system audio.
    fn them(&self, sink: Arc<Mutex<dyn TrackSink>>) -> Result<Box<dyn Source>, String>;
}

/// What a recording records.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Plan {
    /// The microphone and the other side's audio: the `me` and `them` tracks.
    Call,
    /// The microphone alone: the `room` track.
    Room,
}

pub struct Session {
    sources: Vec<Box<dyn Source>>,
}

impl Session {
    /// Opens the devices of `plan`. When one fails, the ones already open are closed and the error comes back, so a failed start leaves no
    /// device open and no track written.
    pub fn start(plan: Plan, sources: &dyn Sources, sink: Arc<Mutex<dyn TrackSink>>, meter: Arc<Mutex<f32>>) -> Result<Session, String> {
        let mut open: Vec<Box<dyn Source>> = Vec::new();
        let mic_track = if plan == Plan::Room { TrackKind::Room } else { TrackKind::Me };
        open.push(sources.microphone(mic_track, sink.clone(), meter)?);
        if plan == Plan::Call {
            match sources.them(sink) {
                Ok(them) => open.push(them),
                Err(e) => {
                    open.into_iter().for_each(|s| s.stop());
                    return Err(e);
                }
            }
        }
        Ok(Session { sources: open })
    }

    pub fn stop(self) {
        self.sources.into_iter().for_each(|s| s.stop());
    }
}
