//! A meeting recorded on this computer for a server on another computer. `ironpet_shell_core::meeting_recorder` holds the logic (the
//! decision, the 30 second chunks, the spool and the outbox). This file opens the devices (the microphone through cpal, the chosen app
//! through a Core Audio process tap on macOS), runs the capture thread while a recording lasts, and runs the sender thread.
//!
//! Battery: the microphone and the tap are open only between `start` and `stop`. The sender thread sleeps until a chunk is written, the
//! app starts with chunks left from last time, or the backoff of a failed try ends. Nothing polls while the app is idle.
//! Privacy: the audio goes through `UploadHost for Client`, the paired and pinned connection, and nowhere else.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{channel, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

use ironpet_shell_core::client::Client;
use ironpet_shell_core::meeting_live::LocalRecording;
use ironpet_shell_core::meeting_recorder::{self as rec, Outbox, OutboxStatus, Pump, Recorder, Spool, Track};

use crate::voice_io::MicEvent;

/// The folder of recordings that are not sent yet.
fn spool() -> Option<Spool> {
    let path = ironpet_shell_core::pairing::PairingStore::default_path()?;
    Some(Spool::new(path.parent()?.join("meeting-spool")))
}

// ---------------------------------------------------------------- sender

struct Wake {
    client: Arc<Client>,
    key: String,
}

static SENDER: OnceLock<Sender<Wake>> = OnceLock::new();
static OUTBOX_TEXT: Mutex<Option<OutboxStatus>> = Mutex::new(None);

/// Wakes the sender: something may be waiting for `client`.
fn wake(client: Arc<Client>, key: String) {
    let Some(spool) = spool() else { return };
    let sender = SENDER.get_or_init(|| {
        let (tx, rx) = channel::<Wake>();
        std::thread::Builder::new().name("meeting-sender".into()).spawn(move || run_sender(spool, rx)).ok();
        tx
    });
    let _ = sender.send(Wake { client, key });
}

fn run_sender(spool: Spool, rx: Receiver<Wake>) {
    let mut current: Option<Wake> = None;
    let mut outbox: Option<Outbox> = None;
    let mut wait: Option<Duration> = None;
    loop {
        let message = match wait.take() {
            None => match rx.recv() {
                Ok(m) => Some(m),
                Err(_) => return,
            },
            Some(after) => match rx.recv_timeout(after) {
                Ok(m) => Some(m),
                Err(RecvTimeoutError::Timeout) => None,
                Err(RecvTimeoutError::Disconnected) => return,
            },
        };
        if let Some(m) = message {
            if current.as_ref().is_none_or(|c| c.key != m.key) {
                outbox = Some(Outbox::new(spool.clone(), &m.key));
            }
            current = Some(m);
        }
        // Wakes that came while this thread was busy add nothing: one pump sends everything on disk.
        while let Ok(m) = rx.try_recv() {
            if current.as_ref().is_none_or(|c| c.key != m.key) {
                outbox = Some(Outbox::new(spool.clone(), &m.key));
            }
            current = Some(m);
        }
        let (Some(c), Some(o)) = (&current, outbox.as_mut()) else { continue };
        let outcome = o.pump(c.client.as_ref());
        if let Ok(mut status) = OUTBOX_TEXT.lock() {
            *status = Some(o.status());
        }
        if let Pump::RetryAfter(after) = outcome {
            wait = Some(after);
        }
    }
}

/// At the start of the app (and after a new pairing): closes the recordings the last run left open and sends what is waiting. Does
/// nothing, and wakes nothing, when the spool is empty.
pub fn resume(client: Arc<Client>, key: String) {
    static ONCE: OnceLock<()> = OnceLock::new();
    let Some(spool) = spool() else { return };
    if ONCE.set(()).is_ok() && !recording() {
        spool.resume();
    }
    if !spool.list().is_empty() {
        wake(client, key);
    }
}

/// `resume` once for the client the app starts with, which needs its pairing key. Does nothing without one.
pub fn resume_once(client: &Arc<Client>) {
    static DONE: AtomicBool = AtomicBool::new(false);
    if DONE.load(Ordering::SeqCst) {
        return;
    }
    let Some(key) = ironpet_shell_core::device_tools::service::global().pairing_key() else { return };
    DONE.store(true, Ordering::SeqCst);
    resume(client.clone(), key);
}

/// What Settings, Meetings says about recordings that wait on this computer, for `server_name`.
pub fn waiting_text(server_name: &str) -> Option<String> {
    OUTBOX_TEXT.lock().ok()?.as_ref()?.text(server_name)
}

