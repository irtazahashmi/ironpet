//! A meeting recorded on the computer that runs the desktop app, for a server on another computer. Three parts, none of which opens an
//! audio device or a socket, so each is tested with made-up audio and a fake host:
//!
//! - `route` decides who records: the server, this computer, nobody (the switch is off) or nobody (the server is too old).
//! - `Spool` and `Recorder` cut the audio of each track into 30 second WAV chunks (16 kHz, mono, 16-bit) and keep them on disk, one
//!   folder per recording with a small `state.json`. A chunk file stays until the server has answered 200 for it.
//! - `Outbox` sends the chunks in order, backs off while the server is away, then sends `complete` and deletes the folder after the
//!   server answered `accepted`. After a restart `Spool::resume` finds the folders again, so nothing is lost and nothing is sent twice
//!   that the server did not already hold (the server keeps a chunk it holds and answers 200 again).
//!
//! The device capture (microphone, the chosen app's audio) lives in the app crate. The audio leaves this computer only through
//! `UploadHost`, which the app implements with the paired, pinned client.

use std::collections::BTreeMap;
use std::io;
use std::path::{Path, PathBuf};
use std::time::Duration;

use serde::{Deserialize, Serialize};

pub const SAMPLE_RATE: u32 = 16_000;
/// Samples in one chunk: 30 seconds.
pub const CHUNK_SAMPLES: usize = SAMPLE_RATE as usize * 30;
/// The longest wait between two tries while the server is away.
pub const MAX_BACKOFF: Duration = Duration::from_secs(60);
/// The first file of a recording's folder.
const STATE_FILE: &str = "state.json";

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Track {
    /// This computer's microphone.
    Me,
    /// The chosen app's audio.
    Them,
    /// The microphone alone, a recording with no app.
    Room,
}

impl Track {
    /// The `track` query value and the `counts` key the server takes.
    pub fn name(self) -> &'static str {
        match self {
            Track::Me => "me",
            Track::Them => "them",
            Track::Room => "room",
        }
    }

    fn from_name(name: &str) -> Option<Track> {
        [Track::Me, Track::Them, Track::Room].into_iter().find(|t| t.name() == name)
    }
}

// ---------------------------------------------------------------- who records

/// What the app does when the user presses Start.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Route {
    /// The server records with its own recorder (`POST /v1/meetings/start`).
    ServerRecords,
    /// This computer records and sends the audio to the server.
    ThisComputerRecords,
    /// The server is elsewhere and the switch "Record meetings on this computer" is off.
    Off,
    /// The server is elsewhere and does not take tracks.
    ServerTooOld,
}

#[derive(Debug, Clone, Copy)]
pub struct RouteInputs {
    /// `Pairing::is_same_computer`.
    pub same_computer: bool,
    /// The server on this computer has its own recorder, which only the Mac's has. A Windows or Linux server never records itself: the
    /// desktop app records and sends the audio, as it does for a server on another computer.
    pub server_records_itself: bool,
    /// The switch of this pairing (`device-meetings.json`). A server on this computer needs no such switch: Settings, Meetings turns
    /// meetings on for it, and the Start buttons are not there while that is off.
    pub switch_on: bool,
    /// `GET /v1/meetings/state` was read, so `server_takes_tracks` means something.
    pub server_state_known: bool,
    /// The server's `client_recording` key. An older server does not send it.
    pub server_takes_tracks: bool,
}

pub fn route(i: RouteInputs) -> Route {
    if i.same_computer && i.server_records_itself {
        return Route::ServerRecords;
    }
    if !i.same_computer && !i.switch_on {
        return Route::Off;
    }
    if i.server_state_known && !i.server_takes_tracks {
        return Route::ServerTooOld;
    }
    Route::ThisComputerRecords
}

/// The line Start shows when `route` refuses, or none.
pub fn refusal(route: Route, server_name: &str) -> Option<String> {
    match route {
        Route::Off => Some("Recording on this computer is off.".to_string()),
        Route::ServerTooOld => Some(format!("The server on {server_name} is too old to take recordings from this computer. Update it.")),
        _ => None,
    }
}

/// What a press on Start leads to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Press {
    /// Nothing starts. The text is what Start says, and `Route::Off` also gets a button that opens the switch.
    Refuse(String),
    /// The one-time notice has not been confirmed yet.
    NeedsConsent,
    Start(Route),
}

/// The decision behind Start. The notice comes after a refusal (there is nothing to consent to when nothing records) and before any
/// start, on this computer or on the server.
pub fn press_start(route: Route, server_name: &str, consent_shown: bool) -> Press {
    if let Some(text) = refusal(route, server_name) {
        return Press::Refuse(text);
    }
    if !consent_shown {
        return Press::NeedsConsent;
    }
    Press::Start(route)
}

/// The file of the switch "Record meetings on this computer" in the app's config folder. It is a `SwitchStore` like the Permissions
/// switches, so a new pairing finds it off, and nothing the server sends can turn it on. It is not a tool group: the server calls no
/// tool here, this computer sends audio.
pub const SWITCH_FILE: &str = "device-meetings.json";

pub fn switch_store(config_dir: &Path) -> crate::device_tools::switch::SwitchStore {
    crate::device_tools::switch::SwitchStore::new(config_dir.join(SWITCH_FILE))
}

/// The label of the switch row and its footer.
pub const SWITCH_LABEL: &str = "Record meetings on this computer";
pub fn switch_footer(server_name: &str) -> String {
    format!("Recordings go to {server_name}. The microphone and the chosen app's audio are recorded here, only while a recording runs.")
}

/// What the pill and Settings, Meetings say while this computer records.
pub fn place_text(server_name: &str) -> String {
    format!("Recording on this computer, sent to {server_name}")
}

// ---------------------------------------------------------------- which app

