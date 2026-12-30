//! "Hey <pet name>": the listener that waits for the phrase with the microphone open. The rules are the Mac's `WakeWordListener`:
//! the microphone's own voice activity cutter finds utterances, only those are transcribed, and an utterance that opens with the
//! phrase wakes the pet. This type holds the states and decisions and owns no microphone and no speech model. It answers every
//! event with the actions the app must carry out, so the start and stop paths are tested without a sound card.
//!
//! The audio never leaves the machine. The app transcribes with whisper.cpp in its own process, and nothing here sends anything.

use crate::turn_detector::level;
use crate::voice_activity::{Cut, Tuning, UtteranceCutter, SAMPLE_RATE};
use crate::wake_phrase;

/// Utterances shorter than this are a cough or a click, and longer ones are a conversation in the room, not a command.
pub const MIN_SECONDS: f64 = 0.4;
pub const MAX_SECONDS: f64 = 15.0;
/// How many utterances may wait for the model. The newest matter, and a busy model must not pile up audio in memory.
const QUEUE: usize = 2;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Status {
    /// Switched off. The microphone is closed.
    Off,
    /// Switched on, and the speech model is not on this machine yet.
    NeedsModel,
    /// Opening the microphone.
    Starting,
    /// The microphone is open and waiting for the phrase.
    Waiting,
    /// Closed for now because of the reason ("a call", "a locked screen"). It resumes on its own.
    Paused(String),
    /// A spoken conversation owns the microphone.
    InConversation,
    /// Desktop mode owns the microphone.
    InDesktopMode,
    /// Cannot listen until the person changes something.
    Unavailable(String),
}

impl Status {
    /// One line for Settings, or `None` when there is nothing to say. `pet_name` is the phrase of the pet's voice mode.
    pub fn summary(&self, pet_name: &str) -> Option<String> {
        self.summary_for(Some(pet_name), None)
    }

    /// The Mac's `Status.summary(petName:desktopName:)`: `pet` and `desktop` are the phrases that are on, `None` for one that is off.
    pub fn summary_for(&self, pet: Option<&str>, desktop: Option<&str>) -> Option<String> {
        let named = [pet, desktop]
            .into_iter()
            .flatten()
            .filter(|name| !name.is_empty())
            .map(|name| format!("\"Hey {name}\""))
            .collect::<Vec<_>>()
            .join(" or ");
        match self {
            Status::Off | Status::Starting => None,
            Status::NeedsModel => Some("Needs the speech model below before it can listen.".into()),
            Status::Waiting => Some(format!("Listening for {named}.")),
            Status::Paused(reason) => Some(format!("Paused during {reason}. It listens again when that is over.")),
            Status::InConversation => Some(format!("In a conversation. It listens for {named} again when that ends.")),
            Status::InDesktopMode => Some(format!("Desktop mode is on. It listens for {named} again when that ends.")),
            Status::Unavailable(message) => Some(message.clone()),
        }
    }
}

/// The line under "Show what the wake word heard": the last text the model transcribed, matched or not.
pub fn heard_line(last: Option<&str>) -> String {
    match last {
        Some(text) => format!("Last heard: {text}"),
        None => "Nothing heard yet.".to_string(),
    }
}

/// Which of the two rows after the start phrase the Voice group shows: the switch (only with the start phrase on) and the line (only
/// while the switch is on too).
pub fn heard_rows(wake_on: bool, show_heard: bool) -> (bool, bool) {
    (wake_on, wake_on && show_heard)
}

/// What the app must do after an event.
#[derive(Debug, Clone, PartialEq)]
pub enum Action {
    OpenMic,
    CloseMic,
    /// Transcribe these samples (16 kHz mono) and call `heard` with the text.
    Transcribe(Vec<i16>),
    /// The phrase was heard. `rest` is what came after it, or "". The microphone is already closed.
    Wake { rest: String },
    /// "Hey <companion>": the words after it go to the desktop agent, and the phrase is listened for again.
    DesktopWake { rest: String },
}

pub struct Listener {
    enabled: bool,
    model_ready: bool,
    status: Status,
    cutter: UtteranceCutter,
    queue: Vec<Vec<i16>>,
    /// An utterance is with the model.
    transcribing: bool,
    last_heard: Option<String>,
}

