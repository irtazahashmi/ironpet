//! A run against the real PipeWire of a Linux computer, not part of the normal test run: `IRONPET_RUNTIME_CHECK=1 cargo test --test
//! linux_runtime -- --ignored`. It needs a running PipeWire session (`XDG_RUNTIME_DIR` set), `pw-dump` and `pw-record`, and a program that
//! plays a WAV file under a call app's name: `IRONPET_CALL_APP_BIN` is a copy of `pw-play` named `zoom`, and `IRONPET_CALL_APP_WAV` is a
//! 16-bit WAV of a tone that lasts a few seconds. Both are made up. The microphone is not part of it: cpal opens it in the app.
//!
//! The run records the call app's stream with `pw-record`, cuts it into chunks in the spool, and sends the chunks and `complete` to a
//! fake host that keeps them, as the outbox of the app does.
#![cfg(target_os = "linux")]

use std::cell::{Cell, RefCell};
use std::collections::BTreeMap;
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use ironpet_shell_core::call_apps::{app_by_id, output_streams};
use ironpet_shell_core::capture_audio::{TrackKind, TrackSink};
use ironpet_shell_core::linux_capture::{read_streams, Capture, Source, Tools};
use ironpet_shell_core::meeting_recorder::{wav_samples, Outbox, Pump, Recorder, Spool, Track, UploadError, UploadHost};

struct RecordingSink(Recorder);

impl TrackSink for RecordingSink {
    fn write(&mut self, track: TrackKind, samples: &[i16]) {
        let track = match track {
            TrackKind::Me => Track::Me,
            TrackKind::Them => Track::Them,
            TrackKind::Room => Track::Room,
        };
        self.0.push(track, samples).unwrap();
    }
}

#[derive(Default)]
struct Host {
    /// The server does not answer.
    away: Cell<bool>,
    chunks: RefCell<BTreeMap<(Track, u32), Vec<i16>>>,
    completes: RefCell<Vec<(BTreeMap<String, u32>, Option<String>, Vec<(f64, String)>)>>,
}

impl UploadHost for Host {
    fn put_chunk(&self, _id: &str, track: Track, index: u32, wav: &[u8]) -> Result<(), UploadError> {
        if self.away.get() {
            return Err(UploadError::Offline("the server is stopped".into()));
        }
        self.chunks.borrow_mut().insert((track, index), wav_samples(wav).unwrap());
        Ok(())
    }
    fn complete(&self, _id: &str, counts: &BTreeMap<String, u32>, _started_at: i64, app: Option<&str>, timeline: &[(f64, String)]) -> Result<(), UploadError> {
        if self.away.get() {
            return Err(UploadError::Offline("the server is stopped".into()));
        }
        self.completes.borrow_mut().push((counts.clone(), app.map(str::to_string), timeline.to_vec()));
        Ok(())
    }
}

fn rms(samples: &[i16]) -> f64 {
    (samples.iter().map(|s| (*s as f64).powi(2)).sum::<f64>() / samples.len().max(1) as f64).sqrt()
}

/// Plays the stand-in call app, records its stream from PipeWire into the spool, and ends the recording. Returns the spool and the folder.
fn record_one_app() -> (Spool, tempfile::TempDir) {
    let player = std::env::var("IRONPET_CALL_APP_BIN").expect("IRONPET_CALL_APP_BIN");
    let wav = std::env::var("IRONPET_CALL_APP_WAV").expect("IRONPET_CALL_APP_WAV");
    let zoom = app_by_id("zoom").unwrap();
    let tools = Tools::default();

    let mut call = Command::new(&player).args(["-p", &wav]).stdout(Stdio::null()).stderr(Stdio::null()).spawn().expect("the stand-in call app starts");
    let deadline = Instant::now() + Duration::from_secs(10);
    let serials = loop {
        let streams = read_streams(&tools).expect("pw-dump answers");
        let found: Vec<u64> = output_streams(&streams, zoom).iter().filter(|s| s.running).map(|s| s.serial).collect();
        if !found.is_empty() {
            break found;
        }
        assert!(Instant::now() < deadline, "the call app has no running output stream");
        std::thread::sleep(Duration::from_millis(200));
    };

    let dir = tempfile::tempdir().unwrap();
    let spool = Spool::new(dir.path());
    let recorder = Recorder::start(spool.clone(), ID, 1_795_000_000, Some("Zoom"), &[Track::Me, Track::Them], "runtime").unwrap().with_chunk_samples(16_000);
    let sink = Arc::new(Mutex::new(RecordingSink(recorder)));
    let capture = Capture::start(&tools, &Source::App { serials }, TrackKind::Them, sink.clone() as Arc<Mutex<dyn TrackSink>>).expect("pw-record starts");
    let _ = call.wait();
    std::thread::sleep(Duration::from_millis(700));
    capture.stop();
    // The microphone is cpal's. Its track is as long as the recording, here a second of silence.
    sink.lock().unwrap().write(TrackKind::Me, &vec![0i16; 16_000]);
    let sink = Arc::try_unwrap(sink).ok().expect("the capture let go of the sink").into_inner().unwrap();
    sink.0.set_timeline(vec![(1.0, "Mira".to_string())]);
    sink.0.finish().unwrap();
    (spool, dir)
}