/// Apps whose audio is the Them track, in the order they are preselected: the Mac's `AudioApps.meetingApps`, then its browsers.
const CALL_APPS: [(&str, &str); 15] = [
    ("us.zoom.xos", "Zoom"),
    ("com.microsoft.teams2", "Microsoft Teams"),
    ("com.microsoft.teams", "Microsoft Teams"),
    ("com.cisco.webexmeetingsapp", "Webex"),
    ("Cisco-Systems.Spark", "Webex"),
    ("com.webex.meetingmanager", "Webex"),
    ("com.tinyspeck.slackmacgap", "Slack"),
    ("com.apple.FaceTime", "FaceTime"),
    ("net.whatsapp.WhatsApp", "WhatsApp"),
    ("desktop.WhatsApp", "WhatsApp"),
    ("com.google.Chrome", "Google Chrome"),
    ("com.apple.Safari", "Safari"),
    ("company.thebrowser.Browser", "Arc"),
    ("org.mozilla.firefox", "Firefox"),
    ("com.microsoft.edgemac", "Microsoft Edge"),
];

/// What the transcript header calls an app: the name for a known bundle id, else the id itself.
pub fn app_name(bundle_id: &str) -> String {
    CALL_APPS.iter().find(|(id, _)| *id == bundle_id).map(|(_, name)| (*name).to_string()).unwrap_or_else(|| bundle_id.to_string())
}

/// The app to record when the person did not pick one: the first of the call apps, then the browsers, that is running (a helper process
/// `<id>.helper` counts for `<id>`). None means all system audio.
pub fn choose_app(running: &[String]) -> Option<String> {
    CALL_APPS
        .iter()
        .find(|(id, _)| running.iter().any(|r| r == id || r.starts_with(&format!("{id}."))))
        .map(|(id, _)| (*id).to_string())
}

/// The name All system audio carries in the transcript header.
pub const ALL_AUDIO_NAME: &str = "All system audio";
/// The name a room recording carries, as the Mac names it.
pub const ROOM_NAME: &str = "Room";

// ---------------------------------------------------------------- WAV

/// A 16 kHz mono 16-bit WAV file, the 44 byte header and the samples.
pub fn wav_bytes(samples: &[i16]) -> Vec<u8> {
    let data = samples.len() as u32 * 2;
    let mut out = Vec::with_capacity(44 + data as usize);
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&(36 + data).to_le_bytes());
    out.extend_from_slice(b"WAVEfmt ");
    out.extend_from_slice(&16u32.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&SAMPLE_RATE.to_le_bytes());
    out.extend_from_slice(&(SAMPLE_RATE * 2).to_le_bytes());
    out.extend_from_slice(&2u16.to_le_bytes());
    out.extend_from_slice(&16u16.to_le_bytes());
    out.extend_from_slice(b"data");
    out.extend_from_slice(&data.to_le_bytes());
    for s in samples {
        out.extend_from_slice(&s.to_le_bytes());
    }
    out
}

/// The samples of a WAV written by `wav_bytes`, or none for anything else.
pub fn wav_samples(bytes: &[u8]) -> Option<Vec<i16>> {
    if bytes.len() < 44 || &bytes[0..4] != b"RIFF" || &bytes[36..40] != b"data" {
        return None;
    }
    Some(bytes[44..].chunks_exact(2).map(|b| i16::from_le_bytes([b[0], b[1]])).collect())
}

// ---------------------------------------------------------------- spool

/// What `state.json` of a recording holds.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct RecordingState {
    /// A UUID: the server names the recording by it.
    pub id: String,
    /// Seconds since 1970 when the recording began.
    pub started_at: i64,
    /// The app whose audio is the Them track. None for a room recording.
    pub app: Option<String>,
    pub tracks: Vec<Track>,
    /// How many chunks each track has had cut, sent or not, by track name. This is the `counts` of `complete`.
    pub counts: BTreeMap<String, u32>,
    /// The recording ended: no more chunks will be cut, so `complete` may follow the last chunk.
    pub stopped: bool,
    /// The pairing the audio may go to (`switch::pairing_key`). A recording is never sent to another server.
    pub server: String,
    /// Why the server refused something for good. The folder stays until the user deals with it.
    pub failed: Option<String>,
    /// Who the call window showed as speaking, as `(seconds from the start, name)`. Names and times only. It goes with `complete`, so
    /// the server can name the voices of the Them track. Empty when the window was not read.
    #[serde(default)]
    pub speaker_timeline: Vec<(f64, String)>,
}

impl RecordingState {
    pub fn count(&self, track: Track) -> u32 {
        self.counts.get(track.name()).copied().unwrap_or(0)
    }
}

/// Every read-modify-write of a `state.json` holds this, because the capture thread (chunk counts) and the sender (`failed`) both
/// write it, and each `Spool` value is its own copy.
static STATE_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

fn state_guard() -> std::sync::MutexGuard<'static, ()> {
    STATE_LOCK.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

#[derive(Debug, Clone)]
pub struct Spool {
    root: PathBuf,
}