// ---------------------------------------------------------------- the recording

struct Shared {
    seconds: f64,
    levels: Vec<f32>,
    #[cfg_attr(not(feature = "e2e-hooks"), allow(dead_code))]
    notice: Option<String>,
    /// The capture thread ended by itself (a device failed or the disk refused a chunk).
    ended: bool,
}

struct Active {
    stop: Arc<AtomicBool>,
    shared: Arc<Mutex<Shared>>,
    title: String,
    server_name: String,
    thread: Option<std::thread::JoinHandle<()>>,
    client: Arc<Client>,
    key: String,
}

static ACTIVE: Mutex<Option<Active>> = Mutex::new(None);

/// A recording runs on this computer.
pub fn recording() -> bool {
    ACTIVE.lock().map(|a| a.as_ref().is_some_and(|active| !ended(active))).unwrap_or(false)
}

fn ended(active: &Active) -> bool {
    active.shared.lock().map(|s| s.ended).unwrap_or(true)
}

/// The pill's state while this computer records.
pub fn status() -> Option<LocalRecording> {
    let guard = ACTIVE.lock().ok()?;
    let active = guard.as_ref()?;
    let shared = active.shared.lock().ok()?;
    if shared.ended {
        return None;
    }
    Some(LocalRecording { title: active.title.clone(), seconds: shared.seconds, levels: shared.levels.clone(), server_name: active.server_name.clone() })
}

/// A reason the last recording ended by itself (a device stopped), until the next start. Read by the e2e dump.
#[cfg(feature = "e2e-hooks")]
pub fn notice() -> Option<String> {
    let guard = ACTIVE.lock().ok()?;
    let shared = guard.as_ref()?.shared.lock().ok()?;
    shared.notice.clone()
}

/// What the capture thread reads: 16 kHz mono samples of the microphone and, with an app, of that app.
pub(crate) struct Sources {
    pub(crate) mic: Receiver<MicEvent>,
    pub(crate) them: Option<Receiver<MicEvent>>,
    /// Keeps the devices open until the thread ends.
    pub(crate) _guards: Vec<Box<dyn std::any::Any + Send>>,
}

fn open_sources(app: &Option<String>, all_audio: bool) -> Result<Sources, String> {
    #[cfg(feature = "e2e-hooks")]
    if let Some(dir) = std::env::var_os("IRONPET_E2E_AUDIO").map(std::path::PathBuf::from) {
        return crate::e2e_audio::open(&dir, app.is_some() || all_audio);
    }
    #[cfg(target_os = "macos")]
    {
        let mic = crate::voice_io::Mic::start()?;
        let mut guards: Vec<Box<dyn std::any::Any + Send>> = Vec::new();
        let mut them = None;
        if let Some(bundle) = app {
            let (tap, rx) = crate::meeting_tap::Tap::start(crate::meeting_tap::Source::App(bundle.clone()))?;
            guards.push(Box::new(tap));
            them = Some(rx);
        } else if all_audio {
            let (tap, rx) = crate::meeting_tap::Tap::start(crate::meeting_tap::Source::AllSystemAudio)?;
            guards.push(Box::new(tap));
            them = Some(rx);
        }
        let events = split_mic(mic, &mut guards);
        Ok(Sources { mic: events, them, _guards: guards })
    }
    #[cfg(not(target_os = "macos"))]
    {
        desktop_sources(app, all_audio)
    }
}

/// Windows and Linux: the microphone through cpal, and the app's audio through process loopback (Windows) or `pw-record` (Linux). Every
/// device writes into one sink, which hands the samples to the capture thread on the two channels it already reads.
#[cfg(not(target_os = "macos"))]
fn desktop_sources(app: &Option<String>, all_audio: bool) -> Result<Sources, String> {
    use ironpet_shell_core::call_apps::app_by_id;
    use ironpet_shell_core::capture_audio::{TrackKind, TrackSink};
    use ironpet_shell_core::meeting_capture::{Plan, Session};

    use crate::meeting_devices::{Devices, Them};

    struct ChannelSink {
        mic: Sender<MicEvent>,
        them: Sender<MicEvent>,
    }
    impl TrackSink for ChannelSink {
        fn write(&mut self, track: TrackKind, samples: &[i16]) {
            let target = if track == TrackKind::Them { &self.them } else { &self.mic };
            let _ = target.send(MicEvent::Samples(samples.to_vec()));
        }
    }
    /// Stops the devices when the capture thread drops its sources.
    struct Open(Option<Session>);
    impl Drop for Open {
        fn drop(&mut self) {
            if let Some(session) = self.0.take() {
                session.stop();
            }
        }
    }

    let (mic_tx, mic) = channel();
    let (them_tx, them_rx) = channel();
    let sink: std::sync::Arc<Mutex<dyn TrackSink>> = std::sync::Arc::new(Mutex::new(ChannelSink { mic: mic_tx, them: them_tx }));
    let meter = std::sync::Arc::new(Mutex::new(0.0f32));
    let call = app.is_some() || all_audio;
    let them = match app.as_deref().and_then(app_by_id) {
        Some(app) => Them::App(app),
        None => Them::AllSystemAudio,
    };
    let session = Session::start(if call { Plan::Call } else { Plan::Room }, &Devices { them }, sink, meter)?;
    Ok(Sources { mic, them: call.then_some(them_rx), _guards: vec![Box::new(Open(Some(session)))] })
}

