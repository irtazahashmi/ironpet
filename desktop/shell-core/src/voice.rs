//! Voice in the chat: push-to-talk dictation and spoken replies over the host's `GET /v1/voice` WebSocket. The wire is the one the
//! phone speaks (`Sources/IronPetKit/VoiceWire.swift`, `Sources/IronPetCore/Remote/RemoteVoice.swift`). The desktop sends
//! `voice.start`, binary audio frames of 100 ms (16 kHz mono 16-bit little-endian PCM, at most 3000 of them, five minutes) and
//! `voice.end`, and the host answers `voice.transcript`. For a spoken reply it sends `tts.speak` with the chat message id, and the host
//! answers `tts.chunk` messages, each followed by one binary frame that holds a WAV, then `tts.end`.
//!
//! This module has the frame encoding, the resampler that turns a microphone's samples into the wire format, a WAV reader for the
//! reply audio, the state machine of one dictation, and the rules for which reply is read aloud. It opens no microphone and no
//! speaker, so a test can drive all of it. `voice_link` holds the socket and the app crate holds the audio devices.

use std::collections::HashSet;

use serde::Deserialize;
use serde_json::{json, Value};

use crate::models::ChatItem;

/// The rate the host takes.
pub const SAMPLE_RATE: u32 = 16_000;
/// Samples in one frame: 100 ms.
pub const FRAME_SAMPLES: usize = 1_600;
/// Bytes of PCM in one full frame.
pub const FRAME_BYTES: usize = FRAME_SAMPLES * 2;
/// The host refuses a frame numbered 3000 or more, which is five minutes of audio.
pub const MAX_FRAMES: u32 = 3_000;
pub const AUDIO_FRAME: u8 = 0x01;
pub const TTS_FRAME: u8 = 0x02;

// Frames.

/// `[0x01][seq u32 big-endian][PCM]`.
pub fn audio_frame(seq: u32, pcm: &[u8]) -> Vec<u8> {
    framed(AUDIO_FRAME, seq, pcm)
}

/// `[0x02][index u32 big-endian][WAV]`, what the host sends. Here for tests.
pub fn tts_frame(index: u32, wav: &[u8]) -> Vec<u8> {
    framed(TTS_FRAME, index, wav)
}

fn framed(kind: u8, number: u32, body: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(5 + body.len());
    out.push(kind);
    out.extend_from_slice(&number.to_be_bytes());
    out.extend_from_slice(body);
    out
}

fn unframe(kind: u8, bytes: &[u8]) -> Option<(u32, &[u8])> {
    if bytes.len() < 5 || bytes[0] != kind {
        return None;
    }
    Some((u32::from_be_bytes([bytes[1], bytes[2], bytes[3], bytes[4]]), &bytes[5..]))
}

pub fn parse_audio_frame(bytes: &[u8]) -> Option<(u32, &[u8])> {
    unframe(AUDIO_FRAME, bytes)
}

/// The index and the WAV of a frame the host sent.
pub fn parse_tts_frame(bytes: &[u8]) -> Option<(u32, &[u8])> {
    unframe(TTS_FRAME, bytes)
}

fn pcm_bytes(samples: &[i16]) -> Vec<u8> {
    samples.iter().flat_map(|s| s.to_le_bytes()).collect()
}

/// Cuts a stream of samples into frames of 100 ms numbered from 0. The rest waits for the next `append`.
#[derive(Debug, Default)]
pub struct Framer {
    pending: Vec<i16>,
    next_seq: u32,
}

impl Framer {
    pub fn new() -> Self {
        Self::default()
    }

    /// The number the next frame gets, which is also how many frames were made.
    pub fn frames_made(&self) -> u32 {
        self.next_seq
    }

    /// The whole frames the samples complete, ready to send. Frames past the five minute cap are not made.
    pub fn append(&mut self, samples: &[i16]) -> Vec<Vec<u8>> {
        self.pending.extend_from_slice(samples);
        let mut frames = Vec::new();
        while self.pending.len() >= FRAME_SAMPLES && self.next_seq < MAX_FRAMES {
            let rest = self.pending.split_off(FRAME_SAMPLES);
            let whole = std::mem::replace(&mut self.pending, rest);
            frames.push(audio_frame(self.next_seq, &pcm_bytes(&whole)));
            self.next_seq += 1;
        }
        if self.next_seq >= MAX_FRAMES {
            self.pending.clear();
        }
        frames
    }

    /// The last, shorter frame, or none when the stream ended on a frame boundary.
    pub fn flush(&mut self) -> Option<Vec<u8>> {
        if self.pending.is_empty() || self.next_seq >= MAX_FRAMES {
            self.pending.clear();
            return None;
        }
        let frame = audio_frame(self.next_seq, &pcm_bytes(&self.pending));
        self.pending.clear();
        self.next_seq += 1;
        Some(frame)
    }
}

// Resampling.

/// Turns audio of any rate and channel count into mono at another rate, as a stream: feed it each buffer the device hands over. It
/// mixes the channels to their average, averages the input over each output sample when it lowers the rate (a box filter, so the
/// high tones do not fold down), and interpolates linearly when it raises it.
#[derive(Debug)]
pub struct Resampler {
    /// Input samples per output sample.
    step: f64,
    channels: usize,
    /// Mono samples not used up yet.
    buf: Vec<f32>,
    /// Where the next output sample starts in `buf`.
    pos: f64,
    /// The start of a frame a buffer ended in the middle of.
    carry: Vec<f32>,
    /// Keep channel 0 instead of the average of the channels.
    first_only: bool,
}

impl Resampler {
    pub fn new(in_rate: u32, out_rate: u32, channels: u16) -> Self {
        Self {
            step: f64::from(in_rate.max(1)) / f64::from(out_rate.max(1)),
            channels: usize::from(channels.max(1)),
            buf: Vec::new(),
            pos: 0.0,
            carry: Vec::new(),
            first_only: false,
        }
    }

    /// As `new`, but it keeps channel 0 and drops the others, as the Mac's microphone does. The average of the channels cancels out
    /// when two of them are in opposite polarity, and it lowers the voice when the others are quiet.
    pub fn first_channel(in_rate: u32, out_rate: u32, channels: u16) -> Self {
        Self { first_only: true, ..Self::new(in_rate, out_rate, channels) }
    }

    /// The mono samples at the output rate this buffer of interleaved samples completes.
    pub fn process(&mut self, interleaved: &[f32]) -> Vec<f32> {
        self.carry.extend_from_slice(interleaved);
        let whole = self.carry.len() / self.channels * self.channels;
        for frame in self.carry[..whole].chunks(self.channels) {
            self.buf.push(if self.first_only { frame[0] } else { frame.iter().sum::<f32>() / self.channels as f32 });
        }
        self.carry.drain(..whole);

        let mut out = Vec::new();
        if self.step > 1.0 {
            loop {
                let end = self.pos + self.step;
                let last = end.ceil() as usize;
                if last > self.buf.len() {
                    break;
                }
                let first = self.pos.floor() as usize;
                let mut sum = 0.0f64;
                for (i, sample) in self.buf.iter().enumerate().take(last).skip(first) {
                    let overlap = (end.min(i as f64 + 1.0) - self.pos.max(i as f64)).max(0.0);
                    sum += f64::from(*sample) * overlap;
                }
                out.push((sum / self.step) as f32);
                self.pos = end;
            }
        } else {
            loop {
                let i = self.pos.floor() as usize;
                if i + 2 > self.buf.len() {
                    break;
                }
                let f = (self.pos - i as f64) as f32;
                out.push(self.buf[i] * (1.0 - f) + self.buf[i + 1] * f);
                self.pos += self.step;
            }
        }
        let used = (self.pos.floor() as usize).min(self.buf.len());
        self.buf.drain(..used);
        self.pos -= used as f64;
        out
    }
}