impl Spool {
    pub fn new(root: impl Into<PathBuf>) -> Self {
        Self { root: root.into() }
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    fn dir(&self, id: &str) -> PathBuf {
        self.root.join(id)
    }

    fn chunk_path(&self, id: &str, track: Track, index: u32) -> PathBuf {
        self.dir(id).join(format!("{}-{index:06}.wav", track.name()))
    }

    /// Starts a recording's folder. The id must be a UUID, because it names a folder here and on the server.
    pub fn create(&self, id: &str, started_at: i64, app: Option<&str>, tracks: &[Track], server: &str) -> io::Result<RecordingState> {
        if !is_uuid(id) {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "the recording id must be a UUID"));
        }
        std::fs::create_dir_all(self.dir(id))?;
        let state = RecordingState {
            id: id.to_string(),
            started_at,
            app: app.map(str::to_string),
            tracks: tracks.to_vec(),
            counts: BTreeMap::new(),
            stopped: false,
            server: server.to_string(),
            failed: None,
            speaker_timeline: Vec::new(),
        };
        self.save(&state)?;
        Ok(state)
    }

    pub fn load(&self, id: &str) -> Option<RecordingState> {
        let text = std::fs::read_to_string(self.dir(id).join(STATE_FILE)).ok()?;
        serde_json::from_str(&text).ok()
    }

    fn save(&self, state: &RecordingState) -> io::Result<()> {
        let text = serde_json::to_string_pretty(state).map_err(io::Error::other)?;
        write_atomic(&self.dir(&state.id).join(STATE_FILE), text.as_bytes())
    }

    /// Every recording in the folder, oldest first.
    pub fn list(&self) -> Vec<RecordingState> {
        let mut found: Vec<RecordingState> = std::fs::read_dir(&self.root)
            .into_iter()
            .flatten()
            .flatten()
            .filter_map(|entry| self.load(&entry.file_name().to_string_lossy()))
            .collect();
        found.sort_by(|a, b| (a.started_at, &a.id).cmp(&(b.started_at, &b.id)));
        found
    }

    /// Writes the next chunk of `track`. The file is complete before it has its name, and the count in `state.json` follows it, so a
    /// crash between the two leaves a chunk that `resume` counts.
    pub fn write_chunk(&self, id: &str, track: Track, samples: &[i16]) -> io::Result<u32> {
        let _guard = state_guard();
        let mut state = self.load(id).ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "no such recording"))?;
        let index = state.count(track);
        write_atomic(&self.chunk_path(id, track, index), &wav_bytes(samples))?;
        state.counts.insert(track.name().to_string(), index + 1);
        self.save(&state)?;
        Ok(index)
    }

    /// Marks the recording ended.
    pub fn stop(&self, id: &str) -> io::Result<()> {
        let _guard = state_guard();
        if let Some(mut state) = self.load(id) {
            if !state.stopped {
                state.stopped = true;
                self.save(&state)?;
            }
        }
        Ok(())
    }

    /// Keeps the speaker timeline of a recording, to go with `complete`. Call it before `stop`, so a recording that ended is never sent without it.
    pub fn set_timeline(&self, id: &str, timeline: Vec<(f64, String)>) -> io::Result<()> {
        let _guard = state_guard();
        if let Some(mut state) = self.load(id) {
            state.speaker_timeline = timeline;
            self.save(&state)?;
        }
        Ok(())
    }

    fn set_failed(&self, id: &str, reason: &str) {
        let _guard = state_guard();
        if let Some(mut state) = self.load(id) {
            state.failed = Some(reason.to_string());
            let _ = self.save(&state);
        }
    }

    /// The chunk files still on disk, by track then index.
    pub fn pending(&self, id: &str) -> Vec<(Track, u32, PathBuf)> {
        let mut found = Vec::new();
        for entry in std::fs::read_dir(self.dir(id)).into_iter().flatten().flatten() {
            let name = entry.file_name().to_string_lossy().to_string();
            let Some(stem) = name.strip_suffix(".wav") else { continue };
            let Some((track, index)) = stem.split_once('-') else { continue };
            if let (Some(track), Ok(index)) = (Track::from_name(track), index.parse::<u32>()) {
                found.push((track, index, entry.path()));
            }
        }
        found.sort();
        found
    }

    pub fn delete_chunk(&self, path: &Path) {
        let _ = std::fs::remove_file(path);
    }

    pub fn delete(&self, id: &str) {
        if is_uuid(id) {
            let _ = std::fs::remove_dir_all(self.dir(id));
        }
    }

    /// At the start of the app: every folder that is not finished is closed (the audio held in memory when the app stopped is gone),
    /// and its counts are read from the files, so a chunk written just before the stop is not forgotten. Returns the recordings.
    pub fn resume(&self) -> Vec<RecordingState> {
        for mut state in self.list() {
            let mut changed = !state.stopped;
            state.stopped = true;
            for (track, index, _) in self.pending(&state.id) {
                if index + 1 > state.count(track) {
                    state.counts.insert(track.name().to_string(), index + 1);
                    changed = true;
                }
            }
            if changed {
                let _ = self.save(&state);
            }
        }
        self.list()
    }
}

fn is_uuid(id: &str) -> bool {
    let parts: Vec<&str> = id.split('-').collect();
    parts.len() == 5
        && [8, 4, 4, 4, 12].iter().zip(&parts).all(|(n, p)| p.len() == *n)
        && id.chars().all(|c| c.is_ascii_hexdigit() || c == '-')
}

/// New random id in the UUID form the server takes. Not a security token: it names a folder.
pub fn new_id() -> String {
    use std::time::{SystemTime, UNIX_EPOCH};
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0);
    let mut seed = nanos ^ (std::process::id() as u128) << 64 ^ (std::ptr::addr_of!(nanos) as usize as u128);
    let mut bytes = [0u8; 16];
    for byte in &mut bytes {
        seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        *byte = (seed >> 33) as u8;
    }
    bytes[6] = bytes[6] & 0x0f | 0x40;
    bytes[8] = bytes[8] & 0x3f | 0x80;
    let hex: String = bytes.iter().map(|b| format!("{b:02X}")).collect();
    format!("{}-{}-{}-{}-{}", &hex[0..8], &hex[8..12], &hex[12..16], &hex[16..20], &hex[20..32])
}

fn write_atomic(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let temp = path.with_extension("part");
    std::fs::write(&temp, bytes)?;
    std::fs::rename(temp, path)
}

// ---------------------------------------------------------------- recorder

/// Cuts the audio pushed for each track into chunks and writes them to the spool.
pub struct Recorder {
    spool: Spool,
    id: String,
    buffers: BTreeMap<Track, Vec<i16>>,
    levels: BTreeMap<Track, f32>,
    chunk_samples: usize,
    recorded: usize,
}

impl Recorder {
    pub fn start(spool: Spool, id: &str, started_at: i64, app: Option<&str>, tracks: &[Track], server: &str) -> io::Result<Self> {
        spool.create(id, started_at, app, tracks, server)?;
        Ok(Self {
            spool,
            id: id.to_string(),
            buffers: tracks.iter().map(|t| (*t, Vec::new())).collect(),
            levels: BTreeMap::new(),
            chunk_samples: CHUNK_SAMPLES,
            recorded: 0,
        })
    }

    /// Tests cut shorter chunks.
    pub fn with_chunk_samples(mut self, samples: usize) -> Self {
        self.chunk_samples = samples.max(1);
        self
    }

    /// Keeps the speaker timeline for `complete`. Call it before `finish`.
    pub fn set_timeline(&self, timeline: Vec<(f64, String)>) {
        let _ = self.spool.set_timeline(&self.id, timeline);
    }

    pub fn id(&self) -> &str {
        &self.id
    }

