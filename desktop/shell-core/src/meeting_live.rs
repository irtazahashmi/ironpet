//! The recording pill and panel: what `GET /v1/meetings/state` says about the meeting being recorded, and what the panel shows and
//! does with it. The Mac's `MeetingPanel` is the reference. No GUI code.
//!
//! The state carries `recording_supported`. A server that cannot record (Linux and Windows today) never gets a pill or a Start button.
//! The elapsed time and the speaker the roster reads at this moment come from the server (`feat/1289-meetings`), and the panel falls
//! back to `started_at` when the server sends no elapsed time.

use serde::Deserialize;

use crate::client::{host_message, Client};
use crate::inbox::epoch;

pub const STOP_LABEL: &str = "Stop recording";
pub const START_LABEL: &str = "Start recording";

/// One audio track of the recording with its level, 0 to 1.
#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct Track {
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub level: f32,
}

/// `GET /v1/meetings/state`.
#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct LiveState {
    /// `idle`, `choosing`, `recording`, `finishing`, `summarizing` or `done`.
    #[serde(default)]
    pub phase: String,
    #[serde(default)]
    pub app_name: String,
    /// When the recording began, ISO 8601.
    pub started_at: Option<String>,
    /// Seconds recorded so far, when the server counts them.
    pub elapsed_seconds: Option<f64>,
    /// Who the call roster says is speaking now.
    #[serde(default, alias = "speaker")]
    pub current_speaker: Option<String>,
    #[serde(default)]
    pub tracks: Vec<Track>,
    /// False on a server that cannot record. It then offers no Start and shows no pill.
    #[serde(default, alias = "can_record")]
    pub recording_supported: bool,
    #[serde(default)]
    pub chunks_waiting: u32,
    /// The server takes `track` on a chunk and `counts` on `complete`, so a desktop app on another computer may record for it. An
    /// older server does not send the key.
    #[serde(default)]
    pub client_recording: bool,
}

/// "03:05" for 185 seconds, "1:02:03" from one hour on.
pub fn clock(seconds: f64) -> String {
    let total = seconds.max(0.0) as i64;
    let (h, m, s) = (total / 3600, total % 3600 / 60, total % 60);
    if h > 0 { format!("{h}:{m:02}:{s:02}") } else { format!("{m:02}:{s:02}") }
}

/// What the panel draws.
#[derive(Debug, Clone, PartialEq)]
pub enum Panel {
    /// Recording: the app, the time, the speaker and the button.
    /// `place` says where the audio is recorded and goes, when this computer records for a server elsewhere.
    Recording { title: String, elapsed: String, speaker: Option<String>, levels: Vec<f32>, place: Option<String> },
    /// The recording ended and the server is working on it.
    Working { text: &'static str },
}

impl LiveState {
    /// Whether a meeting is recording.
    pub fn recording(&self) -> bool {
        self.phase == "recording"
    }

    /// Whether Start may be offered: the server can record and nothing is going on.
    pub fn can_start(&self) -> bool {
        self.recording_supported && matches!(self.phase.as_str(), "" | "idle" | "done")
    }

    /// Seconds recorded, from the server's count, else from `started_at` and `now` (seconds since 1970).
    pub fn elapsed(&self, now: i64) -> f64 {
        if let Some(seconds) = self.elapsed_seconds {
            return seconds.max(0.0);
        }
        self.started_at.as_deref().and_then(epoch).map(|start| (now - start).max(0) as f64).unwrap_or(0.0)
    }

    /// The panel for this state, or none when nothing is recording or the server cannot record.
    pub fn panel(&self, now: i64) -> Option<Panel> {
        if !self.recording_supported {
            return None;
        }
        match self.phase.as_str() {
            "recording" => Some(Panel::Recording {
                title: if self.app_name.is_empty() { "Recording".to_string() } else { self.app_name.clone() },
                elapsed: clock(self.elapsed(now)),
                speaker: self.current_speaker.clone().filter(|s| !s.trim().is_empty()),
                levels: self.tracks.iter().map(|t| t.level.clamp(0.0, 1.0)).collect(),
                place: None,
            }),
            "finishing" => Some(Panel::Working { text: "Transcribing remaining audio\u{2026}" }),
            "summarizing" => Some(Panel::Working { text: "Summarizing\u{2026}" }),
            _ => None,
        }
    }
}

/// One way to begin a recording by hand: a button of the Meetings page. `app` is what `POST /v1/meetings/start` is sent.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StartEntry {
    pub label: &'static str,
    pub app: Option<&'static str>,
}