/// Samples in -1 to 1 as 16-bit, clipped.
pub fn to_i16(samples: &[f32]) -> Vec<i16> {
    samples.iter().map(|s| (s.clamp(-1.0, 1.0) * 32_767.0).round() as i16).collect()
}

// The microphone.

/// One device buffer to 16 kHz mono 16-bit: the one path the microphone takes, so a test can start at the device's own format. It
/// keeps channel 0, as the Mac does (`ConversationMic.firstChannel`).
#[derive(Debug)]
pub struct MicInput {
    resampler: Resampler,
}

impl MicInput {
    pub fn new(rate: u32, channels: u16) -> Self {
        Self { resampler: Resampler::first_channel(rate, SAMPLE_RATE, channels) }
    }

    /// The samples this buffer of interleaved device floats completes.
    pub fn push(&mut self, interleaved: &[f32]) -> Vec<i16> {
        to_i16(&self.resampler.process(interleaved))
    }
}

/// Seconds of the raw microphone stream `RawCapture` keeps.
pub const CAPTURE_SECONDS: usize = 10;

/// The first ten seconds of the device's stream, as the device hands it over, for a bug report about a microphone. It only buffers in
/// memory, with room for all ten seconds taken up front, so there is no allocation per buffer: `push` gives the WAV once when the ten seconds are full, `finish` when the
/// recording ended sooner.
#[derive(Debug)]
pub struct RawCapture {
    rate: u32,
    channels: u16,
    samples: Vec<f32>,
    limit: usize,
    done: bool,
}

impl RawCapture {
    pub fn new(rate: u32, channels: u16) -> Self {
        let limit = CAPTURE_SECONDS * rate as usize * usize::from(channels.max(1));
        Self { rate, channels: channels.max(1), samples: Vec::with_capacity(limit), limit, done: false }
    }

    /// Adds a buffer. Returns the WAV file when this buffer completed the ten seconds.
    pub fn push(&mut self, interleaved: &[f32]) -> Option<Vec<u8>> {
        if self.done {
            return None;
        }
        let room = self.limit - self.samples.len();
        self.samples.extend_from_slice(&interleaved[..interleaved.len().min(room)]);
        (self.samples.len() >= self.limit).then(|| self.finish())?
    }

    /// The WAV of what was kept, once. None when it was handed over already or nothing arrived.
    pub fn finish(&mut self) -> Option<Vec<u8>> {
        if self.done || self.samples.is_empty() {
            return None;
        }
        self.done = true;
        Some(wav_f32(self.rate, self.channels, &self.samples))
    }
}

/// A 32-bit float WAV file (format tag 3) of interleaved samples.
pub fn wav_f32(rate: u32, channels: u16, samples: &[f32]) -> Vec<u8> {
    let bytes = samples.len() * 4;
    let mut out = Vec::with_capacity(44 + bytes);
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&(36 + bytes as u32).to_le_bytes());
    out.extend_from_slice(b"WAVEfmt ");
    out.extend_from_slice(&16u32.to_le_bytes());
    out.extend_from_slice(&3u16.to_le_bytes());
    out.extend_from_slice(&channels.to_le_bytes());
    out.extend_from_slice(&rate.to_le_bytes());
    out.extend_from_slice(&(rate * u32::from(channels) * 4).to_le_bytes());
    out.extend_from_slice(&(channels * 4).to_le_bytes());
    out.extend_from_slice(&32u16.to_le_bytes());
    out.extend_from_slice(b"data");
    out.extend_from_slice(&(bytes as u32).to_le_bytes());
    for s in samples {
        out.extend_from_slice(&s.to_le_bytes());
    }
    out
}

// WAV.

/// The audio of one reply chunk.
#[derive(Debug, Clone, PartialEq)]
pub struct Wav {
    pub rate: u32,
    pub channels: u16,
    /// Interleaved, -1 to 1.
    pub samples: Vec<f32>,
}

impl Wav {
    /// The audio as mono samples at `rate`.
    pub fn to_mono(&self, rate: u32) -> Vec<f32> {
        Resampler::new(self.rate, rate, self.channels).process(&self.samples)
    }
}

/// Reads a RIFF/WAVE file with 8, 16, 24 or 32-bit integer samples or 32 or 64-bit float samples. A data chunk whose length is zero or
/// 0xFFFFFFFF (a stream that did not know its end) runs to the end of the bytes.
#[allow(unknown_lints, clippy::chunks_exact_to_as_chunks)]
pub fn parse_wav(bytes: &[u8]) -> Result<Wav, String> {
    if bytes.len() < 12 || &bytes[..4] != b"RIFF" || &bytes[8..12] != b"WAVE" {
        return Err("The reply audio is not a WAV file.".into());
    }
    let mut at = 12;
    let mut format: Option<(u16, u16, u32, u16)> = None;
    while at + 8 <= bytes.len() {
        let id = &bytes[at..at + 4];
        let size = u32::from_le_bytes([bytes[at + 4], bytes[at + 5], bytes[at + 6], bytes[at + 7]]) as usize;
        let body = at + 8;
        if id == b"fmt " {
            if size < 16 || body + 16 > bytes.len() {
                return Err("The WAV header is cut short.".into());
            }
            let u16_at = |o: usize| u16::from_le_bytes([bytes[body + o], bytes[body + o + 1]]);
            let mut tag = u16_at(0);
            if tag == 0xFFFE && size >= 26 && body + 26 <= bytes.len() {
                // The sub-format's first two bytes are the real tag.
                tag = u16_at(24);
            }
            let rate = u32::from_le_bytes([bytes[body + 4], bytes[body + 5], bytes[body + 6], bytes[body + 7]]);
            format = Some((tag, u16_at(2), rate, u16_at(14)));
        } else if id == b"data" {
            let (tag, channels, rate, bits) = format.ok_or("The WAV file has no format chunk.")?;
            let end = if size == 0 || size == 0xFFFF_FFFF { bytes.len() } else { (body + size).min(bytes.len()) };
            if channels == 0 || rate == 0 {
                return Err("The WAV header is not valid.".into());
            }
            let data = &bytes[body..end];
            let samples = match (tag, bits) {
                (1, 8) => data.iter().map(|b| (f32::from(*b) - 128.0) / 128.0).collect(),
                (1, 16) => data.chunks_exact(2).map(|c| f32::from(i16::from_le_bytes([c[0], c[1]])) / 32_768.0).collect(),
                (1, 24) => data
                    .chunks_exact(3)
                    .map(|c| (i32::from_le_bytes([0, c[0], c[1], c[2]]) >> 8) as f32 / 8_388_608.0)
                    .collect(),
                (1, 32) => data
                    .chunks_exact(4)
                    .map(|c| (f64::from(i32::from_le_bytes([c[0], c[1], c[2], c[3]])) / 2_147_483_648.0) as f32)
                    .collect(),
                (3, 32) => data.chunks_exact(4).map(|c| f32::from_le_bytes([c[0], c[1], c[2], c[3]])).collect(),
                (3, 64) => data
                    .chunks_exact(8)
                    .map(|c| f64::from_le_bytes([c[0], c[1], c[2], c[3], c[4], c[5], c[6], c[7]]) as f32)
                    .collect(),
                _ => return Err(format!("The WAV format ({bits}-bit, tag {tag}) is not supported.")),
            };
            return Ok(Wav { rate, channels, samples });
        }
        // Chunks are padded to an even size.
        at = body.saturating_add(size).saturating_add(size % 2);
    }
    Err("The WAV file has no audio.".into())
}

// Messages.

/// What the transcript becomes. The desktop always asks for `draft`: the text goes into the chat input and the person sends it.
const MODE: &str = "draft";

