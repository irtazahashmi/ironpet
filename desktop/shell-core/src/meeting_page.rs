//! Settings, Meetings: the parts of the page that need the host's recorder, as the Mac's page shows them. These are the "Who is this?"
//! list of the last meeting's unnamed voices, the stored voices with Rename and Forget, and Keep recordings. The host answers all of
//! it from `GET /v1/settings/meetings`. No GUI code.

use serde::Deserialize;

use crate::client::{host_message, Client};
use crate::pages::PagesHost;

pub const SPEAKER_LIST_NOTE: &str = "Voices found in the last meeting. A name you give is added to the transcript, and ironpet recognises that voice in later meetings.";
pub const NO_SUMMARY_NAMES: &str = "The summary does not have these names yet.";
pub const REGENERATE_HELP: &str = "Summarise the transcript again with the names you gave. The old summary is kept as summary.prev.md";
pub const KEEP_NOTE: &str = "Each device deletes the audio of a meeting this long after it started. The meeting, its transcript and its summary stay. A meeting with no transcript yet keeps its audio. The choice syncs to your other devices, and each one applies it to its own audio.";
pub const SHORTCUT_NOTE: &str = "No shortcut is set by default. Pressing it stops a meeting that is recording, and does nothing while meeting transcripts are off. A meeting is started from the pet's menu, since the app picker belongs to the host.";
pub const LOCKED_NOTE: &str = "Voices are locked. ironpet is waiting for the host to unlock the voice key.";
pub const FORGET_ALL_TITLE: &str = "Forget all voices?";
pub const KEY_STEPS: &str = "On that computer, open Settings > Meetings and choose Copy voice key. Here, choose Enter voice key and paste it.";
pub const KEY_COPIED: &str = "Voice key copied. Paste it on the other computer in Settings > Meetings, with Enter voice key.";

/// "3 voices from another computer can't be read. Their key stayed on that computer."
pub fn unreadable_note(count: usize) -> String {
    let voices = if count == 1 { "voice" } else { "voices" };
    format!("{count} {voices} from another computer can't be read. Their key stayed on that computer.")
}

/// What Forget all voices asks. It names the voices that cannot be read, since they go too.
pub fn forget_all_message(unreadable: usize) -> String {
    match unreadable {
        0 => "This forgets every stored voice. It cannot be undone.".into(),
        1 => "This forgets every stored voice, and deletes the 1 voice from another computer that cannot be read. It cannot be undone.".into(),
        n => format!("This forgets every stored voice, and deletes the {n} voices from another computer that cannot be read. It cannot be undone."),
    }
}

/// A voice of the last meeting that has no name.
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct Speaker {
    pub id: i64,
    /// What the transcript calls it until it has a name: "Speaker 2".
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub seconds: f64,
    /// One line the voice said, shown as a quote.
    #[serde(default)]
    pub line: Option<String>,
    /// A stored person this voice resembles.
    #[serde(default)]
    pub suggestion: Option<String>,
    #[serde(default)]
    pub has_clip: bool,
}

impl Speaker {
    /// "Speaker 2, 00:12 of speech".
    pub fn title(&self) -> String {
        format!("{}, {} of speech", self.name, minutes_seconds(self.seconds))
    }
}

/// A voice ironpet recognises in later meetings.
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct StoredVoice {
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub seconds: f64,
}

impl StoredVoice {
    /// "3 min of speech".
    pub fn detail(&self) -> String {
        format!("{} min of speech", (self.seconds / 60.0) as i64)
    }
}