pub const ROOM_APP: &str = "room";

impl LiveState {
    /// What the Mac's pet menu offers: "Start meeting transcript" and "Record meeting in the room". Nothing when Meeting transcripts
    /// are off, when a recording is under way, or when the server cannot record.
    pub fn start_entries(&self, meetings_enabled: bool) -> Vec<StartEntry> {
        if !meetings_enabled || !self.can_start() {
            return Vec::new();
        }
        vec![
            StartEntry { label: "Start meeting transcript", app: None },
            StartEntry { label: "Record meeting in the room", app: Some(ROOM_APP) },
        ]
    }
}

impl LiveState {
    /// The Start buttons for a `route` (see `meeting_recorder::route`). The server's own recorder decides when it records. When this
    /// computer records or the switch is off the buttons are there anyway, because Start says what is wrong, and only a recording that
    /// runs on this computer (`local_busy`) hides them.
    pub fn start_entries_for(&self, meetings_enabled: bool, route: crate::meeting_recorder::Route, local_busy: bool) -> Vec<StartEntry> {
        use crate::meeting_recorder::Route;
        match route {
            Route::ServerRecords => self.start_entries(meetings_enabled),
            _ if !meetings_enabled || local_busy => Vec::new(),
            _ => vec![
                StartEntry { label: "Start meeting transcript", app: None },
                StartEntry { label: "Record meeting in the room", app: Some(ROOM_APP) },
            ],
        }
    }
}

pub const CONSENT_TITLE: &str = "Tell the people on the call";
pub const CONSENT_BODY: &str = "ironpet records your microphone and the audio of the app you pick, sends it to the transcription server from Settings, Voice, and writes a transcript to ~/.ironpet/meetings on the server's computer. The audio files stay there too.\n\nRecording other people without their consent is illegal in many places. Tell everyone on the call, or in the room, before you start. The meeting panel stays on screen for as long as ironpet is recording.";
pub const CONSENT_CONFIRM: &str = "I will tell them";
pub const CONSENT_CANCEL: &str = "Cancel";

/// What a press on a Start button led to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StartPress {
    /// The one-time notice has not been confirmed, so nothing was sent. Show it, then press again with `consent_shown` true.
    NeedsConsent,
    Started,
    /// Not offered now, or the server refused. `LiveModel::error` has the reason when there is one.
    Refused,
}

/// What the panel reads from the host and sends to it.
pub trait LiveHost {
    fn state(&self) -> Result<LiveState, String>;
    fn stop(&self) -> Result<(), String>;
    fn start(&self, app: Option<&str>) -> Result<(), String>;
}

impl LiveHost for Client {
    fn state(&self) -> Result<LiveState, String> {
        self.meeting_live().map_err(|e| host_message(&e))
    }
    fn stop(&self) -> Result<(), String> {
        self.stop_meeting().map_err(|e| host_message(&e))
    }
    fn start(&self, app: Option<&str>) -> Result<(), String> {
        self.start_meeting(app).map_err(|e| host_message(&e))
    }
}

/// A recording that runs on this computer, as the pill shows it.
#[derive(Debug, Clone, PartialEq)]
pub struct LocalRecording {
    /// The app whose audio is recorded, or "Room" for the microphone alone.
    pub title: String,
    /// Seconds recorded.
    pub seconds: f64,
    pub levels: Vec<f32>,
    /// The server's name, for "sent to".
    pub server_name: String,
}

#[derive(Debug, Clone, Default)]
pub struct LiveModel {
    /// The recording on this computer, set by the app each time it reads the model. It replaces the server's own panel.
    pub local: Option<LocalRecording>,
    pub state: LiveState,
    /// Why the state could not be read, or what the last press was refused with.
    pub error: Option<String>,
}