/// A JSON object with its keys sorted, as the Mac writes them. A `json!` object keeps its insertion order when another crate of the
/// build turns on serde_json's `preserve_order`, so the keys go through a sorted map.
fn sorted(pairs: Vec<(&str, Value)>) -> String {
    let map: std::collections::BTreeMap<&str, Value> = pairs.into_iter().collect();
    serde_json::to_string(&map).unwrap_or_else(|_| "{}".into())
}

/// The text frames the desktop sends.
pub fn start_message(id: &str) -> String {
    sorted(vec![
        ("type", json!("voice.start")),
        ("id", json!(id)),
        ("format", json!("pcm_s16le")),
        ("rate", json!(SAMPLE_RATE)),
        ("channels", json!(1)),
        ("mode", json!(MODE)),
    ])
}

pub fn end_message(id: &str) -> String {
    sorted(vec![("type", json!("voice.end")), ("id", json!(id))])
}

pub fn cancel_message(id: &str) -> String {
    sorted(vec![("type", json!("voice.cancel")), ("id", json!(id))])
}

pub fn tts_stop_message() -> String {
    sorted(vec![("type", json!("tts.stop"))])
}

/// Reads one assistant message of the open chat aloud. `item` is the chat message id.
pub fn tts_speak_message(item: &str) -> String {
    sorted(vec![("type", json!("tts.speak")), ("item", json!(item))])
}

/// A text frame of the host.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ServerMessage {
    Transcript { id: String, text: String },
    Error { id: Option<String>, message: String },
    TtsChunk { reply: String, index: u32, last: bool },
    TtsEnd { reply: String },
}

pub fn parse_server_message(text: &str) -> Option<ServerMessage> {
    let value: Value = serde_json::from_str(text).ok()?;
    let string = |key: &str| value.get(key).and_then(Value::as_str).map(str::to_string);
    match value.get("type")?.as_str()? {
        "voice.transcript" => Some(ServerMessage::Transcript { id: string("id").unwrap_or_default(), text: string("text").unwrap_or_default() }),
        "voice.error" => Some(ServerMessage::Error { id: string("id"), message: string("message").unwrap_or_else(|| "Voice failed.".into()) }),
        "tts.chunk" => Some(ServerMessage::TtsChunk {
            reply: string("reply")?,
            index: u32::try_from(value.get("index")?.as_u64()?).ok()?,
            last: value.get("last").and_then(Value::as_bool).unwrap_or(false),
        }),
        "tts.end" => Some(ServerMessage::TtsEnd { reply: string("reply").unwrap_or_default() }),
        _ => None,
    }
}

/// The words for a refused upgrade of `/v1/voice`. The host's own message wins when its body has one, such as the "not available on
/// this host" of a host without voice.
pub fn connect_failure_message(status: u16, body: &[u8]) -> String {
    #[derive(Deserialize)]
    struct Body {
        error: Option<Inner>,
    }
    #[derive(Deserialize)]
    struct Inner {
        message: Option<String>,
    }
    if status == 401 {
        return "The host no longer accepts this device. Pair it again.".into();
    }
    if status == 429 {
        return "The host has too many voice connections open. Try again in a moment.".into();
    }
    let host = serde_json::from_slice::<Body>(body).ok().and_then(|b| b.error).and_then(|e| e.message).filter(|m| !m.is_empty());
    host.unwrap_or_else(|| match status {
        404 | 405 | 426 | 501 | 503 => "Voice is not available on this host.".into(),
        other => format!("The host refused the voice connection ({other})."),
    })
}

// Settings.

/// The parts of `GET /v1/settings` the voice buttons read.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct VoiceSettings {
    /// `voice.enabled`. None when the host has no `voice` section, so the button tries the host and shows what it answers.
    pub enabled: Option<bool>,
    /// `voice.holdToTalk`: hold the button while talking, or press once to start and again to stop.
    pub hold_to_talk: bool,
    /// `speech.enabled`: the host can read replies aloud (a speech model is set).
    pub speech: bool,
    /// `voiceMode.speakJobUpdates`.
    pub speak_job_updates: bool,
}

impl VoiceSettings {
    pub fn from_json(settings: &Value) -> Self {
        let flag = |section: &str, key: &str| settings.get(section).and_then(|s| s.get(key)).and_then(Value::as_bool);
        Self {
            enabled: flag("voice", "enabled"),
            hold_to_talk: flag("voice", "holdToTalk").unwrap_or(true),
            speech: flag("speech", "enabled").unwrap_or(false),
            speak_job_updates: flag("voiceMode", "speakJobUpdates").unwrap_or(true),
        }
    }

    /// Why the microphone does nothing, in the words of the Mac's setting.
    pub fn unavailable_reason(&self) -> Option<&'static str> {
        (self.enabled == Some(false)).then_some("Voice input is off. Turn it on in Settings, under Voice.")
    }

    /// What the button says it does.
    pub fn hint(&self) -> &'static str {
        if self.hold_to_talk {
            "Hold to talk"
        } else {
            "Press to talk"
        }
    }
}

// Dictation.

/// Where a dictation is.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Phase {
    Idle,
    /// The microphone is open and the socket is not yet. The audio waits.
    Connecting,
    Recording,
    /// `voice.end` is sent. The host answers with the text.
    Transcribing,
    /// The host's words, or the device's, for why it did not work.
    Error(String),
}

/// What the app does next. The machine never touches a device or a socket.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Action {
    /// Open the voice socket, or call `connected` at once when it is open.
    Connect,
    StartMic,
    StopMic,
    Send(String),
    SendBinary(Vec<u8>),
    /// Put the transcript in the chat input.
    Insert(String),
}

/// One push-to-talk dictation. The app calls the method that matches each thing that happens and runs the actions it returns.
#[derive(Debug)]
pub struct Dictation {
    phase: Phase,
    hold_to_talk: bool,
    id: String,
    framer: Framer,
    /// Frames made before the socket opened.
    queued: Vec<Vec<u8>>,
    connected: bool,
    /// The person let go, or pressed again, before the socket opened.
    stop_requested: bool,
    /// Said under the status when the cap ended the recording.
    capped: bool,
    notice: Option<String>,
}

impl Default for Dictation {
    fn default() -> Self {
        Self::new(true)
    }
}

impl Dictation {
    pub fn new(hold_to_talk: bool) -> Self {
        Self {
            phase: Phase::Idle,
            hold_to_talk,
            id: String::new(),
            framer: Framer::new(),
            queued: Vec::new(),
            connected: false,
            stop_requested: false,
            capped: false,
            notice: None,
        }
    }

    pub fn phase(&self) -> &Phase {
        &self.phase
    }

    pub fn set_hold_to_talk(&mut self, hold: bool) {
        self.hold_to_talk = hold;
    }

    /// True from the press until the text is back or the attempt failed.
    pub fn busy(&self) -> bool {
        matches!(self.phase, Phase::Connecting | Phase::Recording | Phase::Transcribing)
    }

    pub fn recording(&self) -> bool {
        matches!(self.phase, Phase::Connecting | Phase::Recording)
    }

    /// Seconds of audio recorded so far.
    pub fn seconds(&self) -> u32 {
        self.framer.frames_made() / 10
    }

    /// The line under the transcript.
    pub fn status(&self) -> String {
        let clock = format!("{}:{:02}", self.seconds() / 60, self.seconds() % 60);
        match &self.phase {
            Phase::Idle => self.notice.clone().unwrap_or_default(),
            Phase::Connecting | Phase::Recording if self.hold_to_talk => format!("Listening {clock}. Let go to send."),
            Phase::Connecting | Phase::Recording => format!("Listening {clock}. Press again to stop."),
            Phase::Transcribing => match self.capped {
                true => "Stopped at five minutes. Transcribing...".into(),
                false => "Transcribing...".into(),
            },
            Phase::Error(message) => message.clone(),
        }
    }