/// One answer of Keep recordings, by the id the host stores.
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct KeepOption {
    pub id: String,
    pub label: String,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct MeetingState {
    /// False on a host that cannot record. The speaker and voice routes answer 503 there.
    #[serde(default)]
    pub recording_supported: bool,
    #[serde(default)]
    pub speakers: Vec<Speaker>,
    /// Names to offer while one is typed.
    #[serde(default)]
    pub names: Vec<String>,
    #[serde(default)]
    pub voices: Vec<StoredVoice>,
    #[serde(default)]
    pub voices_locked: bool,
    #[serde(default)]
    pub has_voice_file: bool,
    /// Stored voices sealed under a key that stayed on another computer.
    #[serde(default)]
    pub unreadable_voices: usize,
    #[serde(default)]
    pub can_regenerate_summary: bool,
    #[serde(default)]
    pub regenerating_summary: bool,
    #[serde(default)]
    pub keep_recordings: String,
    #[serde(default)]
    pub keep_options: Vec<KeepOption>,
}

impl MeetingState {
    /// The names that match what is typed, at most four, never the one already typed in full.
    pub fn matches(&self, typed: &str) -> Vec<String> {
        let typed = typed.trim();
        if typed.is_empty() {
            return Vec::new();
        }
        let lower = typed.to_lowercase();
        let list: Vec<String> = self.names.iter().filter(|n| n.to_lowercase().contains(&lower)).take(4).cloned().collect();
        if list.iter().any(|n| n == typed) {
            Vec::new()
        } else {
            list
        }
    }

    /// The label of the chosen Keep recordings option, or the id when the host sent no list.
    pub fn keep_label(&self) -> String {
        self.keep_options.iter().find(|o| o.id == self.keep_recordings).map(|o| o.label.clone()).unwrap_or_else(|| self.keep_recordings.clone())
    }
}

/// "00:12" for 12 seconds and "03:05" for 185, the Mac's transcript duration without the hours.
pub fn minutes_seconds(seconds: f64) -> String {
    let total = seconds.max(0.0) as i64;
    format!("{:02}:{:02}", total % 3600 / 60, total % 60)
}

/// What a press on the page asks of the host.
#[derive(Debug, Clone, PartialEq)]
pub enum MeetingAction {
    KeepRecordings(String),
    Name { speaker: i64, name: String },
    /// Stop asking about a voice. `mixed` says two people share it.
    Dismiss { speaker: i64, mixed: bool },
    RegenerateSummary,
    RenameVoice { id: String, name: String },
    ForgetVoice(String),
    ForgetAllVoices,
    /// The key of the computer the voices came from. The host opens the voices it fits.
    EnterVoiceKey(String),
}

#[derive(Debug, Clone, Default)]
pub struct MeetingModel {
    pub state: Option<MeetingState>,
    /// Why the state could not be read, or what the last action was refused with.
    pub error: Option<String>,
}

impl MeetingModel {
    pub fn load(&mut self, host: &dyn PagesHost) {
        match host.meeting_state() {
            Ok(state) => {
                self.state = Some(state);
                self.error = None;
            }
            Err(e) => self.error = Some(e),
        }
    }

    /// The voice key as text for the clipboard. The host answers it over the authenticated connection, and nothing here logs it.
    pub fn voice_key(&self, host: &dyn PagesHost) -> Result<String, String> {
        host.meeting_voice_key()
    }

    /// Sends one action. The state the host answers replaces the one shown, and a refusal is kept as the error.
    pub fn act(&mut self, host: &dyn PagesHost, action: &MeetingAction) -> bool {
        match host.meeting_action(action) {
            Ok(state) => {
                self.state = Some(state);
                self.error = None;
                true
            }
            Err(e) => {
                self.error = Some(e);
                false
            }
        }
    }
}

/// What a press of Start or stop reads from the host and does to it.
pub trait RecorderHost {
    /// Whether Meeting transcripts are on.
    fn meetings_enabled(&self) -> bool;
    /// Whether a meeting is recording now.
    fn recording(&self) -> bool;
    fn stop(&self) -> Result<(), String>;
}

impl RecorderHost for Client {
    fn meetings_enabled(&self) -> bool {
        self.settings().ok().and_then(|s| s.get("meetings")?.get("enabled")?.as_bool()).unwrap_or(false)
    }
    fn recording(&self) -> bool {
        self.meeting_recording().unwrap_or(false)
    }
    fn stop(&self) -> Result<(), String> {
        self.stop_meeting().map_err(|e| host_message(&e))
    }
}

/// What a press did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Pressed {
    /// Meeting transcripts are off, so nothing happened.
    Off,
    /// No meeting is recording, and the host starts one only from the pet's menu.
    NothingToStop,
    Stopped,
    Failed(String),
}