impl Default for Listener {
    fn default() -> Self {
        Self::new()
    }
}

impl Listener {
    pub fn new() -> Self {
        Self {
            enabled: false,
            model_ready: false,
            status: Status::Off,
            cutter: UtteranceCutter::new(Tuning::WAKE_WORD),
            queue: Vec::new(),
            transcribing: false,
            last_heard: None,
        }
    }

    pub fn status(&self) -> &Status {
        &self.status
    }

    /// The last utterance heard while waiting, matched or not. Settings shows it under the switch.
    pub fn last_heard(&self) -> Option<&str> {
        self.last_heard.as_deref()
    }

    pub fn microphone_open(&self) -> bool {
        matches!(self.status, Status::Waiting | Status::Starting)
    }

    /// Follows the setting. Safe to call again with the same value.
    pub fn set_enabled(&mut self, on: bool, quiet: Option<&str>) -> Vec<Action> {
        if on == self.enabled {
            return vec![];
        }
        self.enabled = on;
        if on {
            self.open(quiet)
        } else {
            self.close(Status::Off)
        }
    }

    /// "Try again" after the microphone or the model failed: opens the microphone again.
    pub fn retry(&mut self, quiet: Option<&str>) -> Vec<Action> {
        if self.enabled && matches!(self.status, Status::Unavailable(_)) {
            return self.open(quiet);
        }
        vec![]
    }

    /// The model finished downloading, or was found on disk.
    pub fn model_ready(&mut self, quiet: Option<&str>) -> Vec<Action> {
        self.model_ready = true;
        if self.enabled && matches!(self.status, Status::NeedsModel | Status::Unavailable(_)) {
            return self.open(quiet);
        }
        vec![]
    }

    /// The model was deleted, or cannot be read.
    pub fn model_gone(&mut self) -> Vec<Action> {
        self.model_ready = false;
        if self.enabled {
            return self.close(Status::NeedsModel);
        }
        vec![]
    }

    /// The microphone is open. Called when the app got it going.
    pub fn mic_started(&mut self) {
        if self.status == Status::Starting {
            self.status = Status::Waiting;
        }
    }

    /// The microphone could not open, or broke.
    pub fn mic_failed(&mut self, message: &str) -> Vec<Action> {
        if !self.enabled {
            return vec![];
        }
        self.close(Status::Unavailable(message.to_string()))
    }

    /// A spoken conversation started, by the phrase or by a shortcut. It uses its own microphone, so this one closes.
    pub fn conversation_started(&mut self) -> Vec<Action> {
        if !self.enabled || self.status == Status::InConversation {
            return vec![];
        }
        self.close(Status::InConversation)
    }

    /// The conversation ended. Listens for the phrase again.
    pub fn conversation_ended(&mut self, quiet: Option<&str>) -> Vec<Action> {
        if self.enabled && self.status == Status::InConversation {
            return self.open(quiet);
        }
        vec![]
    }

    /// Desktop mode turned on. It keeps its own microphone open, so this one closes, as it does for a conversation.
    pub fn desktop_mode_started(&mut self) -> Vec<Action> {
        if !self.enabled || self.status == Status::InDesktopMode {
            return vec![];
        }
        self.close(Status::InDesktopMode)
    }

    /// Desktop mode turned off. Listens for the phrase again.
    pub fn desktop_mode_ended(&mut self, quiet: Option<&str>) -> Vec<Action> {
        if self.enabled && self.status == Status::InDesktopMode {
            return self.open(quiet);
        }
        vec![]
    }

    /// Checks for a call or a locked screen, closing the microphone when one starts and opening it when it is over. The app calls it
    /// every couple of seconds while on.
    pub fn quiet_check(&mut self, quiet: Option<&str>) -> Vec<Action> {
        match (&self.status, quiet) {
            (Status::Waiting, Some(reason)) => self.close(Status::Paused(reason.to_string())),
            (Status::Paused(_), None) => self.open(None),
            (Status::Paused(old), Some(reason)) if old != reason => {
                self.status = Status::Paused(reason.to_string());
                vec![]
            }
            _ => vec![],
        }
    }