    /// The button went down. `id` names the stream. A press while recording stops it unless the button is hold to talk, whose
    /// second press cannot happen before the release.
    pub fn press(&mut self, id: String) -> Vec<Action> {
        match self.phase {
            Phase::Idle | Phase::Error(_) => {
                self.id = id;
                self.phase = Phase::Connecting;
                self.framer = Framer::new();
                self.queued.clear();
                self.connected = false;
                self.stop_requested = false;
                self.capped = false;
                self.notice = None;
                vec![Action::StartMic, Action::Connect]
            }
            Phase::Connecting | Phase::Recording if !self.hold_to_talk => self.stop(),
            _ => vec![],
        }
    }

    /// The button came up. Only hold to talk acts on it.
    pub fn release(&mut self) -> Vec<Action> {
        if self.hold_to_talk && self.recording() {
            return self.stop();
        }
        vec![]
    }

    /// Esc: forgets the recording and sends nothing to transcribe.
    pub fn cancel(&mut self) -> Vec<Action> {
        if !self.busy() {
            return vec![];
        }
        let mut actions = vec![Action::StopMic];
        if self.connected {
            actions.push(Action::Send(cancel_message(&self.id)));
        }
        self.phase = Phase::Idle;
        self.notice = None;
        self.queued.clear();
        actions
    }

    fn stop(&mut self) -> Vec<Action> {
        let mut actions = vec![Action::StopMic];
        if self.connected {
            actions.extend(self.finish());
        } else {
            self.stop_requested = true;
        }
        actions
    }

    /// Sends the last frame and `voice.end`. A press that recorded no frame sends nothing and ends quietly.
    fn finish(&mut self) -> Vec<Action> {
        let mut actions = Vec::new();
        if let Some(frame) = self.framer.flush() {
            actions.push(Action::SendBinary(frame));
        }
        if self.framer.frames_made() == 0 {
            self.phase = Phase::Idle;
            self.notice = Some("Nothing was recorded.".into());
            return vec![Action::Send(cancel_message(&self.id))];
        }
        self.phase = Phase::Transcribing;
        actions.push(Action::Send(end_message(&self.id)));
        actions
    }

    fn send_or_queue(&mut self, frame: Vec<u8>, actions: &mut Vec<Action>) {
        if self.connected {
            actions.push(Action::SendBinary(frame));
        } else {
            self.queued.push(frame);
        }
    }

    /// The socket is open: `voice.start`, then what waited.
    pub fn connected(&mut self) -> Vec<Action> {
        if self.phase != Phase::Connecting {
            return vec![];
        }
        self.connected = true;
        self.phase = Phase::Recording;
        let mut actions = vec![Action::Send(start_message(&self.id))];
        actions.extend(self.queued.drain(..).map(Action::SendBinary));
        if self.stop_requested {
            actions.extend(self.finish());
        }
        actions
    }

    /// The socket would not open, or the host refused it.
    pub fn connect_failed(&mut self, message: String) -> Vec<Action> {
        if !self.busy() {
            return vec![];
        }
        self.phase = Phase::Error(message);
        self.queued.clear();
        vec![Action::StopMic]
    }

    /// Samples at 16 kHz mono from the microphone.
    pub fn audio(&mut self, samples: &[i16]) -> Vec<Action> {
        if !self.recording() {
            return vec![];
        }
        let mut actions = Vec::new();
        for frame in self.framer.append(samples) {
            self.send_or_queue(frame, &mut actions);
        }
        if self.framer.frames_made() >= MAX_FRAMES {
            // The host would refuse the next frame, so the recording ends here and what was said is transcribed.
            self.capped = true;
            actions.push(Action::StopMic);
            if self.connected {
                actions.extend(self.finish());
            } else {
                self.stop_requested = true;
            }
        }
        actions
    }

    /// A text frame of the host.
    pub fn message(&mut self, message: &ServerMessage) -> Vec<Action> {
        match message {
            ServerMessage::Transcript { id, text } if self.phase == Phase::Transcribing && *id == self.id => {
                self.phase = Phase::Idle;
                let text = text.trim().to_string();
                if text.is_empty() {
                    self.notice = Some("No speech was heard.".into());
                    vec![]
                } else {
                    self.notice = None;
                    vec![Action::Insert(text)]
                }
            }
            // An error of a reply's audio has no id and is not this dictation's.
            ServerMessage::Error { id: Some(id), message } if self.busy() && *id == self.id => {
                self.phase = Phase::Error(message.clone());
                self.queued.clear();
                vec![Action::StopMic]
            }
            _ => vec![],
        }
    }

    /// The socket closed under a dictation.
    pub fn closed(&mut self, why: Option<String>) -> Vec<Action> {
        if !self.busy() {
            return vec![];
        }
        self.phase = Phase::Error(why.unwrap_or_else(|| "The connection to the host closed.".into()));
        self.queued.clear();
        vec![Action::StopMic]
    }

    /// The microphone failed or cannot be opened.
    pub fn mic_failed(&mut self, message: String) -> Vec<Action> {
        if !self.busy() {
            return vec![];
        }
        let mut actions = vec![Action::StopMic];
        if self.connected {
            actions.push(Action::Send(cancel_message(&self.id)));
        }
        self.phase = Phase::Error(message);
        self.queued.clear();
        actions
    }

    /// A press that cannot start, such as one with voice input off in the host's settings. The words show as the status until the next
    /// press.
    pub fn refuse(&mut self, message: String) {
        if !self.busy() {
            self.phase = Phase::Error(message);
        }
    }

    /// Clears an error after it was shown.
    pub fn dismiss(&mut self) {
        if matches!(self.phase, Phase::Error(_)) {
            self.phase = Phase::Idle;
        }
    }
}

// Spoken replies.

/// What the app does for the reply audio.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SpeechAction {
    Send(String),
    /// Play this WAV after the ones before it.
    Play(Vec<u8>),
    /// Drop what is queued to play.
    ClearPlayback,
}

/// One reply being read aloud. The host sends a `tts.chunk` message and then the binary frame with its audio.
#[derive(Debug, Default)]
pub struct Speech {
    reply: Option<String>,
    /// The reply whose stream ended. Its audio may still be playing, so it counts as read until the player is done.
    ended: Option<String>,
    /// The chunk whose audio is next.
    expect: Option<(String, u32)>,
    error: Option<String>,
}

impl Speech {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn speaking(&self) -> bool {
        self.reply.is_some()
    }

    /// The message being read: the reply being streamed, else the last one while `audio_left` says its audio is still playing.
    pub fn reading(&self, audio_left: bool) -> Option<&str> {
        self.reply.as_deref().or(if audio_left { self.ended.as_deref() } else { None })
    }

    /// Why the last reply could not be read, from the host.
    pub fn error(&self) -> Option<&str> {
        self.error.as_deref()
    }

    pub fn clear_error(&mut self) {
        self.error = None;
    }

    /// Reads the chat message `item` aloud. A reply already being read is replaced.
    pub fn speak(&mut self, item: &str) -> Vec<SpeechAction> {
        let mut actions = Vec::new();
        if self.reply.is_some() {
            actions.push(SpeechAction::Send(tts_stop_message()));
            actions.push(SpeechAction::ClearPlayback);
        } else if self.ended.is_some() {
            // The stream is over, but its queued audio would play before the new reply.
            actions.push(SpeechAction::ClearPlayback);
        }
        self.ended = None;
        self.reply = Some(item.to_string());
        self.expect = None;
        self.error = None;
        actions.push(SpeechAction::Send(tts_speak_message(item)));
        actions
    }

    pub fn stop(&mut self) -> Vec<SpeechAction> {
        self.ended = None;
        if self.reply.take().is_none() {
            return vec![];
        }
        self.expect = None;
        vec![SpeechAction::Send(tts_stop_message()), SpeechAction::ClearPlayback]
    }