/// Moves the receiver out of the microphone and keeps the microphone itself (the open device) in `guards`.
#[cfg(target_os = "macos")]
fn split_mic(mut mic: crate::voice_io::Mic, guards: &mut Vec<Box<dyn std::any::Any + Send>>) -> Receiver<MicEvent> {
    let (_tx, placeholder) = channel();
    let events = std::mem::replace(&mut mic.events, placeholder);
    guards.push(Box::new(SendMic(mic)));
    events
}

/// A cpal stream is not `Send`, but this one is only dropped, on the thread that ends the recording, and never used from two threads.
#[cfg(target_os = "macos")]
struct SendMic(#[allow(dead_code)] crate::voice_io::Mic);
#[cfg(target_os = "macos")]
// SAFETY: see above. The stream is created and dropped around the capture thread and is not touched in between.
unsafe impl Send for SendMic {}

/// What `start` was asked for. `app` is `Some("room")` for the microphone alone, None to pick the app that plays a call.
#[derive(Clone)]
pub struct Start {
    pub client: Arc<Client>,
    pub key: String,
    pub server_name: String,
    pub app: Option<String>,
    /// The running apps, by bundle id on a Mac and by `call_apps` id on Windows and Linux, for the choice when `app` is None (empty when
    /// the platform cannot list them).
    pub running: Vec<String>,
    /// What the person picked after `StartError::Choose` said the app's own audio cannot be recorded. None on the first try.
    pub choice: Option<ironpet_shell_core::capture_plan::Source>,
}

/// Why a recording did not start.
#[cfg_attr(target_os = "macos", allow(dead_code))]
#[derive(Debug, Clone, PartialEq)]
pub enum StartError {
    Message(String),
    /// The chosen app's audio cannot be recorded on this computer (S8). Nothing started. The person picks one of `offers`, and Start runs
    /// again with it as `choice`.
    Choose { line: String, offers: Vec<ironpet_shell_core::capture_plan::Source> },
}

impl std::fmt::Display for StartError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            StartError::Message(text) => f.write_str(text),
            StartError::Choose { line, .. } => f.write_str(line),
        }
    }
}

impl From<String> for StartError {
    fn from(text: String) -> Self {
        StartError::Message(text)
    }
}

impl From<&str> for StartError {
    fn from(text: &str) -> Self {
        StartError::Message(text.to_string())
    }
}

/// What a recording records, decided from the request.
struct Target {
    room: bool,
    /// The app to record: a bundle id on a Mac, a `call_apps` id elsewhere.
    app: Option<String>,
    all_audio: bool,
    title: String,
    tracks: Vec<Track>,
}

#[cfg(target_os = "macos")]
fn target(app: Option<String>, running: &[String], _choice: Option<ironpet_shell_core::capture_plan::Source>) -> Result<Target, StartError> {
    let room = app.as_deref() == Some(ironpet_shell_core::meeting_live::ROOM_APP);
    let bundle = if room { None } else { app.or_else(|| rec::choose_app(running)) };
    let all_audio = !room && bundle.is_none();
    let (title, tracks) = if room {
        (rec::ROOM_NAME.to_string(), vec![Track::Room])
    } else {
        (bundle.as_deref().map(rec::app_name).unwrap_or_else(|| rec::ALL_AUDIO_NAME.to_string()), vec![Track::Me, Track::Them])
    };
    Ok(Target { room, app: bundle, all_audio, title, tracks })
}