    fn open(&mut self, quiet: Option<&str>) -> Vec<Action> {
        if !self.model_ready {
            self.status = Status::NeedsModel;
            return vec![];
        }
        if let Some(reason) = quiet {
            self.status = Status::Paused(reason.to_string());
            return vec![];
        }
        self.cutter.reset();
        self.status = Status::Starting;
        vec![Action::OpenMic]
    }

    fn close(&mut self, to: Status) -> Vec<Action> {
        let was_open = self.microphone_open();
        self.cutter.reset();
        self.queue.clear();
        self.transcribing = false;
        self.status = to;
        if was_open { vec![Action::CloseMic] } else { vec![] }
    }

    /// Samples from the microphone. Only an utterance that finished is handed on for transcribing.
    pub fn audio(&mut self, samples: &[i16]) -> Vec<Action> {
        if self.status != Status::Waiting {
            return vec![];
        }
        match self.cutter.feed(samples, level(samples)) {
            Some(Cut::Finished(utterance)) => self.enqueue(utterance),
            _ => vec![],
        }
    }

    fn enqueue(&mut self, samples: Vec<i16>) -> Vec<Action> {
        let seconds = samples.len() as f64 / f64::from(SAMPLE_RATE);
        if !(MIN_SECONDS..=MAX_SECONDS).contains(&seconds) {
            return vec![];
        }
        self.queue.push(samples);
        if self.queue.len() > QUEUE {
            self.queue.remove(0);
        }
        self.next()
    }

    fn next(&mut self) -> Vec<Action> {
        if self.transcribing || self.queue.is_empty() {
            return vec![];
        }
        self.transcribing = true;
        vec![Action::Transcribe(self.queue.remove(0))]
    }

    /// The text of the utterance that was sent to `Transcribe`. Wakes the pet when it opens with the phrase.
    pub fn heard(&mut self, text: &str, pet_name: &str, quiet: Option<&str>) -> Vec<Action> {
        self.heard_for(text, Some(pet_name), None, quiet)
    }

    /// `heard` with the desktop agent's phrase too. Each is None when its wake word is off.
    pub fn heard_for(&mut self, text: &str, pet: Option<&str>, desktop: Option<&str>, quiet: Option<&str>) -> Vec<Action> {
        self.transcribing = false;
        if self.status != Status::Waiting {
            return vec![];
        }
        self.last_heard = Some(text.to_string());
        let Some((target, found)) = wake_phrase::detect_whisper(text, pet, desktop) else {
            return self.next();
        };
        // A call may have started since the last check. Nothing wakes then, and the next check closes the microphone.
        if quiet.is_some() {
            return self.next();
        }
        let mut actions = self.close(Status::InConversation);
        actions.push(match target {
            wake_phrase::Target::Voice => Action::Wake { rest: found.rest },
            wake_phrase::Target::Desktop => Action::DesktopWake { rest: found.rest },
        });
        actions
    }