impl LiveModel {
    /// Reads the state. An unreachable host keeps the old state and records the reason. Returns true when a meeting has just
    /// finished (the server went from recording or processing to idle or done), which is when "Who is this?" may ask about voices.
    pub fn refresh(&mut self, host: &dyn LiveHost) -> bool {
        match host.state() {
            Ok(state) => {
                let busy = |p: &str| matches!(p, "recording" | "finishing" | "summarizing");
                let ended = busy(&self.state.phase) && !busy(&state.phase) && state.recording_supported;
                self.state = state;
                self.error = None;
                ended
            }
            Err(e) => {
                self.error = Some(e);
                false
            }
        }
    }

    /// Stop recording. The panel shows the working state at once and the next refresh says what the server did.
    pub fn stop(&mut self, host: &dyn LiveHost) -> bool {
        if !self.state.recording() {
            return false;
        }
        match host.stop() {
            Ok(()) => {
                self.state.phase = "finishing".into();
                self.error = None;
                true
            }
            Err(e) => {
                self.error = Some(e);
                false
            }
        }
    }

    /// Start recording. Refused here, with nothing sent, when the server cannot record.
    pub fn start(&mut self, host: &dyn LiveHost, app: Option<&str>) -> bool {
        if !self.state.can_start() {
            return false;
        }
        match host.start(app) {
            Ok(()) => {
                self.error = None;
                true
            }
            Err(e) => {
                self.error = Some(e);
                false
            }
        }
    }

    /// A press on a Start button. Like the Mac, the first recording on a computer asks for the notice first and sends nothing until it
    /// is confirmed (`consent_shown`).
    pub fn press_start(&mut self, host: &dyn LiveHost, app: Option<&str>, consent_shown: bool) -> StartPress {
        if !self.state.can_start() {
            return StartPress::Refused;
        }
        if !consent_shown {
            return StartPress::NeedsConsent;
        }
        if self.start(host, app) { StartPress::Started } else { StartPress::Refused }
    }

    /// What the pill draws: the recording on this computer, else the server's own.
    pub fn panel(&self, now: i64) -> Option<Panel> {
        if let Some(local) = &self.local {
            return Some(Panel::Recording {
                title: local.title.clone(),
                elapsed: clock(local.seconds),
                speaker: None,
                levels: local.levels.iter().map(|l| l.clamp(0.0, 1.0)).collect(),
                place: Some(crate::meeting_recorder::place_text(&local.server_name)),
            });
        }
        self.state.panel(now)
    }