/// Windows and Linux. When the app's own audio cannot be recorded, nothing starts: the answer is `Choose`, and the person picks All system
/// audio or Microphone only. A recording never starts in another mode by itself.
#[cfg(not(target_os = "macos"))]
fn target(app: Option<String>, running: &[String], choice: Option<ironpet_shell_core::capture_plan::Source>) -> Result<Target, StartError> {
    use ironpet_shell_core::call_apps::{app_by_id, preselect, Preselected, CallApp};
    use ironpet_shell_core::capture_plan::{decide, Source};

    let room_target = || Target { room: true, app: None, all_audio: false, title: rec::ROOM_NAME.to_string(), tracks: vec![Track::Room] };
    let all_target = || Target { room: false, app: None, all_audio: true, title: rec::ALL_AUDIO_NAME.to_string(), tracks: vec![Track::Me, Track::Them] };
    if app.as_deref() == Some(ironpet_shell_core::meeting_live::ROOM_APP) {
        return Ok(room_target());
    }
    match choice {
        Some(Source::Microphone) => return Ok(room_target()),
        Some(Source::AllSystemAudio) => return Ok(all_target()),
        _ => {}
    }
    let chosen: Option<&'static CallApp> = match app.as_deref() {
        Some(id) => app_by_id(id),
        None => {
            let apps: Vec<&'static CallApp> = running.iter().filter_map(|id| app_by_id(id)).collect();
            match preselect(&apps, "") {
                Preselected::App(app) => Some(app),
                Preselected::Room => return Ok(room_target()),
                Preselected::AllSystemAudio => None,
            }
        }
    };
    let Some(chosen) = chosen else { return Ok(all_target()) };
    let decision = decide(&crate::capture_facts::read(Some(chosen)), chosen.name);
    if !decision.app_ok {
        return Err(StartError::Choose { line: decision.line.unwrap_or_default(), offers: decision.offers });
    }
    Ok(Target { room: false, app: Some(chosen.id.to_string()), all_audio: false, title: chosen.name.to_string(), tracks: vec![Track::Me, Track::Them] })
}

/// Starts recording on this computer. The audio goes to the server of `client`.
pub fn start(request: Start) -> Result<(), StartError> {
    let Start { client, key, server_name, app, running, choice } = request;
    if recording() {
        return Err("A recording is already running on this computer.".into());
    }
    let spool = spool().ok_or("Cannot find the folder for recordings.")?;
    // `room`: the microphone alone. Otherwise the named app, or the first call app that runs, or all system audio.
    let Target { room, app: bundle, all_audio, title, tracks } = target(app, &running, choice)?;
    // Opening the devices can wait for a permission prompt, so the lock on the active recording is taken after it.
    let sources = open_sources(&bundle, all_audio)?;
    // The call window of Teams and of Meet is read once a second while the recording runs, for the names of the speakers.
    #[cfg(not(target_os = "macos"))]
    let reader = bundle.as_deref().and_then(ironpet_shell_core::call_apps::app_by_id).and_then(crate::call_reader::Reader::start);
    #[cfg(target_os = "macos")]
    let reader: Option<()> = None;
    let mut guard = ACTIVE.lock().map_err(|_| "The recorder is busy.".to_string())?;
    if let Some(old) = guard.take_if(|active| ended(active)) {
        // The last recording ended by itself. Its thread has finished or is about to.
        if let Some(thread) = old.thread {
            let _ = thread.join();
        }
    }
    if guard.is_some() {
        return Err("A recording is already running on this computer.".into());
    }
    let id = rec::new_id();
    let started_at = now_epoch();
    let recorder = Recorder::start(spool, &id, started_at, (!room).then_some(title.as_str()), &tracks, &key)
        .map_err(|e| format!("Cannot keep the recording on this computer: {e}"))?;
    let stop = Arc::new(AtomicBool::new(false));
    let shared = Arc::new(Mutex::new(Shared { seconds: 0.0, levels: Vec::new(), notice: None, ended: false }));
    let thread = {
        let (stop, shared, client, key) = (stop.clone(), shared.clone(), client.clone(), key.clone());
        std::thread::Builder::new()
            .name("meeting-capture".into())
            .spawn(move || capture(recorder, sources, room, stop, shared, client, key, reader))
            .map_err(|e| e.to_string())?
    };
    // A recording on this computer turns desktop mode off, as the server does for its own recorder.
    let announce = client.clone();
    std::thread::spawn(move || rec::turn_desktop_mode_off(&announce));
    *guard = Some(Active { stop, shared, title, server_name, thread: Some(thread), client, key });
    Ok(())
}