    /// The model failed on an utterance.
    pub fn transcribe_failed(&mut self, message: &str) -> Vec<Action> {
        self.transcribing = false;
        if self.status == Status::Waiting {
            return self.close(Status::Unavailable(message.to_string()));
        }
        vec![]
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn the_heard_line_names_the_text_or_says_nothing_came_yet() {
        assert_eq!(heard_line(None), "Nothing heard yet.");
        assert_eq!(heard_line(Some("hey there")), "Last heard: hey there");
    }

    #[test]
    fn the_heard_rows_need_the_start_phrase_and_the_line_needs_the_switch() {
        assert_eq!(heard_rows(false, false), (false, false));
        assert_eq!(heard_rows(false, true), (false, false), "no switch and no text with the start phrase off");
        assert_eq!(heard_rows(true, false), (true, false));
        assert_eq!(heard_rows(true, true), (true, true));
    }

    use super::*;

    #[test]
    fn the_status_line_names_both_phrases_that_are_on() {
        let waiting = Status::Waiting;
        assert_eq!(waiting.summary_for(Some("Ghost"), Some("Flame")).as_deref(), Some("Listening for \"Hey Ghost\" or \"Hey Flame\"."));
        assert_eq!(waiting.summary_for(None, Some("Flame")).as_deref(), Some("Listening for \"Hey Flame\"."));
        assert_eq!(waiting.summary("Ghost").as_deref(), Some("Listening for \"Hey Ghost\"."));
        assert_eq!(Status::InDesktopMode.summary_for(Some("Ghost"), Some("Flame")).as_deref(),
            Some("Desktop mode is on. It listens for \"Hey Ghost\" or \"Hey Flame\" again when that ends."));
    }

    #[test]
    fn try_again_opens_the_microphone_from_unavailable_and_does_nothing_otherwise() {
        let mut l = ready();
        l.set_enabled(true, None);
        assert_eq!(l.mic_failed("The microphone could not open."), vec![Action::CloseMic]);
        assert_eq!(*l.status(), Status::Unavailable("The microphone could not open.".into()));
        assert_eq!(l.retry(None), vec![Action::OpenMic]);
        assert_eq!(*l.status(), Status::Starting);
        assert_eq!(l.retry(None), vec![], "a second press while opening does nothing");
        let mut off = ready();
        assert_eq!(off.retry(None), vec![], "off stays off");
    }

    fn ready() -> Listener {
        let mut l = Listener::new();
        l.model_ready(None);
        l
    }

    /// 0.5 s of speech between quiet, as the cutter sees it.
    fn say(l: &mut Listener) -> Vec<Action> {
        let mut out = Vec::new();
        let quiet = vec![1i16; 160];
        let loud = vec![12000i16; 160];
        for _ in 0..100 {
            out.extend(l.audio(&quiet));
        }
        for _ in 0..60 {
            out.extend(l.audio(&loud));
        }
        for _ in 0..100 {
            out.extend(l.audio(&quiet));
        }
        out
    }

    #[test]
    fn desktop_mode_closes_the_microphone_and_it_reopens_when_the_mode_ends() {
        let mut l = ready();
        l.set_enabled(true, None);
        l.mic_started();
        assert!(l.microphone_open());
        assert_eq!(l.desktop_mode_started(), vec![Action::CloseMic]);
        assert_eq!(l.status(), &Status::InDesktopMode);
        assert!(!l.microphone_open());
        assert!(l.desktop_mode_started().is_empty(), "a second start changes nothing");
        assert!(l.audio(&[12000; 160]).is_empty(), "audio during the mode is not heard");
        assert!(l.quiet_check(None).is_empty());
        assert_eq!(l.desktop_mode_ended(None), vec![Action::OpenMic]);
        assert_eq!(l.status(), &Status::Starting);
        assert!(l.desktop_mode_ended(None).is_empty(), "an end with no mode changes nothing");
    }

    #[test]
    fn off_opens_nothing_and_on_without_the_model_waits_for_it() {
        let mut l = Listener::new();
        assert_eq!(l.set_enabled(true, None), vec![]);
        assert_eq!(l.status(), &Status::NeedsModel);
        assert!(!l.microphone_open(), "the microphone stays closed until the model is there");
        assert_eq!(l.model_ready(None), vec![Action::OpenMic]);
        assert_eq!(l.status(), &Status::Starting);
        l.mic_started();
        assert_eq!(l.status(), &Status::Waiting);
    }

    #[test]
    fn the_companions_phrase_wakes_the_desktop_agent_and_the_pets_phrase_the_chat() {
        let mut l = ready();
        l.set_enabled(true, None);
        l.mic_started();
        let heard = l.heard_for("Hey Flame, open my calendar", Some("Ghost"), Some("Flame"), None);
        assert_eq!(heard, vec![Action::CloseMic, Action::DesktopWake { rest: "open my calendar".into() }]);
        assert_eq!(l.conversation_ended(None), vec![Action::OpenMic], "the phrase is listened for again");
        l.mic_started();
        let pet = l.heard_for("Hey Ghost, what is on my list", Some("Ghost"), Some("Flame"), None);
        assert_eq!(pet, vec![Action::CloseMic, Action::Wake { rest: "what is on my list".into() }]);
    }

    #[test]
    fn turning_it_off_closes_the_microphone_and_drops_queued_audio() {
        let mut l = ready();
        l.set_enabled(true, None);
        l.mic_started();
        assert_eq!(l.set_enabled(false, None), vec![Action::CloseMic]);
        assert_eq!(l.status(), &Status::Off);
        assert_eq!(say(&mut l), vec![], "audio after off is ignored");
        assert_eq!(l.set_enabled(false, None), vec![]);
    }

    #[test]
    fn an_utterance_is_transcribed_and_the_phrase_wakes_with_the_rest() {
        let mut l = ready();
        l.set_enabled(true, None);
        l.mic_started();
        let actions = say(&mut l);
        assert!(matches!(actions.as_slice(), [Action::Transcribe(s)] if s.len() > 8000), "{actions:?}");
        assert_eq!(l.heard("Hey Ghost, what is on my list", "Ghost", None), vec![Action::CloseMic, Action::Wake { rest: "what is on my list".into() }]);
        assert_eq!(l.status(), &Status::InConversation);
        assert_eq!(l.conversation_ended(None), vec![Action::OpenMic]);
    }

    #[test]
    fn talk_that_does_not_open_with_the_phrase_does_nothing() {
        let mut l = ready();
        l.set_enabled(true, None);
        l.mic_started();
        say(&mut l);
        assert_eq!(l.heard("I told ghost about it", "Ghost", None), vec![]);
        assert_eq!(l.status(), &Status::Waiting);
        assert_eq!(l.last_heard(), Some("I told ghost about it"));
    }

    #[test]
    fn a_call_closes_the_microphone_and_the_end_of_it_opens_it_again() {
        let mut l = ready();
        l.set_enabled(true, None);
        l.mic_started();
        assert_eq!(l.quiet_check(Some("a call")), vec![Action::CloseMic]);
        assert_eq!(l.status(), &Status::Paused("a call".into()));
        assert_eq!(l.quiet_check(Some("a call")), vec![]);
        assert_eq!(l.quiet_check(None), vec![Action::OpenMic]);
        // The phrase during a call that began after the last check does not wake.
        l.mic_started();
        say(&mut l);
        assert_eq!(l.heard("Hey Ghost", "Ghost", Some("a call")), vec![]);
        assert_eq!(l.status(), &Status::Waiting);
    }

    #[test]
    fn a_conversation_from_a_shortcut_owns_the_microphone() {
        let mut l = ready();
        l.set_enabled(true, None);
        l.mic_started();
        assert_eq!(l.conversation_started(), vec![Action::CloseMic]);
        assert_eq!(l.audio(&[9000; 320]), vec![]);
        assert_eq!(l.conversation_ended(None), vec![Action::OpenMic]);
    }

    #[test]
    fn a_microphone_that_will_not_open_or_a_model_that_fails_is_unavailable_with_a_reason() {
        let mut l = ready();
        l.set_enabled(true, None);
        assert_eq!(l.mic_failed("No microphone."), vec![Action::CloseMic]);
        assert_eq!(l.status(), &Status::Unavailable("No microphone.".into()));
        assert_eq!(l.model_ready(None), vec![Action::OpenMic], "a new model tries again");
        l.mic_started();
        say(&mut l);
        assert_eq!(l.transcribe_failed("The model failed."), vec![Action::CloseMic]);
        assert!(l.status().summary("Ghost").unwrap().contains("failed"));
    }

    #[test]
    fn utterances_outside_the_limits_and_a_busy_model_are_dropped() {
        let mut l = ready();
        l.set_enabled(true, None);
        l.mic_started();
        assert_eq!(l.enqueue(vec![0; 1600]), vec![], "a tenth of a second is a click");
        assert_eq!(l.enqueue(vec![0; 16_000 * 20]), vec![], "twenty seconds is a conversation in the room");
        assert!(matches!(l.enqueue(vec![0; 16_000]).as_slice(), [Action::Transcribe(_)]));
        assert_eq!(l.enqueue(vec![1; 16_000]), vec![], "queued while the model works");
        assert_eq!(l.enqueue(vec![2; 16_000]), vec![]);
        assert_eq!(l.enqueue(vec![3; 16_000]), vec![]);
        assert_eq!(l.queue.len(), 2, "only the newest two wait");
        let next = l.heard("hello", "Ghost", None);
        assert!(matches!(next.as_slice(), [Action::Transcribe(s)] if s[0] == 2));
    }

    #[test]
    fn deleting_the_model_stops_listening() {
        let mut l = ready();
        l.set_enabled(true, None);
        l.mic_started();
        assert_eq!(l.model_gone(), vec![Action::CloseMic]);
        assert_eq!(l.status(), &Status::NeedsModel);
    }
}