    pub fn message(&mut self, message: &ServerMessage) -> Vec<SpeechAction> {
        match message {
            ServerMessage::TtsChunk { reply, index, .. } if self.reply.as_deref() == Some(reply) => {
                self.expect = Some((reply.clone(), *index));
                vec![]
            }
            ServerMessage::TtsEnd { reply } if self.reply.as_deref() == Some(reply) => {
                // The audio is queued and keeps playing. Only the stream is over.
                self.ended = self.reply.take();
                self.expect = None;
                vec![]
            }
            ServerMessage::Error { id: None, message } if self.reply.is_some() => {
                self.error = Some(message.clone());
                self.ended = None;
                self.reply = None;
                self.expect = None;
                vec![]
            }
            _ => vec![],
        }
    }

    /// A binary frame of the host.
    pub fn binary(&mut self, bytes: &[u8]) -> Vec<SpeechAction> {
        let Some((index, wav)) = parse_tts_frame(bytes) else { return vec![] };
        match self.expect.take() {
            Some((reply, expected)) if expected == index && self.reply.as_deref() == Some(&reply) => vec![SpeechAction::Play(wav.to_vec())],
            _ => vec![],
        }
    }

    /// The socket closed under a reply.
    pub fn closed(&mut self) {
        self.reply = None;
        self.ended = None;
        self.expect = None;
    }
}

/// Decides which reply is read aloud. A reply is read when the message it answers was dictated, the host can speak, and the turn is
/// over. A reply to a typed message is not read, as on the Mac. The person has the reply on screen and the voice would be noise.
#[derive(Debug, Default)]
pub struct SpokenReplies {
    /// A transcript went into the input and has not been sent yet.
    dictated: bool,
    /// The ids the chat held when the dictated message was sent. None while no reply is awaited.
    before: Option<HashSet<String>>,
}

impl SpokenReplies {
    pub fn new() -> Self {
        Self::default()
    }

    /// A transcript was put in the input.
    pub fn dictated(&mut self) {
        self.dictated = true;
    }

    /// The person emptied the input without sending.
    pub fn discarded(&mut self) {
        self.dictated = false;
    }

    /// A message was sent. When it came from the microphone, its reply is awaited.
    pub fn sent(&mut self, items: &[ChatItem]) {
        if std::mem::take(&mut self.dictated) {
            self.before = Some(items.iter().map(|i| i.id.clone()).collect());
        } else {
            self.before = None;
        }
    }