    /// Adds audio of one track. Returns how many chunks it wrote.
    pub fn push(&mut self, track: Track, samples: &[i16]) -> io::Result<u32> {
        let Some(buffer) = self.buffers.get_mut(&track) else { return Ok(0) };
        buffer.extend_from_slice(samples);
        if !samples.is_empty() {
            let sum: f64 = samples.iter().map(|s| (*s as f64 / 32768.0).powi(2)).sum();
            self.levels.insert(track, ((sum / samples.len() as f64).sqrt() as f32 * 3.0).min(1.0));
        }
        if track == Track::Me || track == Track::Room {
            self.recorded += samples.len();
        }
        let mut written = 0;
        while buffer.len() >= self.chunk_samples {
            let rest = buffer.split_off(self.chunk_samples);
            let chunk = std::mem::replace(buffer, rest);
            self.spool.write_chunk(&self.id, track, &chunk)?;
            written += 1;
        }
        Ok(written)
    }

    /// Seconds recorded on the microphone track.
    pub fn seconds(&self) -> f64 {
        self.recorded as f64 / f64::from(SAMPLE_RATE)
    }

    /// The loudness of each track's last push, 0 to 1, in the order me, them, room.
    pub fn levels(&self) -> Vec<(Track, f32)> {
        self.buffers.keys().map(|t| (*t, self.levels.get(t).copied().unwrap_or(0.0))).collect()
    }

    /// Writes what is left of each track, gives a track that never had a chunk one second of silence (the server needs a chunk on
    /// every track it is told about), and marks the recording ended.
    pub fn finish(mut self) -> io::Result<()> {
        let tracks: Vec<Track> = self.buffers.keys().copied().collect();
        for track in tracks {
            let rest = std::mem::take(self.buffers.get_mut(&track).expect("listed above"));
            let state = self.spool.load(&self.id);
            let have = state.as_ref().map(|s| s.count(track)).unwrap_or(0);
            if !rest.is_empty() {
                self.spool.write_chunk(&self.id, track, &rest)?;
            } else if have == 0 {
                self.spool.write_chunk(&self.id, track, &vec![0i16; SAMPLE_RATE as usize])?;
            }
        }
        self.spool.stop(&self.id)
    }
}

/// The app calls this when a recording on this computer starts, as the server does for its own recorder: desktop mode turns off with
/// the meeting reason. An error is ignored, because a server that is not the desktop agent's host answers 403 and the mode is off then.
pub fn turn_desktop_mode_off(client: &crate::client::Client) {
    let _ = client.desktop_agent_mode(false, Some(crate::desktop_mode::OffReason::Meeting.tag()));
}

impl UploadHost for crate::client::Client {
    fn put_chunk(&self, id: &str, track: Track, index: u32, wav: &[u8]) -> Result<(), UploadError> {
        self.put_meeting_chunk(id, track.name(), index, wav).map_err(upload_error)
    }

    fn complete(&self, id: &str, counts: &BTreeMap<String, u32>, started_at: i64, app: Option<&str>, timeline: &[(f64, String)]) -> Result<(), UploadError> {
        self.complete_meeting_recording(id, counts, started_at, app, timeline).map_err(upload_error)
    }
}

/// A transport error, a 5xx, a 408, a 429, a 401 and a 403 are tried again. Another 4xx would be answered the same way again.
fn upload_error(error: crate::client::ClientError) -> UploadError {
    use crate::client::ClientError;
    match error {
        ClientError::Api { status, message, .. } if (400..500).contains(&status) && ![401, 403, 408, 429].contains(&status) => {
            UploadError::Rejected(format!("the server answered {status}: {message}"))
        }
        other => UploadError::Offline(format!("{other:?}")),
    }
}

// ---------------------------------------------------------------- outbox

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UploadError {
    /// No answer, or an answer that says try later (5xx, 408, 429, 401, 403). The audio stays and goes again.
    Offline(String),
    /// The server refused for good (a 4xx such as 400 or 409). Trying again would not change the answer.
    Rejected(String),
}