/// Ends the recording on this computer. It writes the last chunks, then the sender completes the recording on the server.
pub fn stop() {
    let active = ACTIVE.lock().ok().and_then(|mut a| a.take());
    let Some(mut active) = active else { return };
    active.stop.store(true, Ordering::SeqCst);
    if let Some(thread) = active.thread.take() {
        let _ = thread.join();
    }
    wake(active.client, active.key);
}

#[cfg(not(target_os = "macos"))]
type CallReader = crate::call_reader::Reader;
#[cfg(target_os = "macos")]
type CallReader = ();

#[allow(clippy::too_many_arguments)]
fn capture(mut recorder: Recorder, sources: Sources, room: bool, stop: Arc<AtomicBool>, shared: Arc<Mutex<Shared>>, client: Arc<Client>, key: String, reader: Option<CallReader>) {
    let mic_track = if room { Track::Room } else { Track::Me };
    let mut failed: Option<String> = None;
    let mut disk_failed = false;
    while !stop.load(Ordering::SeqCst) {
        let mut written = 0;
        match sources.mic.recv_timeout(Duration::from_millis(100)) {
            Ok(MicEvent::Samples(samples)) => match recorder.push(mic_track, &samples) {
                Ok(n) => written += n,
                Err(e) => {
                    failed = Some(format!("Cannot keep the recording on this computer: {e}"));
                    break;
                }
            },
            Ok(MicEvent::Failed(why)) => {
                failed = Some(why);
                break;
            }
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => {
                // The test source ends with its file. A real microphone does not hang up.
                std::thread::sleep(Duration::from_millis(100));
            }
        }
        while let Ok(event) = sources.mic.try_recv() {
            if let MicEvent::Samples(samples) = event {
                match recorder.push(mic_track, &samples) {
                    Ok(n) => written += n,
                    Err(e) => {
                        failed = Some(format!("Cannot keep the recording on this computer: {e}"));
                        disk_failed = true;
                    }
                }
            }
        }
        if let Some(them) = &sources.them {
            while let Ok(event) = them.try_recv() {
                match event {
                    MicEvent::Samples(samples) => match recorder.push(Track::Them, &samples) {
                        Ok(n) => written += n,
                        Err(e) => {
                        failed = Some(format!("Cannot keep the recording on this computer: {e}"));
                        disk_failed = true;
                    }
                    },
                    MicEvent::Failed(why) => failed = Some(why),
                }
            }
        }
        if let Ok(mut s) = shared.lock() {
            s.seconds = recorder.seconds();
            s.levels = recorder.levels().into_iter().map(|(_, level)| level).collect();
            s.notice = failed.clone();
        }
        if written > 0 {
            wake(client.clone(), key.clone());
        }
        if disk_failed {
            break;
        }
    }
    drop(sources);
    #[cfg(not(target_os = "macos"))]
    if let Some(reader) = reader {
        recorder.set_timeline(reader.finish().to_wire());
    }
    #[cfg(target_os = "macos")]
    let _ = reader;
    let _ = recorder.finish();
    if let Ok(mut s) = shared.lock() {
        if failed.is_some() {
            s.notice = failed;
        }
        s.ended = true;
    }
    wake(client, key);
}

fn now_epoch() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

/// The running apps by bundle id, for `Start::running`. Empty where the platform cannot say.
pub fn running_apps() -> Vec<String> {
    #[cfg(target_os = "macos")]
    {
        crate::meeting_tap::processes().into_iter().map(|p| p.bundle_id).collect()
    }
    #[cfg(not(target_os = "macos"))]
    {
        // The call apps that hold the microphone, then the ones that play sound. Their ids are the keys of `call_apps::APPS`.
        #[cfg_attr(not(target_os = "linux"), allow(unused_mut))]
        let mut ids: Vec<String> = crate::call_watch::mic_holders_now(std::process::id(), &[]).iter().map(|a| a.id.to_string()).collect();
        #[cfg(target_os = "linux")]
        if let Ok(streams) = ironpet_shell_core::linux_capture::read_streams(&ironpet_shell_core::linux_capture::Tools::default()) {
            for app in ironpet_shell_core::call_apps::apps_with_streams(&streams) {
                if !ids.iter().any(|i| i == app.id) {
                    ids.push(app.id.to_string());
                }
            }
        }
        ids
    }
}

/// Ends the recording when the app quits, so its last chunks are written and the sender can complete it at the next start.
pub fn quit() {
    stop();
}