    /// Whether the panel window should be open.
    pub fn visible(&self, now: i64) -> bool {
        self.panel(now).is_some()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;

    struct Fake {
        state: RefCell<Result<LiveState, String>>,
        calls: RefCell<Vec<String>>,
        refuse: bool,
    }

    impl Fake {
        fn with(json: serde_json::Value) -> Self {
            Self { state: RefCell::new(Ok(serde_json::from_value(json).unwrap())), calls: Default::default(), refuse: false }
        }
    }

    impl LiveHost for Fake {
        fn state(&self) -> Result<LiveState, String> {
            self.state.borrow().clone()
        }
        fn stop(&self) -> Result<(), String> {
            self.calls.borrow_mut().push("POST /v1/meetings/stop".into());
            if self.refuse { Err("no meeting is being recorded".into()) } else { Ok(()) }
        }
        fn start(&self, app: Option<&str>) -> Result<(), String> {
            self.calls.borrow_mut().push(format!("POST /v1/meetings/start {}", app.unwrap_or("-")));
            Ok(())
        }
    }

    fn recording() -> serde_json::Value {
        serde_json::json!({
            "phase": "recording", "app_name": "Zoom", "started_at": "2026-12-28T10:00:00Z", "elapsed_seconds": 185.0,
            "current_speaker": "Sam Lee", "recording_supported": true,
            "tracks": [{"name": "Me", "level": 0.4}, {"name": "Them", "level": 1.7}]
        })
    }

    #[test]
    fn a_recording_shows_the_app_the_time_the_speaker_and_the_levels() {
        let fake = Fake::with(recording());
        let mut model = LiveModel::default();
        model.refresh(&fake);
        assert_eq!(
            model.state.panel(0),
            Some(Panel::Recording { title: "Zoom".into(), elapsed: "03:05".into(), speaker: Some("Sam Lee".into()), levels: vec![0.4, 1.0], place: None })
        );
        assert!(model.visible(0));
    }

    #[test]
    fn the_time_falls_back_to_the_start_and_runs_past_an_hour() {
        let state: LiveState = serde_json::from_value(serde_json::json!({"phase": "recording", "started_at": "2026-12-28T10:00:00Z", "recording_supported": true})).unwrap();
        let start = epoch("2026-12-28T10:00:00Z").unwrap();
        assert_eq!(state.elapsed(start + 12), 12.0);
        assert_eq!(state.elapsed(start - 5), 0.0, "a clock behind the server's never shows a negative time");
        assert_eq!(clock(3723.0), "1:02:03");
        assert_eq!(clock(59.9), "00:59");
    }

    #[test]
    fn stop_recording_sends_the_stop_route_and_shows_the_working_state_at_once() {
        let fake = Fake::with(recording());
        let mut model = LiveModel::default();
        model.refresh(&fake);
        assert!(model.stop(&fake));
        assert_eq!(fake.calls.borrow().as_slice(), ["POST /v1/meetings/stop"]);
        assert_eq!(model.state.panel(0), Some(Panel::Working { text: "Transcribing remaining audio\u{2026}" }));
        assert!(!model.stop(&fake), "a second press sends nothing");
        assert_eq!(fake.calls.borrow().len(), 1);
    }

    #[test]
    fn a_refused_stop_keeps_the_recording_and_the_hosts_words() {
        let mut fake = Fake::with(recording());
        fake.refuse = true;
        let mut model = LiveModel::default();
        model.refresh(&fake);
        assert!(!model.stop(&fake));
        assert!(model.state.recording());
        assert_eq!(model.error.as_deref(), Some("no meeting is being recorded"));
    }

    #[test]
    fn the_summary_step_shows_and_idle_or_done_show_nothing() {
        let mut s: LiveState = serde_json::from_value(recording()).unwrap();
        s.phase = "summarizing".into();
        assert_eq!(s.panel(0), Some(Panel::Working { text: "Summarizing\u{2026}" }));
        for phase in ["idle", "done", "choosing", ""] {
            s.phase = phase.into();
            assert_eq!(s.panel(0), None, "{phase}");
        }
    }

    #[test]
    fn a_server_that_cannot_record_offers_no_pill_and_no_start() {
        let fake = Fake::with(serde_json::json!({"phase": "recording", "app_name": "Zoom", "recording_supported": false}));
        let mut model = LiveModel::default();
        model.refresh(&fake);
        assert_eq!(model.state.panel(0), None);
        assert!(!model.visible(0));
        assert!(!model.state.can_start());
        assert!(!model.start(&fake, Some("us.zoom.xos")));
        assert!(fake.calls.borrow().is_empty(), "nothing is sent to a server that cannot record");
        // A state without the field, as today's servers answer, is the same.
        assert!(!LiveState::default().can_start());
    }

    #[test]
    fn start_is_offered_only_while_idle_and_sends_the_chosen_app() {
        let fake = Fake::with(serde_json::json!({"phase": "idle", "recording_supported": true}));
        let mut model = LiveModel::default();
        model.refresh(&fake);
        assert!(model.state.can_start());
        assert!(model.start(&fake, Some("us.zoom.xos")));
        assert_eq!(fake.calls.borrow().as_slice(), ["POST /v1/meetings/start us.zoom.xos"]);
        model.state.phase = "recording".into();
        assert!(!model.start(&fake, None));
    }

    #[test]
    fn a_meeting_that_ends_asks_for_the_speaker_prompt_once() {
        let fake = Fake::with(recording());
        let mut model = LiveModel::default();
        assert!(!model.refresh(&fake), "a recording that begins is not an end");
        *fake.state.borrow_mut() = Ok(LiveState { phase: "summarizing".into(), recording_supported: true, ..Default::default() });
        assert!(!model.refresh(&fake));
        *fake.state.borrow_mut() = Ok(LiveState { phase: "done".into(), recording_supported: true, ..Default::default() });
        assert!(model.refresh(&fake));
        assert!(!model.refresh(&fake), "the next poll of the same state asks nothing");
    }

    #[test]
    fn the_start_entries_show_only_when_the_server_can_record_and_transcripts_are_on() {
        let idle = |supported: bool, phase: &str| LiveState { phase: phase.into(), recording_supported: supported, ..Default::default() };
        let labels = |s: &LiveState, on: bool| s.start_entries(on).iter().map(|e| e.label).collect::<Vec<_>>();
        assert_eq!(labels(&idle(true, "idle"), true), ["Start meeting transcript", "Record meeting in the room"]);
        assert_eq!(idle(true, "idle").start_entries(true)[1].app, Some("room"));
        assert!(labels(&idle(false, "idle"), true).is_empty(), "a server that cannot record offers no Start");
        assert!(labels(&idle(true, "idle"), false).is_empty(), "transcripts off");
        assert!(labels(&idle(true, "recording"), true).is_empty(), "already recording");
    }

    #[test]
    fn the_first_start_asks_for_the_notice_and_sends_nothing_until_it_is_confirmed() {
        let fake = Fake::with(serde_json::json!({"phase": "idle", "recording_supported": true}));
        let mut model = LiveModel::default();
        model.refresh(&fake);
        assert_eq!(model.press_start(&fake, None, false), StartPress::NeedsConsent);
        assert!(fake.calls.borrow().is_empty(), "nothing is sent before the notice is confirmed");
        assert_eq!(model.press_start(&fake, Some("room"), true), StartPress::Started);
        assert_eq!(fake.calls.borrow().as_slice(), ["POST /v1/meetings/start room"]);
        let cannot = LiveModel::default();
        let mut cannot = cannot;
        assert_eq!(cannot.press_start(&fake, None, false), StartPress::Refused, "a server that cannot record never asks");
    }

    #[test]
    fn an_unreachable_host_keeps_the_last_state() {
        let fake = Fake::with(recording());
        let mut model = LiveModel::default();
        model.refresh(&fake);
        *fake.state.borrow_mut() = Err("the server did not answer".into());
        model.refresh(&fake);
        assert!(model.state.recording());
        assert_eq!(model.error.as_deref(), Some("the server did not answer"));
    }

    // S8
    #[test]
    fn a_recording_on_this_computer_says_where_it_is_and_where_it_goes() {
        let mut model = LiveModel::default();
        assert!(!model.visible(0));
        model.local = Some(LocalRecording { title: "Zoom".into(), seconds: 185.0, levels: vec![0.4, 2.0], server_name: "Studio".into() });
        assert!(model.visible(0), "the pill shows although the server records nothing");
        assert_eq!(
            model.panel(0),
            Some(Panel::Recording {
                title: "Zoom".into(),
                elapsed: "03:05".into(),
                speaker: None,
                levels: vec![0.4, 1.0],
                place: Some("Recording on this computer, sent to Studio".into())
            })
        );
    }

    #[test]
    fn the_start_buttons_follow_the_route() {
        use crate::meeting_recorder::Route;
        let idle: LiveState = serde_json::from_value(serde_json::json!({"phase": "idle", "recording_supported": false, "client_recording": true})).unwrap();
        assert!(idle.client_recording);
        assert!(idle.start_entries_for(true, Route::ServerRecords, false).is_empty(), "a server that cannot record offers nothing");
        assert_eq!(idle.start_entries_for(true, Route::ThisComputerRecords, false).len(), 2);
        assert_eq!(idle.start_entries_for(true, Route::Off, false).len(), 2, "Start is there to say that recording here is off");
        assert_eq!(idle.start_entries_for(true, Route::ServerTooOld, false).len(), 2);
        assert!(idle.start_entries_for(true, Route::ThisComputerRecords, true).is_empty(), "not while this computer records");
        assert!(idle.start_entries_for(false, Route::ThisComputerRecords, false).is_empty(), "Meeting transcripts are off");
        let old: LiveState = serde_json::from_value(serde_json::json!({"phase": "idle"})).unwrap();
        assert!(!old.client_recording, "an older server does not send the key");
    }
}
