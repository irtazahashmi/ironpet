//! The capture plumbing with fake devices (S1, S4): a call writes `me` and `them`, a room writes `room`, a failed start leaves nothing
//! open, and the tracks from a fake source go through the resampler to 16 kHz mono.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use ironpet_shell_core::capture_audio::{TrackKind, TrackSink, TRACK_RATE};
use ironpet_shell_core::meeting_capture::{Feeder, Plan, Session, Source, Sources};

#[derive(Default)]
struct Collect {
    tracks: Vec<(TrackKind, Vec<i16>)>,
}

impl TrackSink for Collect {
    fn write(&mut self, track: TrackKind, samples: &[i16]) {
        self.tracks.push((track, samples.to_vec()));
    }
}

impl Collect {
    fn of(&self, track: TrackKind) -> Vec<i16> {
        self.tracks.iter().filter(|(t, _)| *t == track).flat_map(|(_, s)| s.iter().copied()).collect()
    }
}

struct Fake {
    open: Arc<AtomicUsize>,
    fail_them: bool,
}

struct Open(Arc<AtomicUsize>);

impl Source for Open {
    fn stop(self: Box<Self>) {
        self.0.fetch_sub(1, Ordering::SeqCst);
    }
}

fn tone(rate: u32, hz: f32, seconds: f32) -> Vec<f32> {
    (0..(rate as f32 * seconds) as usize).map(|i| (2.0 * std::f32::consts::PI * hz * i as f32 / rate as f32).sin() * 0.4).collect()
}

impl Sources for Fake {
    fn microphone(&self, track: TrackKind, sink: Arc<Mutex<dyn TrackSink>>, meter: Arc<Mutex<f32>>) -> Result<Box<dyn Source>, String> {
        // A microphone at 44.1 kHz in stereo, one second.
        let mut feeder = Feeder::new(track, 44_100, 2, sink, meter);
        let mono = tone(44_100, 300.0, 1.0);
        feeder.feed_f32(&mono.iter().flat_map(|s| [*s, *s]).collect::<Vec<_>>());
        self.open.fetch_add(1, Ordering::SeqCst);
        Ok(Box::new(Open(self.open.clone())))
    }

    fn them(&self, sink: Arc<Mutex<dyn TrackSink>>) -> Result<Box<dyn Source>, String> {
        if self.fail_them {
            return Err("The app's audio cannot be recorded.".into());
        }
        let mut feeder = Feeder::new(TrackKind::Them, 48_000, 1, sink, Arc::new(Mutex::new(0.0)));
        feeder.feed_i16(&tone(48_000, 700.0, 1.0).iter().map(|s| (s * 32767.0) as i16).collect::<Vec<_>>());
        self.open.fetch_add(1, Ordering::SeqCst);
        Ok(Box::new(Open(self.open.clone())))
    }
}

fn fake(fail_them: bool) -> Fake {
    Fake { open: Arc::new(AtomicUsize::new(0)), fail_them }
}

fn zero_crossing_hz(samples: &[i16]) -> f32 {
    samples.windows(2).filter(|w| w[0] < 0 && w[1] >= 0).count() as f32 * TRACK_RATE as f32 / samples.len() as f32
}

#[test]
fn a_call_writes_the_me_and_them_tracks_at_sixteen_kilohertz() {
    let (devices, sink, meter) = (fake(false), Arc::new(Mutex::new(Collect::default())), Arc::new(Mutex::new(0.0)));
    let session = Session::start(Plan::Call, &devices, sink.clone(), meter.clone()).unwrap();
    assert_eq!(devices.open.load(Ordering::SeqCst), 2);
    session.stop();
    assert_eq!(devices.open.load(Ordering::SeqCst), 0, "stop closes every device");
    let got = sink.lock().unwrap();
    let (me, them) = (got.of(TrackKind::Me), got.of(TrackKind::Them));
    assert!((me.len() as i64 - 16_000).abs() < 100 && (them.len() as i64 - 16_000).abs() < 100);
    assert!((zero_crossing_hz(&me[500..]) - 300.0).abs() < 10.0);
    assert!((zero_crossing_hz(&them[500..]) - 700.0).abs() < 10.0);
    assert!(got.of(TrackKind::Room).is_empty());
    assert!(*meter.lock().unwrap() > 0.2, "the meter shows the microphone's level");
}

#[test]
fn a_room_writes_the_room_track_only() {
    let (devices, sink) = (fake(false), Arc::new(Mutex::new(Collect::default())));
    Session::start(Plan::Room, &devices, sink.clone(), Arc::new(Mutex::new(0.0))).unwrap().stop();
    let got = sink.lock().unwrap();
    assert!(!got.of(TrackKind::Room).is_empty());
    assert!(got.of(TrackKind::Me).is_empty() && got.of(TrackKind::Them).is_empty());
}

#[test]
fn a_failed_start_closes_what_it_opened_and_says_why() {
    let (devices, sink) = (fake(true), Arc::new(Mutex::new(Collect::default())));
    let error = Session::start(Plan::Call, &devices, sink, Arc::new(Mutex::new(0.0))).err().unwrap();
    assert_eq!(error, "The app's audio cannot be recorded.");
    assert_eq!(devices.open.load(Ordering::SeqCst), 0);
}

#[test]
fn a_device_that_goes_quiet_gets_silence_so_the_track_keeps_the_meetings_length() {
    let sink = Arc::new(Mutex::new(Collect::default()));
    let mut feeder = Feeder::new(TrackKind::Them, 48_000, 2, sink.clone(), Arc::new(Mutex::new(0.0)));
    let one_second: Vec<i16> = (0..96_000).map(|i| ((i as f32 * 0.05).sin() * 8000.0) as i16).collect();
    feeder.feed_i16(&one_second);
    feeder.keep_pace(1.2);
    assert!(sink.lock().unwrap().of(TrackKind::Them).len() < 17_000, "0.2 seconds late is jitter, not a gap");
    feeder.keep_pace(4.0);
    let got = sink.lock().unwrap().of(TrackKind::Them);
    assert!((got.len() as i64 - 64_000).abs() < 100, "{}", got.len());
    assert!(got[17_000..].iter().all(|s| *s == 0));
}