/// What the outbox sends to. The app implements it with the paired client.
pub trait UploadHost {
    /// `PUT /v1/meeting-recordings/:id/chunks/:index?track=`. Ok means the server answered 200.
    fn put_chunk(&self, id: &str, track: Track, index: u32, wav: &[u8]) -> Result<(), UploadError>;
    /// `POST /v1/meeting-recordings/:id/complete`. Ok means the server answered `accepted`.
    fn complete(&self, id: &str, counts: &BTreeMap<String, u32>, started_at: i64, app: Option<&str>, timeline: &[(f64, String)]) -> Result<(), UploadError>;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Pump {
    /// Nothing is waiting to be sent, so nothing needs to wake up until a chunk is written.
    Idle,
    /// The server is away: try again after this long.
    RetryAfter(Duration),
    /// Everything that could go was sent. Chunks of a recording that still runs come later.
    Sent,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct OutboxStatus {
    /// Chunk files on disk, sent or not yet.
    pub chunks: usize,
    /// Recordings in the spool, sent or not yet.
    pub recordings: usize,
    /// The reasons the server refused something.
    pub failed: Vec<String>,
}

impl OutboxStatus {
    /// What Settings, Meetings says while recordings wait on this computer, or none.
    pub fn text(&self, server_name: &str) -> Option<String> {
        if let Some(reason) = self.failed.first() {
            return Some(format!("A recording could not be sent to {server_name}. {reason}"));
        }
        match self.recordings {
            0 => None,
            1 => Some(format!("1 recording is waiting to be sent to {server_name}.")),
            n => Some(format!("{n} recordings are waiting to be sent to {server_name}.")),
        }
    }
}

pub struct Outbox {
    spool: Spool,
    server: String,
    attempts: u32,
}

impl Outbox {
    /// `server` is the pairing key. Recordings made for another pairing stay where they are.
    pub fn new(spool: Spool, server: &str) -> Self {
        Self { spool, server: server.to_string(), attempts: 0 }
    }

    pub fn spool(&self) -> &Spool {
        &self.spool
    }

    fn backoff(&mut self) -> Duration {
        self.attempts = (self.attempts + 1).min(10);
        Duration::from_secs(1u64 << self.attempts.min(6)).min(MAX_BACKOFF)
    }

    pub fn status(&self) -> OutboxStatus {
        let list = self.spool.list();
        OutboxStatus {
            chunks: list.iter().map(|s| self.spool.pending(&s.id).len()).sum(),
            recordings: list.len(),
            failed: list.iter().filter_map(|s| s.failed.clone()).collect(),
        }
    }

    /// Sends what is waiting, oldest recording first, each recording's chunks in order. A chunk file is deleted after the server
    /// answered 200 for it, and the folder after `complete` was accepted.
    pub fn pump(&mut self, host: &dyn UploadHost) -> Pump {
        for state in self.spool.list() {
            if state.server != self.server || state.failed.is_some() {
                continue;
            }
            for (track, index, path) in self.spool.pending(&state.id) {
                let Ok(bytes) = std::fs::read(&path) else { continue };
                match host.put_chunk(&state.id, track, index, &bytes) {
                    Ok(()) => {
                        self.spool.delete_chunk(&path);
                        self.attempts = 0;
                    }
                    Err(UploadError::Offline(_)) => return Pump::RetryAfter(self.backoff()),
                    Err(UploadError::Rejected(reason)) => {
                        self.spool.set_failed(&state.id, &reason);
                        break;
                    }
                }
            }
            let Some(state) = self.spool.load(&state.id) else { continue };
            if state.failed.is_some() {
                continue;
            }
            if !state.stopped {
                continue;
            }
            if !self.spool.pending(&state.id).is_empty() {
                continue;
            }
            match host.complete(&state.id, &state.counts, state.started_at, state.app.as_deref(), &state.speaker_timeline) {
                Ok(()) => {
                    self.spool.delete(&state.id);
                    self.attempts = 0;
                }
                Err(UploadError::Offline(_)) => return Pump::RetryAfter(self.backoff()),
                Err(UploadError::Rejected(reason)) => self.spool.set_failed(&state.id, &reason),
            }
        }
        if self.spool.list().iter().any(|s| s.server == self.server && s.failed.is_none()) {
            Pump::Sent
        } else {
            Pump::Idle
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;

    const ID: &str = "0F0E0D0C-0B0A-4908-8706-050403020100";
    const SERVER: &str = "pairing-a:dev:-";

    fn tone(len: usize, level: i16) -> Vec<i16> {
        (0..len).map(|i| if i / 20 % 2 == 0 { level } else { -level }).collect()
    }

    #[derive(Default)]
    struct Fake {
        /// The server's chunks by (id, track, index). Putting the same chunk twice keeps one, as the server does.
        held: RefCell<BTreeMap<(String, Track, u32), Vec<u8>>>,
        puts: RefCell<u32>,
        completes: RefCell<Vec<(String, BTreeMap<String, u32>, i64, Option<String>)>>,
        timelines: RefCell<Vec<Vec<(f64, String)>>>,
        /// Fail this many calls with Offline before answering.
        offline: RefCell<u32>,
        /// Fail this many `complete` calls with Offline.
        complete_offline: RefCell<u32>,
        reject_complete: RefCell<Option<String>>,
    }

    impl UploadHost for Fake {
        fn put_chunk(&self, id: &str, track: Track, index: u32, wav: &[u8]) -> Result<(), UploadError> {
            if *self.offline.borrow() > 0 {
                *self.offline.borrow_mut() -= 1;
                return Err(UploadError::Offline("connection refused".into()));
            }
            *self.puts.borrow_mut() += 1;
            self.held.borrow_mut().entry((id.to_string(), track, index)).or_insert_with(|| wav.to_vec());
            Ok(())
        }
        fn complete(&self, id: &str, counts: &BTreeMap<String, u32>, started_at: i64, app: Option<&str>, timeline: &[(f64, String)]) -> Result<(), UploadError> {
            self.timelines.borrow_mut().push(timeline.to_vec());
            if *self.offline.borrow() > 0 {
                *self.offline.borrow_mut() -= 1;
                return Err(UploadError::Offline("connection refused".into()));
            }
            if *self.complete_offline.borrow() > 0 {
                *self.complete_offline.borrow_mut() -= 1;
                return Err(UploadError::Offline("connection reset".into()));
            }
            if let Some(reason) = self.reject_complete.borrow().clone() {
                return Err(UploadError::Rejected(reason));
            }
            self.completes.borrow_mut().push((id.to_string(), counts.clone(), started_at, app.map(str::to_string)));
            Ok(())
        }
    }

    fn inputs() -> RouteInputs {
        RouteInputs { same_computer: false, server_records_itself: true, switch_on: true, server_state_known: true, server_takes_tracks: true }
    }

    // S4, S5
    #[test]
    fn the_route_follows_the_switch_the_computer_the_platform_and_the_server() {
        assert_eq!(route(inputs()), Route::ThisComputerRecords);
        assert_eq!(route(RouteInputs { switch_on: false, ..inputs() }), Route::Off, "off is the default");
        assert_eq!(route(RouteInputs { same_computer: true, ..inputs() }), Route::ServerRecords);
        assert_eq!(route(RouteInputs { same_computer: true, switch_on: false, ..inputs() }), Route::ServerRecords);
        assert_eq!(route(RouteInputs { same_computer: true, server_records_itself: false, switch_on: false, ..inputs() }), Route::ThisComputerRecords, "a Windows or Linux server on this computer is recorded for by the app, with no switch of its own");
        assert_eq!(route(RouteInputs { same_computer: true, server_records_itself: false, server_takes_tracks: false, ..inputs() }), Route::ServerTooOld);
        assert_eq!(route(RouteInputs { server_takes_tracks: false, ..inputs() }), Route::ServerTooOld);
        assert_eq!(route(RouteInputs { server_state_known: false, server_takes_tracks: false, ..inputs() }), Route::ThisComputerRecords);
        assert_eq!(route(RouteInputs { switch_on: false, server_takes_tracks: false, ..inputs() }), Route::Off, "the switch is asked first");
    }

    #[test]
    fn the_refusal_texts_name_the_server() {
        assert_eq!(refusal(Route::Off, "Studio").unwrap(), "Recording on this computer is off.");
        assert_eq!(
            refusal(Route::ServerTooOld, "Studio").unwrap(),
            "The server on Studio is too old to take recordings from this computer. Update it."
        );
        assert!(refusal(Route::ThisComputerRecords, "Studio").is_none());
        assert!(refusal(Route::ServerRecords, "Studio").is_none());
        assert_eq!(place_text("Studio"), "Recording on this computer, sent to Studio");
        assert!(switch_footer("Studio").starts_with("Recordings go to Studio."));
    }

    // S6
    #[test]
    fn the_first_recording_asks_for_the_notice_before_anything_starts() {
        assert_eq!(press_start(Route::ThisComputerRecords, "Studio", false), Press::NeedsConsent);
        assert_eq!(press_start(Route::ThisComputerRecords, "Studio", true), Press::Start(Route::ThisComputerRecords));
        assert_eq!(press_start(Route::ServerRecords, "Studio", false), Press::NeedsConsent);
        assert_eq!(press_start(Route::ServerRecords, "Studio", true), Press::Start(Route::ServerRecords));
        assert!(matches!(press_start(Route::Off, "Studio", false), Press::Refuse(_)), "no notice for a recording that does not happen");
        assert!(matches!(press_start(Route::ServerTooOld, "Studio", true), Press::Refuse(_)));
    }

    #[test]
    fn the_switch_is_off_by_default_and_after_pairing_with_another_server() {
        let dir = tempfile::tempdir().unwrap();
        let store = switch_store(dir.path());
        assert!(!store.is_on("pairing-a:dev:-"), "off until the person turns it on");
        store.set("pairing-a:dev:-", true).unwrap();
        assert!(store.is_on("pairing-a:dev:-"));
        assert!(!store.is_on("pairing-b:dev:-"), "another pairing finds it off");
        assert!(dir.path().join("device-meetings.json").exists());
    }

    #[test]
    fn the_app_is_the_first_running_call_app_then_a_browser_else_all_audio() {
        let running = |ids: &[&str]| ids.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert_eq!(choose_app(&running(&["com.google.Chrome", "us.zoom.xos", "com.apple.Music"])).as_deref(), Some("us.zoom.xos"));
        assert_eq!(choose_app(&running(&["com.apple.Music", "com.google.Chrome.helper"])).as_deref(), Some("com.google.Chrome"));
        assert_eq!(choose_app(&running(&["com.apple.Music"])), None);
        assert_eq!(choose_app(&[]), None);
        assert_eq!(app_name("us.zoom.xos"), "Zoom");
        assert_eq!(app_name("com.example.Call"), "com.example.Call");
    }

    #[test]
    fn a_wav_round_trips_and_has_the_header_the_server_checks() {
        let samples = tone(100, 8000);
        let wav = wav_bytes(&samples);
        assert_eq!(&wav[0..4], b"RIFF");
        assert_eq!(u32::from_le_bytes(wav[24..28].try_into().unwrap()), 16_000);
        assert_eq!(wav[22], 1);
        assert_eq!(wav[34], 16);
        assert_eq!(wav_samples(&wav).unwrap(), samples);
        assert!(wav_samples(b"nope").is_none());
    }

    #[test]
    fn new_ids_are_uuids_and_differ() {
        let (a, b) = (new_id(), new_id());
        assert!(is_uuid(&a), "{a}");
        assert_ne!(a, b);
    }

    // S1
    #[test]
    fn two_tracks_are_cut_into_chunks_and_finish_closes_the_recording() {
        let dir = tempfile::tempdir().unwrap();
        let spool = Spool::new(dir.path());
        let mut rec = Recorder::start(spool.clone(), ID, 1_795_000_000, Some("Zoom"), &[Track::Me, Track::Them], SERVER).unwrap().with_chunk_samples(1000);
        assert_eq!(rec.push(Track::Me, &tone(2500, 8000)).unwrap(), 2);
        assert_eq!(rec.push(Track::Them, &tone(500, 6000)).unwrap(), 0);
        assert!(rec.levels().iter().all(|(_, level)| *level >= 0.0));
        rec.finish().unwrap();
        let state = spool.load(ID).unwrap();
        assert!(state.stopped);
        assert_eq!((state.count(Track::Me), state.count(Track::Them)), (3, 1), "the rest of each track is written at the end");
        let files: Vec<String> = spool.pending(ID).iter().map(|(t, i, _)| format!("{}{i}", t.name())).collect();
        assert_eq!(files, ["me0", "me1", "me2", "them0"]);
        let last = std::fs::read(&spool.pending(ID)[2].2).unwrap();
        assert_eq!(wav_samples(&last).unwrap().len(), 500);
    }

    #[test]
    fn a_track_with_no_audio_still_gets_one_chunk_of_silence() {
        let dir = tempfile::tempdir().unwrap();
        let spool = Spool::new(dir.path());
        let mut rec = Recorder::start(spool.clone(), ID, 1, Some("Zoom"), &[Track::Me, Track::Them], SERVER).unwrap();
        rec.push(Track::Me, &tone(100, 8000)).unwrap();
        rec.finish().unwrap();
        let state = spool.load(ID).unwrap();
        assert_eq!((state.count(Track::Me), state.count(Track::Them)), (1, 1));
        let silent = wav_samples(&std::fs::read(&spool.pending(ID)[1].2).unwrap()).unwrap();
        assert_eq!(silent.len(), 16_000);
        assert!(silent.iter().all(|s| *s == 0));
    }

    #[test]
    fn a_room_recording_has_the_room_track_alone() {
        let dir = tempfile::tempdir().unwrap();
        let spool = Spool::new(dir.path());
        let mut rec = Recorder::start(spool.clone(), ID, 1, None, &[Track::Room], SERVER).unwrap().with_chunk_samples(100);
        rec.push(Track::Room, &tone(150, 5000)).unwrap();
        rec.push(Track::Them, &tone(150, 5000)).unwrap();
        rec.finish().unwrap();
        let state = spool.load(ID).unwrap();
        assert_eq!(state.counts.keys().collect::<Vec<_>>(), ["room"]);
        assert_eq!(state.count(Track::Room), 2);
    }

    // S1, S2: chunks go in order while the recording runs, and complete follows the last one
    #[test]
    fn the_outbox_sends_in_order_deletes_after_200_and_completes_once() {
        let dir = tempfile::tempdir().unwrap();
        let spool = Spool::new(dir.path());
        let host = Fake::default();
        let mut outbox = Outbox::new(spool.clone(), SERVER);
        let mut rec = Recorder::start(spool.clone(), ID, 1_795_000_000, Some("Zoom"), &[Track::Me, Track::Them], SERVER).unwrap().with_chunk_samples(1000);
        rec.push(Track::Me, &tone(2000, 8000)).unwrap();
        rec.push(Track::Them, &tone(1000, 6000)).unwrap();
        assert_eq!(outbox.pump(&host), Pump::Sent, "the recording still runs");
        assert_eq!(*host.puts.borrow(), 3);
        assert!(spool.pending(ID).is_empty(), "sent chunks are deleted");
        assert!(host.completes.borrow().is_empty(), "complete waits for the end");
        rec.push(Track::Me, &tone(300, 8000)).unwrap();
        rec.finish().unwrap();
        assert_eq!(outbox.pump(&host), Pump::Idle);
        assert!(spool.load(ID).is_none(), "the folder is deleted after accepted");
        let completes = host.completes.borrow();
        assert_eq!(completes.len(), 1);
        assert_eq!(completes[0].1["me"], 3);
        assert_eq!(completes[0].1["them"], 1);
        assert_eq!(completes[0].2, 1_795_000_000);
        assert_eq!(completes[0].3.as_deref(), Some("Zoom"));
        assert_eq!(host.held.borrow().len(), 4, "every chunk once");
    }

    // S3: the names the call window showed go with `complete`, also after a restart
    #[test]
    fn the_speaker_timeline_goes_with_complete_and_survives_a_restart() {
        let dir = tempfile::tempdir().unwrap();
        let spool = Spool::new(dir.path());
        let host = Fake::default();
        let mut rec = Recorder::start(spool.clone(), ID, 1_795_000_000, Some("Microsoft Teams"), &[Track::Me, Track::Them], SERVER).unwrap().with_chunk_samples(1000);
        rec.push(Track::Them, &tone(1000, 6000)).unwrap();
        spool.set_timeline(ID, vec![(1.0, "Mira".to_string()), (4.5, "Jonas".to_string())]).unwrap();
        rec.finish().unwrap();
        // The app restarts: a new `Spool` reads the folder again.
        let spool = Spool::new(dir.path());
        let mut outbox = Outbox::new(spool, SERVER);
        assert_eq!(outbox.pump(&host), Pump::Idle);
        assert_eq!(host.timelines.borrow().as_slice(), &[vec![(1.0, "Mira".to_string()), (4.5, "Jonas".to_string())]]);
    }

    // A state.json an earlier build wrote has no timeline.
    #[test]
    fn a_state_file_without_a_timeline_still_loads() {
        let dir = tempfile::tempdir().unwrap();
        let spool = Spool::new(dir.path());
        spool.create(ID, 1, Some("Zoom"), &[Track::Me, Track::Them], SERVER).unwrap();
        let path = dir.path().join(ID).join("state.json");
        let mut value: serde_json::Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        value.as_object_mut().unwrap().remove("speaker_timeline");
        std::fs::write(&path, serde_json::to_vec(&value).unwrap()).unwrap();
        assert!(spool.load(ID).unwrap().speaker_timeline.is_empty());
    }

    // S2
    #[test]
    fn a_dropped_connection_keeps_the_chunks_and_nothing_is_missing_or_doubled_afterwards() {
        let dir = tempfile::tempdir().unwrap();
        let spool = Spool::new(dir.path());
        let host = Fake::default();
        let mut outbox = Outbox::new(spool.clone(), SERVER);
        let mut rec = Recorder::start(spool.clone(), ID, 5, None, &[Track::Room], SERVER).unwrap().with_chunk_samples(100);
        rec.push(Track::Room, &tone(300, 8000)).unwrap();
        *host.offline.borrow_mut() = 3;
        let waits: Vec<Pump> = (0..3).map(|_| outbox.pump(&host)).collect();
        assert_eq!(waits, [Pump::RetryAfter(Duration::from_secs(2)), Pump::RetryAfter(Duration::from_secs(4)), Pump::RetryAfter(Duration::from_secs(8))], "backoff grows");
        assert_eq!(spool.pending(ID).len(), 3, "the chunks stay on this computer");
        rec.push(Track::Room, &tone(100, 8000)).unwrap();
        rec.finish().unwrap();
        assert_eq!(outbox.pump(&host), Pump::Idle);
        assert_eq!(host.held.borrow().len(), 4);
        assert_eq!(host.completes.borrow()[0].1["room"], 4);
        let indexes: Vec<u32> = host.held.borrow().keys().map(|(_, _, i)| *i).collect();
        assert_eq!(indexes, [0, 1, 2, 3]);
    }

    #[test]
    fn the_status_text_names_the_server() {
        let mut status = OutboxStatus::default();
        assert_eq!(status.text("Studio"), None);
        status.recordings = 1;
        assert_eq!(status.text("Studio").unwrap(), "1 recording is waiting to be sent to Studio.");
        status.recordings = 3;
        assert_eq!(status.text("Studio").unwrap(), "3 recordings are waiting to be sent to Studio.");
        status.failed = vec!["The server answered 409.".into()];
        assert!(status.text("Studio").unwrap().starts_with("A recording could not be sent to Studio."));
    }

    #[test]
    fn the_backoff_stops_growing_at_a_minute() {
        let dir = tempfile::tempdir().unwrap();
        let mut outbox = Outbox::new(Spool::new(dir.path()), SERVER);
        let waits: Vec<u64> = (0..9).map(|_| outbox.backoff().as_secs()).collect();
        assert_eq!(waits, [2, 4, 8, 16, 32, 60, 60, 60, 60]);
    }

    // S3
    #[test]
    fn after_a_restart_the_chunks_are_still_there_and_go_out() {
        let dir = tempfile::tempdir().unwrap();
        let host = Fake::default();
        {
            let spool = Spool::new(dir.path());
            let mut rec = Recorder::start(spool.clone(), ID, 9, Some("Meet"), &[Track::Me, Track::Them], SERVER).unwrap().with_chunk_samples(100);
            rec.push(Track::Me, &tone(250, 8000)).unwrap();
            rec.push(Track::Them, &tone(250, 8000)).unwrap();
            // The app quits here: the recorder is dropped without finish, 50 samples of each track were in memory.
        }
        let spool = Spool::new(dir.path());
        let resumed = spool.resume();
        assert_eq!(resumed.len(), 1);
        assert!(resumed[0].stopped, "an unfinished recording is closed when the app starts again");
        assert_eq!((resumed[0].count(Track::Me), resumed[0].count(Track::Them)), (2, 2));
        let mut outbox = Outbox::new(spool.clone(), SERVER);
        assert_eq!(outbox.pump(&host), Pump::Idle);
        assert_eq!(host.held.borrow().len(), 4);
        assert_eq!(host.completes.borrow().len(), 1);
        assert!(spool.list().is_empty());
    }

    #[test]
    fn a_chunk_written_just_before_a_crash_is_counted_on_resume() {
        let dir = tempfile::tempdir().unwrap();
        let spool = Spool::new(dir.path());
        spool.create(ID, 1, None, &[Track::Room], SERVER).unwrap();
        // The file was renamed into place, the count was not saved.
        write_atomic(&spool.chunk_path(ID, Track::Room, 0), &wav_bytes(&tone(10, 100))).unwrap();
        assert_eq!(spool.load(ID).unwrap().count(Track::Room), 0);
        assert_eq!(spool.resume()[0].count(Track::Room), 1);
    }

    #[test]
    fn a_lost_answer_sends_the_chunk_again_and_the_server_keeps_one() {
        let dir = tempfile::tempdir().unwrap();
        let spool = Spool::new(dir.path());
        let host = Fake::default();
        let mut rec = Recorder::start(spool.clone(), ID, 1, None, &[Track::Room], SERVER).unwrap().with_chunk_samples(100);
        rec.push(Track::Room, &tone(100, 8000)).unwrap();
        // The server got the chunk but the answer was lost: the file is still here.
        host.put_chunk(ID, Track::Room, 0, &std::fs::read(&spool.pending(ID)[0].2).unwrap()).unwrap();
        rec.finish().unwrap();
        Outbox::new(spool, SERVER).pump(&host);
        assert_eq!(host.held.borrow().len(), 1);
        assert_eq!(host.completes.borrow()[0].1["room"], 1);
    }

    // S9
    #[test]
    fn complete_is_asked_again_until_accepted_and_the_folder_stays_until_then() {
        let dir = tempfile::tempdir().unwrap();
        let spool = Spool::new(dir.path());
        let host = Fake::default();
        let mut rec = Recorder::start(spool.clone(), ID, 1, None, &[Track::Room], SERVER).unwrap();
        rec.push(Track::Room, &tone(100, 8000)).unwrap();
        rec.finish().unwrap();
        let mut outbox = Outbox::new(spool.clone(), SERVER);
        // The chunk goes, then the answer to `complete` is lost.
        *host.complete_offline.borrow_mut() = 1;
        assert!(matches!(outbox.pump(&host), Pump::RetryAfter(_)));
        assert!(spool.load(ID).is_some(), "not accepted, so the folder stays");
        assert_eq!(*host.puts.borrow(), 1);
        assert_eq!(outbox.pump(&host), Pump::Idle);
        assert_eq!(*host.puts.borrow(), 1, "the chunk was sent once");
        assert!(spool.load(ID).is_none());
    }

    #[test]
    fn a_refusal_for_good_marks_the_recording_and_the_others_still_go() {
        let dir = tempfile::tempdir().unwrap();
        let spool = Spool::new(dir.path());
        let host = Fake::default();
        *host.reject_complete.borrow_mut() = Some("the Mac is missing chunks 0".into());
        let mut rec = Recorder::start(spool.clone(), ID, 1, None, &[Track::Room], SERVER).unwrap();
        rec.push(Track::Room, &tone(100, 8000)).unwrap();
        rec.finish().unwrap();
        let mut outbox = Outbox::new(spool.clone(), SERVER);
        outbox.pump(&host);
        assert_eq!(outbox.status().failed, ["the Mac is missing chunks 0"]);
        assert!(spool.load(ID).is_some(), "nothing is deleted when the server did not accept");
        assert_eq!(outbox.pump(&host), Pump::Idle, "a failed recording is not tried again");
    }

    // A recording made for one server never goes to another
    #[test]
    fn a_recording_is_sent_only_to_the_server_it_was_made_for() {
        let dir = tempfile::tempdir().unwrap();
        let spool = Spool::new(dir.path());
        let host = Fake::default();
        let mut rec = Recorder::start(spool.clone(), ID, 1, None, &[Track::Room], "pairing-a").unwrap();
        rec.push(Track::Room, &tone(100, 8000)).unwrap();
        rec.finish().unwrap();
        let mut other = Outbox::new(spool.clone(), "pairing-b");
        assert_eq!(other.pump(&host), Pump::Idle);
        assert_eq!(*host.puts.borrow(), 0);
        assert_eq!(spool.pending(ID).len(), 1);
        assert_eq!(Outbox::new(spool, "pairing-a").pump(&host), Pump::Idle);
        assert_eq!(*host.puts.borrow(), 1);
    }

    #[test]
    fn only_a_refusal_that_would_repeat_is_final() {
        use crate::client::ClientError;
        let api = |status| ClientError::Api { status, code: String::new(), message: "m".into(), retry_after: None };
        assert!(matches!(upload_error(api(409)), UploadError::Rejected(_)));
        assert!(matches!(upload_error(api(400)), UploadError::Rejected(_)));
        for status in [401, 403, 408, 429, 500, 503] {
            assert!(matches!(upload_error(api(status)), UploadError::Offline(_)), "{status}");
        }
        assert!(matches!(upload_error(ClientError::Transport("down".into())), UploadError::Offline(_)));
    }

    #[test]
    fn an_id_that_is_not_a_uuid_makes_no_folder() {
        let dir = tempfile::tempdir().unwrap();
        assert!(Spool::new(dir.path()).create("../x", 1, None, &[Track::Room], SERVER).is_err());
    }
}