/// A press of the Start or stop shortcut: it stops the recording meeting. The host has no route that starts a recording, since the app
/// picker and the audio capture belong to the machine that records.
pub fn press(host: &dyn RecorderHost) -> Pressed {
    if !host.meetings_enabled() {
        return Pressed::Off;
    }
    if !host.recording() {
        return Pressed::NothingToStop;
    }
    match host.stop() {
        Ok(()) => Pressed::Stopped,
        Err(e) => Pressed::Failed(e),
    }
}

/// What the pet menu's meeting row does.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MenuPress {
    /// No meeting records, so the app starts one through the start Settings, Meetings uses.
    Start,
    Stopped,
    /// Meeting transcripts are off, so nothing happened.
    Off,
    Failed(String),
}

/// A pick of "Start meeting transcript\u{2026}" or "Stop meeting transcript": the recording meeting stops, and with none recording a
/// meeting starts, which `press` alone never does.
pub fn press_from_menu(host: &dyn RecorderHost) -> MenuPress {
    match press(host) {
        Pressed::NothingToStop => MenuPress::Start,
        Pressed::Stopped => MenuPress::Stopped,
        Pressed::Off => MenuPress::Off,
        Pressed::Failed(e) => MenuPress::Failed(e),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pages::fake::FakePages;

    fn state(json: serde_json::Value) -> MeetingState {
        serde_json::from_value(json).unwrap()
    }

    #[test]
    fn a_speaker_reads_as_the_mac_words_it() {
        let speaker = Speaker { id: 2, name: "Speaker 2".into(), seconds: 185.0, line: None, suggestion: None, has_clip: true };
        assert_eq!(speaker.title(), "Speaker 2, 03:05 of speech");
        assert_eq!(minutes_seconds(12.9), "00:12");
        assert_eq!(minutes_seconds(3725.0), "02:05", "the hours are left off as on the Mac");
        let voice = StoredVoice { id: "v".into(), name: "Sam".into(), seconds: 200.0 };
        assert_eq!(voice.detail(), "3 min of speech");
    }

    #[test]
    fn typing_offers_up_to_four_matching_names_and_none_once_one_is_complete() {
        let s = state(serde_json::json!({"names": ["Sam Lee", "Samira", "Pat", "Sasha Sam", "Sami", "Samuel"]}));
        assert_eq!(s.matches("sam"), vec!["Sam Lee", "Samira", "Sasha Sam", "Sami"]);
        assert!(s.matches("").is_empty());
        assert!(s.matches("Pat").is_empty());
        assert!(s.matches("zzz").is_empty());
    }

    #[test]
    fn unreadable_voices_are_counted_explained_and_named_when_everything_is_forgotten() {
        let s = state(serde_json::json!({"has_voice_file": true, "unreadable_voices": 3}));
        assert_eq!(s.unreadable_voices, 3);
        assert_eq!(MeetingState::default().unreadable_voices, 0, "a host that sends nothing has none");
        assert_eq!(unreadable_note(3), "3 voices from another computer can't be read. Their key stayed on that computer.");
        assert_eq!(unreadable_note(1), "1 voice from another computer can't be read. Their key stayed on that computer.");
        assert_eq!(
            KEY_STEPS,
            "On that computer, open Settings > Meetings and choose Copy voice key. Here, choose Enter voice key and paste it."
        );
        assert!(forget_all_message(3).contains("deletes the 3 voices from another computer that cannot be read"));
        assert!(!forget_all_message(0).contains("another computer"));
    }

    #[test]
    fn entering_the_key_sends_it_and_takes_the_answer_as_the_new_state() {
        let host = FakePages::new();
        let mut model = MeetingModel::default();
        model.load(&host);
        host.meeting.borrow_mut().unreadable_voices = 2;
        assert!(model.act(&host, &MeetingAction::EnterVoiceKey("a2V5".into())));
        assert_eq!(model.state.as_ref().unwrap().unreadable_voices, 0, "the voices open");
        assert_eq!(host.calls.borrow().last().map(String::as_str), Some("meeting_action EnterVoiceKey(\"a2V5\")"));
        assert_eq!(model.voice_key(&host).as_deref(), Ok("fake-voice-key"));
    }

    #[test]
    fn the_host_answer_parses_and_the_chosen_keep_option_has_its_label() {
        let s = state(serde_json::json!({
            "recording_supported": true, "speakers": [{"id": 1, "name": "Speaker 1", "seconds": 30.0, "line": "Hello", "has_clip": true}],
            "voices": [{"id": "a", "name": "Sam", "seconds": 600.0}], "keep_recordings": "90",
            "keep_options": [{"id": "30", "label": "30 days"}, {"id": "90", "label": "90 days"}]
        }));
        assert_eq!(s.speakers[0].line.as_deref(), Some("Hello"));
        assert_eq!(s.voices[0].detail(), "10 min of speech");
        assert_eq!(s.keep_label(), "90 days");
        assert_eq!(MeetingState::default().keep_label(), "");
    }

    #[test]
    fn an_action_replaces_the_state_and_a_refusal_keeps_the_old_one_with_the_hosts_words() {
        let host = FakePages::new();
        let mut model = MeetingModel::default();
        model.load(&host);
        assert!(model.state.is_some());
        assert!(model.act(&host, &MeetingAction::KeepRecordings("7".into())));
        assert_eq!(model.state.as_ref().unwrap().keep_recordings, "7");
        *host.fail_call.borrow_mut() = Some(("meeting_action".into(), "Meeting recording is not available on this host".into()));
        assert!(!model.act(&host, &MeetingAction::ForgetAllVoices));
        assert_eq!(model.error.as_deref(), Some("Meeting recording is not available on this host"));
        assert_eq!(model.state.as_ref().unwrap().keep_recordings, "7");
        assert_eq!(host.calls.borrow().last().map(String::as_str), Some("meeting_action ForgetAllVoices"));
    }

    struct Recorder {
        enabled: bool,
        recording: bool,
        refuse: bool,
        stops: std::cell::Cell<u32>,
    }

    impl RecorderHost for Recorder {
        fn meetings_enabled(&self) -> bool {
            self.enabled
        }
        fn recording(&self) -> bool {
            self.recording
        }
        fn stop(&self) -> Result<(), String> {
            self.stops.set(self.stops.get() + 1);
            if self.refuse { Err("no meeting is being recorded".into()) } else { Ok(()) }
        }
    }

    #[test]
    fn the_menu_row_starts_a_meeting_when_none_records_and_stops_the_one_that_does() {
        let host = |enabled, recording, refuse| Recorder { enabled, recording, refuse, stops: Default::default() };
        let idle = host(true, false, false);
        assert_eq!(press_from_menu(&idle), MenuPress::Start, "nothing records, so a recording starts");
        assert_eq!(idle.stops.get(), 0);
        let recording = host(true, true, false);
        assert_eq!(press_from_menu(&recording), MenuPress::Stopped);
        assert_eq!(recording.stops.get(), 1);
        assert_eq!(press_from_menu(&host(false, false, false)), MenuPress::Off);
        assert_eq!(press_from_menu(&host(true, true, true)), MenuPress::Failed("no meeting is being recorded".into()));
    }

    #[test]
    fn the_shortcut_stops_a_recording_meeting_and_does_nothing_otherwise() {
        let host = |enabled, recording, refuse| Recorder { enabled, recording, refuse, stops: Default::default() };
        let off = host(false, true, false);
        assert_eq!(press(&off), Pressed::Off);
        assert_eq!(off.stops.get(), 0);
        let idle = host(true, false, false);
        assert_eq!(press(&idle), Pressed::NothingToStop);
        assert_eq!(idle.stops.get(), 0);
        let live = host(true, true, false);
        assert_eq!(press(&live), Pressed::Stopped);
        assert_eq!(live.stops.get(), 1);
        assert_eq!(press(&host(true, true, true)), Pressed::Failed("no meeting is being recorded".into()));
    }
}