    /// Called with each read of the chat. The id of the reply to read, once its turn ends.
    pub fn reply(&mut self, items: &[ChatItem], running: bool, speech: bool) -> Option<String> {
        let before = self.before.as_ref()?;
        if running {
            return None;
        }
        let found = items
            .iter()
            .rev()
            .find(|i| i.kind == "assistant" && !before.contains(&i.id) && i.text.as_deref().is_some_and(|t| !t.trim().is_empty()))
            .map(|i| i.id.clone());
        // A message answered, or a turn that ended with nothing to read, is not awaited again.
        if found.is_some() || items.iter().any(|i| !before.contains(&i.id) && i.kind == "error") {
            self.before = None;
        }
        found.filter(|_| speech)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pcm(samples: usize) -> Vec<i16> {
        (0..samples).map(|n| (n % 100) as i16).collect()
    }

    fn item(id: &str, kind: &str, text: &str) -> ChatItem {
        ChatItem { id: id.into(), kind: kind.into(), text: Some(text.into()), ..ChatItem::default() }
    }

    #[test]
    fn an_audio_frame_is_the_type_byte_a_big_endian_number_and_the_pcm() {
        assert_eq!(audio_frame(256, &[0x34, 0x12]), vec![0x01, 0x00, 0x00, 0x01, 0x00, 0x34, 0x12]);
        assert_eq!(audio_frame(0x0102_0304, &[]), vec![0x01, 1, 2, 3, 4]);
        assert_eq!(parse_audio_frame(&[0x01, 0, 0, 0, 7, 9, 9]), Some((7, &[9u8, 9][..])));
        assert_eq!(parse_audio_frame(&[0x02, 0, 0, 0, 7]), None, "a reply frame is not an audio frame");
        assert_eq!(parse_audio_frame(&[0x01, 0, 0]), None);
    }

    #[test]
    fn a_reply_frame_carries_the_index_and_the_wav() {
        let frame = tts_frame(2, b"RIFFxxxx");
        assert_eq!(&frame[..5], &[0x02, 0, 0, 0, 2]);
        assert_eq!(parse_tts_frame(&frame), Some((2, &b"RIFFxxxx"[..])));
        assert_eq!(parse_tts_frame(&[0x01, 0, 0, 0, 2]), None);
    }

    #[test]
    fn the_framer_cuts_100_ms_frames_numbers_them_and_keeps_the_rest() {
        let mut framer = Framer::new();
        assert!(framer.append(&pcm(1_000)).is_empty());
        let frames = framer.append(&pcm(2_300));
        assert_eq!(frames.len(), 2);
        assert_eq!(frames[0].len(), 5 + FRAME_BYTES);
        assert_eq!(&frames[0][..5], &[1, 0, 0, 0, 0]);
        assert_eq!(&frames[1][..5], &[1, 0, 0, 0, 1]);
        // 3300 samples in, 3200 out: 100 are left, and they make a short last frame of 200 bytes.
        let last = framer.flush().unwrap();
        assert_eq!(&last[..5], &[1, 0, 0, 0, 2]);
        assert_eq!(last.len(), 5 + 200);
        assert!(framer.flush().is_none());
        // The first sample of the first frame is the first sample that came in, little-endian.
        assert_eq!(&frames[0][5..9], &[0, 0, 1, 0]);
    }

    #[test]
    fn the_framer_makes_no_frame_past_the_five_minute_cap() {
        let mut framer = Framer::new();
        let frames = framer.append(&vec![1i16; FRAME_SAMPLES * 3_010]);
        assert_eq!(frames.len() as u32, MAX_FRAMES);
        assert_eq!(&frames.last().unwrap()[..5], &[1, 0, 0, 0x0B, 0xB7], "frame 2999");
        assert!(framer.append(&pcm(5_000)).is_empty());
        assert!(framer.flush().is_none());
    }

    #[test]
    fn a_constant_signal_stays_constant_through_a_downsample_and_the_count_matches_the_ratio() {
        let mut r = Resampler::new(48_000, 16_000, 1);
        let out = r.process(&vec![0.5f32; 4_800]);
        assert_eq!(out.len(), 1_600);
        assert!(out.iter().all(|v| (v - 0.5).abs() < 1e-6));
        let mut r = Resampler::new(44_100, 16_000, 1);
        let out = r.process(&vec![0.25f32; 44_100]);
        assert!((out.len() as i64 - 16_000).abs() <= 1, "{}", out.len());
        assert!(out.iter().all(|v| (v - 0.25).abs() < 1e-5));
    }

    #[test]
    fn stereo_is_mixed_to_the_average_and_a_split_frame_waits_for_its_other_half() {
        let mut r = Resampler::new(16_000, 16_000, 2);
        // The rate is the same, so every pair gives one sample, here (1.0 + 0.0) / 2. The last pair is cut in the middle.
        let out = r.process(&[1.0, 0.0, 1.0, 0.0, 1.0]);
        assert_eq!(out.len(), 1, "the interpolation keeps its last sample for the next call");
        let more = r.process(&[0.0, 1.0, 0.0]);
        assert!(!more.is_empty());
        assert!(out.iter().chain(&more).all(|v| (v - 0.5).abs() < 1e-6));
    }

    #[test]
    fn an_upsample_interpolates_between_samples() {
        let mut r = Resampler::new(8_000, 16_000, 1);
        let out = r.process(&[0.0, 1.0, 0.0, 1.0]);
        assert_eq!(out, vec![0.0, 0.5, 1.0, 0.5, 0.0, 0.5]);
    }

    #[test]
    fn a_stream_in_pieces_gives_the_samples_of_the_whole() {
        let signal: Vec<f32> = (0..9_000).map(|n| ((n as f32) * 0.01).sin()).collect();
        let whole = Resampler::new(48_000, 16_000, 1).process(&signal);
        let mut r = Resampler::new(48_000, 16_000, 1);
        let mut pieces = Vec::new();
        for chunk in signal.chunks(777) {
            pieces.extend(r.process(chunk));
        }
        assert_eq!(pieces.len(), whole.len());
        assert!(pieces.iter().zip(&whole).all(|(a, b)| (a - b).abs() < 1e-5));
    }

    #[test]
    fn a_tone_below_the_new_nyquist_survives_and_one_above_it_is_cut() {
        let tone = |hz: f32, n: usize| -> Vec<f32> { (0..n).map(|i| (2.0 * std::f32::consts::PI * hz * i as f32 / 48_000.0).sin()).collect() };
        let peak = |v: &[f32]| v.iter().skip(20).fold(0.0f32, |m, s| m.max(s.abs()));
        let low = Resampler::new(48_000, 16_000, 1).process(&tone(500.0, 4_800));
        let high = Resampler::new(48_000, 16_000, 1).process(&tone(18_000.0, 4_800));
        assert!(peak(&low) > 0.9, "{}", peak(&low));
        assert!(peak(&high) < 0.35, "{}", peak(&high));
    }

    #[test]
    fn samples_are_clipped_and_scaled_to_16_bit() {
        assert_eq!(to_i16(&[0.0, 1.0, -1.0, 2.0, -3.0, 0.5]), vec![0, 32_767, -32_767, 32_767, -32_767, 16_384]);
    }

    fn wav(tag: u16, channels: u16, rate: u32, bits: u16, data: &[u8], data_size: Option<u32>) -> Vec<u8> {
        let mut out = b"RIFF".to_vec();
        out.extend_from_slice(&(36 + data.len() as u32).to_le_bytes());
        out.extend_from_slice(b"WAVEfmt ");
        out.extend_from_slice(&16u32.to_le_bytes());
        out.extend_from_slice(&tag.to_le_bytes());
        out.extend_from_slice(&channels.to_le_bytes());
        out.extend_from_slice(&rate.to_le_bytes());
        out.extend_from_slice(&(rate * u32::from(channels) * u32::from(bits) / 8).to_le_bytes());
        out.extend_from_slice(&(channels * bits / 8).to_le_bytes());
        out.extend_from_slice(&bits.to_le_bytes());
        out.extend_from_slice(b"LIST");
        out.extend_from_slice(&3u32.to_le_bytes());
        out.extend_from_slice(&[1, 2, 3, 0]);
        out.extend_from_slice(b"data");
        out.extend_from_slice(&data_size.unwrap_or(data.len() as u32).to_le_bytes());
        out.extend_from_slice(data);
        out
    }

    #[test]
    fn a_16_bit_wav_is_read_past_an_odd_sized_extra_chunk() {
        let data: Vec<u8> = [0i16, 16_384, -32_768].iter().flat_map(|s| s.to_le_bytes()).collect();
        let parsed = parse_wav(&wav(1, 1, 24_000, 16, &data, None)).unwrap();
        assert_eq!((parsed.rate, parsed.channels), (24_000, 1));
        assert_eq!(parsed.samples, vec![0.0, 0.5, -1.0]);
    }

    #[test]
    fn float_and_24_bit_wavs_are_read_and_a_streaming_length_runs_to_the_end() {
        let floats: Vec<u8> = [0.25f32, -0.5].iter().flat_map(|s| s.to_le_bytes()).collect();
        assert_eq!(parse_wav(&wav(3, 2, 48_000, 32, &floats, Some(0xFFFF_FFFF))).unwrap().samples, vec![0.25, -0.5]);
        let wide = [0x00, 0x00, 0x40, 0x00, 0x00, 0xC0];
        assert_eq!(parse_wav(&wav(1, 1, 8_000, 24, &wide, Some(0))).unwrap().samples, vec![0.5, -0.5]);
    }

    #[test]
    fn a_wav_that_is_not_one_is_refused_with_a_reason() {
        assert!(parse_wav(b"not a wav at all").unwrap_err().contains("not a WAV"));
        assert!(parse_wav(&wav(2, 1, 8_000, 4, &[0, 0], None)).unwrap_err().contains("not supported"));
        assert!(parse_wav(b"RIFF\0\0\0\0WAVE").unwrap_err().contains("no audio"));
    }

    #[test]
    fn a_wav_plays_as_mono_at_the_device_rate() {
        let stereo: Vec<u8> = [8_192i16, 0, 8_192, 0, 8_192, 0, 8_192, 0].iter().flat_map(|s| s.to_le_bytes()).collect();
        let parsed = parse_wav(&wav(1, 2, 16_000, 16, &stereo, None)).unwrap();
        let mono = parsed.to_mono(16_000);
        assert!(!mono.is_empty() && mono.iter().all(|v| (v - 0.125).abs() < 1e-6));
    }

    #[test]
    fn the_text_messages_match_the_phones_bytes() {
        assert_eq!(
            start_message("v1"),
            r#"{"channels":1,"format":"pcm_s16le","id":"v1","mode":"draft","rate":16000,"type":"voice.start"}"#
        );
        assert_eq!(end_message("v1"), r#"{"id":"v1","type":"voice.end"}"#);
        assert_eq!(cancel_message("v1"), r#"{"id":"v1","type":"voice.cancel"}"#);
        assert_eq!(tts_stop_message(), r#"{"type":"tts.stop"}"#);
        assert_eq!(tts_speak_message("A1"), r#"{"item":"A1","type":"tts.speak"}"#);
    }

    #[test]
    fn the_hosts_messages_are_read() {
        assert_eq!(
            parse_server_message(r#"{"type":"voice.transcript","id":"v1","text":"hello there"}"#),
            Some(ServerMessage::Transcript { id: "v1".into(), text: "hello there".into() })
        );
        assert_eq!(
            parse_server_message(r#"{"type":"voice.error","message":"voice input is off in Settings"}"#),
            Some(ServerMessage::Error { id: None, message: "voice input is off in Settings".into() })
        );
        assert_eq!(
            parse_server_message(r#"{"type":"tts.chunk","reply":"r","index":3,"last":true}"#),
            Some(ServerMessage::TtsChunk { reply: "r".into(), index: 3, last: true })
        );
        assert_eq!(parse_server_message(r#"{"type":"tts.end","reply":"r"}"#), Some(ServerMessage::TtsEnd { reply: "r".into() }));
        assert_eq!(parse_server_message(r#"{"type":"tts.chunk","reply":"r"}"#), None);
        assert_eq!(parse_server_message(r#"{"type":"other"}"#), None);
        assert_eq!(parse_server_message("not json"), None);
    }

    #[test]
    fn a_refused_connection_shows_the_hosts_message_or_a_plain_one() {
        let body = br#"{"error":{"code":"unavailable","message":"Voice is not available on this host (no transcriber)"}}"#;
        assert_eq!(connect_failure_message(503, body), "Voice is not available on this host (no transcriber)");
        assert_eq!(connect_failure_message(404, b""), "Voice is not available on this host.");
        assert_eq!(connect_failure_message(401, body), "The host no longer accepts this device. Pair it again.");
        assert!(connect_failure_message(429, b"").contains("too many"));
        assert_eq!(connect_failure_message(500, b"oops"), "The host refused the voice connection (500).");
    }

    #[test]
    fn the_settings_say_hold_or_toggle_and_whether_voice_is_off() {
        let on = VoiceSettings::from_json(&json!({"voice":{"enabled":true,"holdToTalk":false},"speech":{"enabled":true,"voice":"x"}}));
        assert_eq!(on, VoiceSettings { enabled: Some(true), hold_to_talk: false, speech: true, speak_job_updates: true });
        assert_eq!(on.hint(), "Press to talk");
        assert_eq!(on.unavailable_reason(), None);
        let off = VoiceSettings::from_json(&json!({"voice":{"enabled":false,"holdToTalk":true}}));
        assert_eq!(off.hint(), "Hold to talk");
        assert!(!off.speech);
        assert!(off.unavailable_reason().unwrap().contains("Settings"));
        let none = VoiceSettings::from_json(&json!({}));
        assert_eq!(none.enabled, None, "a host with no voice section is asked, not assumed");
        assert_eq!(none.unavailable_reason(), None);
    }

    fn texts(actions: &[Action]) -> Vec<String> {
        actions
            .iter()
            .map(|a| match a {
                Action::Connect => "connect".into(),
                Action::StartMic => "mic on".into(),
                Action::StopMic => "mic off".into(),
                Action::Send(t) => t.clone(),
                Action::SendBinary(b) => format!("frame {}", u32::from_be_bytes([b[1], b[2], b[3], b[4]])),
                Action::Insert(t) => format!("insert {t}"),
            })
            .collect()
    }

    #[test]
    fn hold_to_talk_records_while_held_and_sends_the_end_on_release() {
        let mut d = Dictation::new(true);
        assert_eq!(texts(&d.press("v1".into())), ["mic on", "connect"]);
        assert_eq!(d.phase(), &Phase::Connecting);
        // The microphone is faster than the socket: its audio waits and goes out after voice.start, in order.
        assert!(d.audio(&pcm(3_300)).is_empty());
        let opened = texts(&d.connected());
        assert_eq!(opened.len(), 3);
        assert!(opened[0].contains(r#""type":"voice.start""#));
        assert_eq!(&opened[1..], ["frame 0", "frame 1"]);
        assert_eq!(d.phase(), &Phase::Recording);
        assert_eq!(texts(&d.audio(&pcm(1_600))), ["frame 2"]);
        assert_eq!(d.status(), "Listening 0:00. Let go to send.");
        // Let go: the 100 samples left become a short last frame, then voice.end.
        let stopped = texts(&d.release());
        assert_eq!(stopped[0], "mic off");
        assert_eq!(stopped[1], "frame 3");
        assert_eq!(stopped[2], r#"{"id":"v1","type":"voice.end"}"#);
        assert_eq!(d.phase(), &Phase::Transcribing);
        assert_eq!(d.status(), "Transcribing...");
        // The transcript of another stream is not ours.
        assert!(d.message(&ServerMessage::Transcript { id: "other".into(), text: "no".into() }).is_empty());
        assert_eq!(d.message(&ServerMessage::Transcript { id: "v1".into(), text: " Hello world ".into() }), vec![Action::Insert("Hello world".into())]);
        assert_eq!(d.phase(), &Phase::Idle);
    }

    #[test]
    fn toggle_mode_ignores_the_release_and_stops_on_the_second_press() {
        let mut d = Dictation::new(false);
        d.press("v1".into());
        d.connected();
        d.audio(&pcm(1_600));
        assert!(d.release().is_empty(), "a release does nothing in toggle mode");
        assert_eq!(d.status(), "Listening 0:00. Press again to stop.");
        let stopped = texts(&d.press("ignored".into()));
        assert_eq!(stopped[0], "mic off");
        assert!(stopped.last().unwrap().contains("voice.end"));
        assert_eq!(d.phase(), &Phase::Transcribing);
        assert!(d.press("third".into()).is_empty(), "a press while the text is awaited does nothing");
    }

    #[test]
    fn letting_go_before_the_socket_opens_still_sends_what_was_said() {
        let mut d = Dictation::new(true);
        d.press("v1".into());
        d.audio(&pcm(1_800));
        assert_eq!(texts(&d.release()), ["mic off"]);
        assert_eq!(d.phase(), &Phase::Connecting);
        let opened = texts(&d.connected());
        assert!(opened[0].contains("voice.start"));
        assert_eq!(&opened[1..3], ["frame 0", "frame 1"]);
        assert!(opened[3].contains("voice.end"));
        assert_eq!(d.phase(), &Phase::Transcribing);
    }

    #[test]
    fn a_press_with_no_audio_ends_quietly_and_says_so() {
        let mut d = Dictation::new(true);
        d.press("v1".into());
        d.connected();
        let stopped = texts(&d.release());
        assert_eq!(stopped[0], "mic off");
        assert!(stopped[1].contains("voice.cancel"));
        assert_eq!(d.phase(), &Phase::Idle);
        assert_eq!(d.status(), "Nothing was recorded.");
    }

    #[test]
    fn five_minutes_of_audio_stops_the_recording_and_asks_for_the_text() {
        let mut d = Dictation::new(true);
        d.press("v1".into());
        d.connected();
        let actions = d.audio(&vec![1i16; FRAME_SAMPLES * 3_000]);
        let frames = actions.iter().filter(|a| matches!(a, Action::SendBinary(_))).count();
        assert_eq!(frames as u32, MAX_FRAMES);
        let tail = texts(&actions[actions.len() - 2..]);
        assert_eq!(tail[0], "mic off");
        assert!(tail[1].contains("voice.end"));
        assert_eq!(d.phase(), &Phase::Transcribing);
        assert_eq!(d.status(), "Stopped at five minutes. Transcribing...");
        // Audio that still arrives is dropped.
        assert!(d.audio(&pcm(5_000)).is_empty());
    }

    #[test]
    fn the_cap_reached_before_the_socket_opens_ends_when_it_opens() {
        let mut d = Dictation::new(true);
        d.press("v1".into());
        assert_eq!(d.audio(&vec![1i16; FRAME_SAMPLES * 3_001]), vec![Action::StopMic]);
        let opened = d.connected();
        assert_eq!(opened.len() as u32, 1 + MAX_FRAMES + 1);
        assert!(texts(&opened[opened.len() - 1..])[0].contains("voice.end"));
    }

    #[test]
    fn the_hosts_error_and_a_refused_socket_end_the_recording_with_their_words() {
        let mut d = Dictation::new(true);
        d.press("v1".into());
        assert_eq!(d.connect_failed("Voice is not available on this host.".into()), vec![Action::StopMic]);
        assert_eq!(d.status(), "Voice is not available on this host.");
        assert!(!d.busy());
        d.press("v2".into());
        d.connected();
        d.audio(&pcm(1_600));
        d.release();
        assert_eq!(
            d.message(&ServerMessage::Error { id: Some("v2".into()), message: "voice input is off in Settings".into() }),
            vec![Action::StopMic]
        );
        assert_eq!(d.phase(), &Phase::Error("voice input is off in Settings".into()));
        // The next press starts over.
        assert_eq!(texts(&d.press("v3".into())), ["mic on", "connect"]);
    }

    #[test]
    fn a_refused_press_shows_the_reason_and_the_next_press_still_starts() {
        let mut d = Dictation::new(true);
        d.refuse("Voice input is off.".into());
        assert_eq!(d.status(), "Voice input is off.");
        assert!(!d.busy());
        assert_eq!(texts(&d.press("v1".into())), ["mic on", "connect"]);
        d.refuse("ignored while busy".into());
        assert_eq!(d.phase(), &Phase::Connecting);
    }

    #[test]
    fn an_error_about_reply_audio_does_not_end_a_recording() {
        let mut d = Dictation::new(true);
        d.press("v1".into());
        d.connected();
        assert!(d.message(&ServerMessage::Error { id: None, message: "no speech model is set in Settings".into() }).is_empty());
        assert_eq!(d.phase(), &Phase::Recording);
    }

    #[test]
    fn a_closed_socket_a_failed_microphone_and_escape_each_end_a_dictation() {
        let mut d = Dictation::new(true);
        d.press("v1".into());
        d.connected();
        assert_eq!(d.closed(None), vec![Action::StopMic]);
        assert_eq!(d.status(), "The connection to the host closed.");
        d.press("v2".into());
        d.connected();
        let failed = texts(&d.mic_failed("No microphone was found.".into()));
        assert_eq!(failed[0], "mic off");
        assert!(failed[1].contains("voice.cancel"));
        assert_eq!(d.status(), "No microphone was found.");
        d.press("v3".into());
        d.connected();
        d.audio(&pcm(1_600));
        let cancelled = texts(&d.cancel());
        assert!(cancelled[1].contains("voice.cancel"));
        assert_eq!(d.phase(), &Phase::Idle);
        assert!(d.cancel().is_empty());
    }

    #[test]
    fn a_transcript_with_no_words_inserts_nothing_and_says_so() {
        let mut d = Dictation::new(true);
        d.press("v1".into());
        d.connected();
        d.audio(&pcm(1_600));
        d.release();
        assert!(d.message(&ServerMessage::Transcript { id: "v1".into(), text: "  ".into() }).is_empty());
        assert_eq!(d.status(), "No speech was heard.");
    }

    #[test]
    fn a_reply_is_read_chunk_by_chunk_and_a_stale_or_unannounced_frame_is_dropped() {
        let mut s = Speech::new();
        assert_eq!(s.speak("a1"), vec![SpeechAction::Send(r#"{"item":"a1","type":"tts.speak"}"#.into())]);
        assert!(s.speaking());
        // A frame with no chunk header before it is dropped.
        assert!(s.binary(&tts_frame(0, b"W")).is_empty());
        s.message(&ServerMessage::TtsChunk { reply: "a1".into(), index: 0, last: false });
        assert_eq!(s.binary(&tts_frame(0, b"W0")), vec![SpeechAction::Play(b"W0".to_vec())]);
        // The index must match the announcement.
        s.message(&ServerMessage::TtsChunk { reply: "a1".into(), index: 1, last: true });
        assert!(s.binary(&tts_frame(5, b"W")).is_empty());
        // A chunk of another reply is not ours.
        s.message(&ServerMessage::TtsChunk { reply: "zz".into(), index: 0, last: true });
        assert!(s.binary(&tts_frame(0, b"W")).is_empty());
        s.message(&ServerMessage::TtsEnd { reply: "a1".into() });
        assert!(!s.speaking());
    }

    #[test]
    fn stopping_and_replacing_a_reply_tell_the_host_and_clear_what_is_queued() {
        let mut s = Speech::new();
        assert!(s.stop().is_empty());
        s.speak("a1");
        assert_eq!(s.stop(), vec![SpeechAction::Send(tts_stop_message()), SpeechAction::ClearPlayback]);
        s.speak("a1");
        let again = s.speak("a2");
        assert_eq!(again.len(), 3);
        assert_eq!(again[1], SpeechAction::ClearPlayback);
        // The old reply's audio is now stale.
        s.message(&ServerMessage::TtsChunk { reply: "a1".into(), index: 0, last: true });
        assert!(s.binary(&tts_frame(0, b"W")).is_empty());
    }

    #[test]
    fn the_message_being_read_stays_until_its_audio_is_done_or_it_is_stopped() {
        let mut s = Speech::new();
        assert_eq!(s.reading(false), None);
        s.speak("a1");
        assert_eq!(s.reading(false), Some("a1"));
        // The stream ended and audio is left: still being read. The player is done: it is not.
        s.message(&ServerMessage::TtsEnd { reply: "a1".into() });
        assert!(!s.speaking());
        assert_eq!(s.reading(true), Some("a1"));
        assert_eq!(s.reading(false), None);
        // Stopping clears it, and so does an error or a closed socket.
        s.stop();
        assert_eq!(s.reading(true), None);
        s.speak("a1");
        s.message(&ServerMessage::TtsEnd { reply: "a1".into() });
        s.closed();
        assert_eq!(s.reading(true), None);
        s.speak("a1");
        s.message(&ServerMessage::Error { id: None, message: "no model".into() });
        assert_eq!(s.reading(true), None);
        s.speak("a1");
        s.message(&ServerMessage::TtsEnd { reply: "a1".into() });
        s.message(&ServerMessage::Error { id: None, message: "late".into() });
        assert_eq!(s.reading(true), Some("a1"));
    }

    #[test]
    fn reading_a_second_message_stops_the_first() {
        let mut s = Speech::new();
        s.speak("a1");
        assert_eq!(s.speak("a2"), vec![SpeechAction::Send(tts_stop_message()), SpeechAction::ClearPlayback, SpeechAction::Send(tts_speak_message("a2"))]);
        assert_eq!(s.reading(false), Some("a2"));
        // The first one's stream had ended and its audio is queued: the new reading clears it.
        s.message(&ServerMessage::TtsEnd { reply: "a2".into() });
        assert_eq!(s.speak("a3"), vec![SpeechAction::ClearPlayback, SpeechAction::Send(tts_speak_message("a3"))]);
        assert_eq!(s.reading(true), Some("a3"));
    }

    #[test]
    fn a_hosts_error_for_the_audio_is_kept_to_show() {
        let mut s = Speech::new();
        s.speak("a1");
        s.message(&ServerMessage::Error { id: None, message: "no speech model is set in Settings".into() });
        assert_eq!(s.error(), Some("no speech model is set in Settings"));
        assert!(!s.speaking());
        s.clear_error();
        assert_eq!(s.error(), None);
    }

    #[test]
    fn only_the_reply_to_a_dictated_message_is_read_once_its_turn_ends() {
        let mut replies = SpokenReplies::new();
        let mut chat = vec![item("u0", "user", "earlier"), item("a0", "assistant", "old reply")];
        // A typed message: nothing is awaited.
        replies.sent(&chat);
        chat.push(item("a1", "assistant", "typed answer"));
        assert_eq!(replies.reply(&chat, false, true), None);
        // A dictated one.
        replies.dictated();
        replies.sent(&chat);
        chat.push(item("u1", "user", "what is on today"));
        assert_eq!(replies.reply(&chat, false, true), None, "no reply yet");
        chat.push(item("a2", "assistant", "You have two meetings."));
        assert_eq!(replies.reply(&chat, true, true), None, "the turn is still running");
        assert_eq!(replies.reply(&chat, false, true), Some("a2".into()));
        assert_eq!(replies.reply(&chat, false, true), None, "once only");
    }

    #[test]
    fn nothing_is_read_without_a_speech_model_or_after_the_dictation_was_discarded() {
        let mut replies = SpokenReplies::new();
        let mut chat = vec![item("u0", "user", "hi")];
        replies.dictated();
        replies.sent(&chat);
        chat.push(item("a1", "assistant", "hello"));
        assert_eq!(replies.reply(&chat, false, false), None, "the host cannot speak");
        replies.dictated();
        replies.discarded();
        replies.sent(&chat);
        chat.push(item("a2", "assistant", "again"));
        assert_eq!(replies.reply(&chat, false, true), None);
    }

    #[test]
    fn the_last_reply_of_a_turn_is_the_one_read_and_an_empty_one_is_skipped() {
        let mut replies = SpokenReplies::new();
        let mut chat = vec![];
        replies.dictated();
        replies.sent(&chat);
        chat.push(item("a1", "assistant", "Let me look."));
        chat.push(item("t1", "tool", ""));
        chat.push(item("a2", "assistant", "  "));
        chat.push(item("a3", "assistant", "Done, it passed."));
        assert_eq!(replies.reply(&chat, false, true), Some("a3".into()));
    }
}