const ID: &str = "0F0E0D0C-0B0A-4908-8706-050403020100";

fn enabled() -> bool {
    if std::env::var_os("IRONPET_RUNTIME_CHECK").is_none() {
        eprintln!("skipped: IRONPET_RUNTIME_CHECK is not set");
        return false;
    }
    true
}

#[test]
#[ignore = "needs a PipeWire session and a stand-in call app"]
fn one_app_is_recorded_from_pipewire_into_chunks_that_are_sent_with_complete() {
    if !enabled() {
        return;
    }
    let (spool, _dir) = record_one_app();
    let host = Host::default();
    let mut outbox = Outbox::new(spool, "runtime");
    assert_eq!(outbox.pump(&host), Pump::Idle);
    let them: Vec<Vec<i16>> = host.chunks.borrow().iter().filter(|((t, _), _)| *t == Track::Them).map(|(_, v)| v.clone()).collect();
    assert!(them.len() >= 2, "the other side has {} chunks", them.len());
    let loudest = them.iter().map(|c| rms(c)).fold(0.0, f64::max);
    assert!(loudest > 500.0, "the tone is in the chunks, loudest rms {loudest}");
    let completes = host.completes.borrow();
    assert_eq!(completes.len(), 1);
    assert_eq!(completes[0].0["them"] as usize, them.len());
    assert_eq!(completes[0].1.as_deref(), Some("Zoom"));
    assert_eq!(completes[0].2, vec![(1.0, "Mira".to_string())]);
    println!("recorded {} chunks of the other side, loudest rms {loudest:.0}", them.len());
}

// S4: the server is away when the recording ends. Nothing is lost, and everything arrives when it is back.
#[test]
#[ignore = "needs a PipeWire session and a stand-in call app"]
fn a_server_that_is_away_gets_the_recording_when_it_returns() {
    if !enabled() {
        return;
    }
    let (spool, dir) = record_one_app();
    let on_disk = spool.pending(ID).len();
    assert!(on_disk >= 3, "the chunks wait on disk: {on_disk}");
    let host = Host::default();
    host.away.set(true);
    let mut outbox = Outbox::new(spool.clone(), "runtime");
    assert!(matches!(outbox.pump(&host), Pump::RetryAfter(_)), "the outbox backs off while the server is away");
    assert_eq!(spool.pending(ID).len(), on_disk, "no chunk was deleted");
    assert!(host.completes.borrow().is_empty());
    // The app is restarted meanwhile: a new spool over the same folder, a new outbox.
    let mut outbox = Outbox::new(Spool::new(dir.path()), "runtime");
    host.away.set(false);
    assert_eq!(outbox.pump(&host), Pump::Idle);
    assert_eq!(host.completes.borrow().len(), 1, "complete is sent once, after the last chunk");
    assert_eq!(host.chunks.borrow().len(), on_disk, "every chunk arrived once");
    assert!(Spool::new(dir.path()).list().is_empty(), "the folder is deleted after accepted");
    println!("{on_disk} chunks held back while the server was away, all sent after it returned");
}
