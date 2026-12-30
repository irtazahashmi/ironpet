//! "Hey <pet name>": the microphone listens for the phrase while the setting is on and a speech model is on this computer. It is the
//! Mac's `WakeWordListener` on whisper.cpp: `shell-core::wake_word::Listener` decides, this file opens the microphone, runs the
//! model on a thread of its own and downloads the model after the person agrees. The audio stays in this process.
//!
//! Settings and the main loop talk to it through `request` and `snapshot`, so neither holds the microphone or the model.

use std::path::PathBuf;
use std::sync::mpsc::{channel, Receiver, Sender};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread;
use std::time::{Duration, Instant};

use ironpet_shell_core::wake_model::{self, MODEL};
use ironpet_shell_core::wake_word::{Action, Listener, Status};

use crate::voice_io::{Mic, MicEvent};
use crate::whisper::Whisper;

/// What Settings asks for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Command {
    /// The switch of "Hey <pet>" on the Voice page. The listener also runs for the companion phrase (`set_desktop_name`).
    SetEnabled(bool),
    /// "Try again" after the microphone or the model failed.
    Retry,
    /// The person approved the download that Settings showed with its size.
    Download,
    CancelDownload,
    DeleteModel,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ModelState {
    Missing,
    Downloading { done: u64 },
    Ready,
    Failed(String),
}

/// What Settings draws.
#[derive(Debug, Clone)]
pub struct Snapshot {
    pub status: Status,
    pub model: ModelState,
    /// The last text the model transcribed while waiting, matched or not. Only in memory: it is never saved, logged or sent.
    pub last_heard: Option<String>,
}

struct Shared {
    commands: Vec<Command>,
    snapshot: Snapshot,
    /// Set by the chat window: a spoken conversation is running.
    conversation: bool,
    /// Set by the desktop agent: desktop mode is on and holds the microphone.
    desktop_mode: bool,
    /// A spoken conversation started since the desktop agent last looked: true when the person's Spoken shortcut started it.
    conversation_started_by_user: Option<bool>,
    /// Desktop mode turned on and asks the chat to end its spoken conversation.
    end_conversation: bool,
    /// The phrase was heard. The text after it, for the chat to start with.
    woke: Option<String>,
    /// "Hey <companion>" was heard. The text after it, for the desktop agent.
    desktop_woke: Option<String>,
}

static SHARED: Mutex<Shared> = Mutex::new(Shared {
    commands: Vec::new(),
    snapshot: Snapshot { status: Status::Off, model: ModelState::Missing, last_heard: None },
    conversation: false,
    desktop_mode: false,
    conversation_started_by_user: None,
    end_conversation: false,
    woke: None,
    desktop_woke: None,
});

fn shared() -> MutexGuard<'static, Shared> {
    SHARED.lock().unwrap_or_else(|e| e.into_inner())
}

pub fn request(command: Command) {
    shared().commands.push(command);
    crate::signal::ring();
}

pub fn snapshot() -> Snapshot {
    shared().snapshot.clone()
}

/// The chat window tells the listener whether a spoken conversation is running, so the two never hold the microphone together.
pub fn set_conversation(active: bool) {
    shared().conversation = active;
    crate::signal::ring();
}

/// The desktop agent tells the listener whether desktop mode is on, so the two never hold the microphone together.
pub fn set_desktop_mode(active: bool) {
    shared().desktop_mode = active;
    crate::signal::ring();
}

/// The chat started a spoken conversation. The desktop agent turns desktop mode off for it. `by_user` is the Spoken shortcut, else the
/// wake phrase.
pub fn note_conversation_start(by_user: bool) {
    let mut s = shared();
    s.conversation_started_by_user = Some(by_user);
    s.end_conversation = false;
    drop(s);
    crate::signal::ring();
}

/// Whether a conversation started since the last call, and how.
pub fn take_conversation_start() -> Option<bool> {
    shared().conversation_started_by_user.take()
}

/// Desktop mode turned on: the chat ends the spoken conversation it runs.
pub fn request_end_conversation() {
    shared().end_conversation = true;
}

/// Whether desktop mode asked to end the conversation since the last call.
pub fn take_end_conversation() -> bool {
    std::mem::take(&mut shared().end_conversation)
}

/// A preview shows the Voice page with a sample of what the model heard, which no listener has produced.
#[cfg(feature = "previews")]
pub fn preview_heard(text: &str) {
    shared().snapshot.last_heard = Some(text.to_string());
}

/// Whether the phrase was heard and the chat has not taken it yet.
pub fn wake_pending() -> bool {
    shared().woke.is_some()
}

/// The phrase was heard since the last call: the words that came after it, which may be empty.
pub fn take_wake() -> Option<String> {
    shared().woke.take()
}

/// The words after "Hey <companion>" since the last call, for the desktop agent. The listener already listens for the phrase again.
pub fn take_desktop_wake() -> Option<String> {
    shared().desktop_woke.take()
}

enum Heard {
    Text(String),
    Failed(String),
}

enum DownloadEvent {
    Progress(u64),
    Done(Result<(), String>),
}

/// Lives in the main loop and is ticked from it.
pub struct Controller {
    listener: Listener,
    root: Option<PathBuf>,
    mic: Option<Mic>,
    to_model: Option<Sender<Vec<i16>>>,
    from_model: Option<Receiver<Heard>>,
    download: Option<(Receiver<DownloadEvent>, Arc<std::sync::atomic::AtomicBool>)>,
    model: ModelState,
    last_quiet_check: Instant,
    woke_at: Option<Instant>,
    pet_name: String,
    /// The pet's phrase is on (the Voice page's switch).
    pet_phrase: bool,
    /// The phrase of the desktop agent, when its wake word is on.
    desktop_name: Option<String>,
    enabled: bool,
}

/// The Mac's `WakeWordController.apply`: the microphone opens when the pet's phrase or the companion's phrase is on.
pub fn listening(pet_phrase: bool, desktop_name: Option<&str>) -> bool {
    pet_phrase || desktop_name.is_some_and(|n| !n.is_empty())
}

/// The phrases the listener matches: the pet's name only when its phrase is on, and the companion's name when that phrase is on.
pub fn phrases<'a>(pet_phrase: bool, pet_name: &'a str, desktop_name: Option<&'a str>) -> (Option<&'a str>, Option<&'a str>) {
    (pet_phrase.then_some(pet_name), desktop_name.filter(|n| !n.is_empty()))
}

impl Controller {
    pub fn new() -> Self {
        let root = wake_model::data_root();
        let ready = root.as_deref().is_some_and(|r| wake_model::is_ready(r, &MODEL));
        let mut listener = Listener::new();
        if ready {
            listener.model_ready(None);
        }
        Self {
            listener,
            root,
            mic: None,
            to_model: None,
            from_model: None,
            download: None,
            model: if ready { ModelState::Ready } else { ModelState::Missing },
            last_quiet_check: Instant::now(),
            woke_at: None,
            pet_name: String::new(),
            pet_phrase: false,
            desktop_name: None,
            enabled: false,
        }
    }

    /// Follows the saved setting at start.
    pub fn start(&mut self, enabled: bool, pet_name: &str) {
        self.pet_name = pet_name.to_string();
        if enabled {
            request(Command::SetEnabled(true));
        }
    }

    /// The companion's phrase, or `None` while its start phrase is off. Turning it on opens the microphone, as the Mac does.
    pub fn set_desktop_name(&mut self, name: Option<&str>) {
        let name = name.filter(|n| !n.is_empty());
        if self.desktop_name.as_deref() != name {
            self.desktop_name = name.map(String::from);
            self.apply();
        }
    }

    /// Opens or closes the listener for what is on now.
    fn apply(&mut self) {
        let on = listening(self.pet_phrase, self.desktop_name.as_deref());
        if on == self.enabled {
            return;
        }
        self.enabled = on;
        if !on {
            self.cancel_download();
        }
        let actions = self.listener.set_enabled(on, None);
        self.run(actions);
    }

    pub fn set_pet_name(&mut self, name: &str) {
        if self.pet_name != name {
            self.pet_name = name.to_string();
        }
    }

    /// Whether the controller has audio, a download or a transcription to pump. Only then does the main loop tick every few tens of
    /// milliseconds. Otherwise it ticks when a request, a conversation change or another wake-up arrives.
    pub fn needs_ticks(&self) -> bool {
        self.enabled
            || self.mic.is_some()
            || self.download.is_some()
            || self.from_model.is_some()
            || self.woke_at.is_some()
            || *self.listener.status() != Status::Off
    }

    /// One pass of the loop, every few tens of milliseconds while `needs_ticks`.
    pub fn tick(&mut self) {
        for command in std::mem::take(&mut shared().commands) {
            self.command(command);
        }
        self.pump_download();
        self.pump_mic();
        self.pump_model();
        // A wake the chat never took (no window could open) must not keep the microphone closed for ever.
        if self.woke_at.is_some_and(|at| at.elapsed() > Duration::from_secs(8)) {
            self.woke_at = None;
            let mut s = shared();
            if s.woke.take().is_some() {
                s.conversation = false;
            }
        }
        // A conversation from a shortcut or from the phrase owns the microphone. When it ends, listening resumes.
        let conversation = shared().conversation;
        let status = self.listener.status().clone();
        if conversation && status != Status::InConversation {
            let actions = self.listener.conversation_started();
            self.run(actions);
        } else if !conversation && status == Status::InConversation {
            let actions = self.listener.conversation_ended(None);
            self.run(actions);
        }
        let desktop_mode = shared().desktop_mode && !conversation;
        let status = self.listener.status().clone();
        if desktop_mode && status != Status::InDesktopMode {
            let actions = self.listener.desktop_mode_started();
            self.run(actions);
        } else if !desktop_mode && status == Status::InDesktopMode {
            let actions = self.listener.desktop_mode_ended(None);
            self.run(actions);
        }
        if self.last_quiet_check.elapsed() > Duration::from_secs(2) {
            self.last_quiet_check = Instant::now();
            let actions = self.listener.quiet_check(None);
            self.run(actions);
        }
        self.publish();
    }

    fn command(&mut self, command: Command) {
        match command {
            Command::SetEnabled(on) => {
                self.pet_phrase = on;
                self.apply();
            }
            Command::Retry => {
                let actions = self.listener.retry(None);
                self.run(actions);
            }
            Command::Download => {
                if self.enabled && self.download.is_none() && self.model != ModelState::Ready {
                    self.start_download();
                }
            }
            Command::CancelDownload => self.cancel_download(),
            Command::DeleteModel => {
                self.cancel_download();
                if let Some(root) = &self.root {
                    let _ = wake_model::delete(root, &MODEL);
                }
                self.model = ModelState::Missing;
                self.to_model = None;
                self.from_model = None;
                let actions = self.listener.model_gone();
                self.run(actions);
            }
        }
    }

    fn start_download(&mut self) {
        let Some(root) = self.root.clone() else {
            self.model = ModelState::Failed("The data folder is not known on this system.".into());
            return;
        };
        let (tx, rx) = channel();
        let cancel = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let flag = cancel.clone();
        self.model = ModelState::Downloading { done: 0 };
        thread::spawn(move || {
            let progress_tx = tx.clone();
            let result = wake_model::download(
                &root,
                &MODEL,
                MODEL.url,
                &mut |n| {
                    let _ = progress_tx.send(DownloadEvent::Progress(n));
                },
                &|| flag.load(std::sync::atomic::Ordering::Relaxed),
            );
            let _ = tx.send(DownloadEvent::Done(result));
        });
        self.download = Some((rx, cancel));
    }

    fn cancel_download(&mut self) {
        if let Some((_, cancel)) = self.download.take() {
            cancel.store(true, std::sync::atomic::Ordering::Relaxed);
            self.model = ModelState::Missing;
        }
    }

    fn pump_download(&mut self) {
        let Some((rx, _)) = &self.download else { return };
        let mut finished = None;
        while let Ok(event) = rx.try_recv() {
            match event {
                DownloadEvent::Progress(n) => self.model = ModelState::Downloading { done: n },
                DownloadEvent::Done(result) => finished = Some(result),
            }
        }
        if let Some(result) = finished {
            self.download = None;
            match result {
                Ok(()) => {
                    self.model = ModelState::Ready;
                    let actions = self.listener.model_ready(None);
                    self.run(actions);
                }
                Err(e) if e.contains("cancelled") => self.model = ModelState::Missing,
                Err(e) => self.model = ModelState::Failed(e),
            }
        }
    }

    fn pump_mic(&mut self) {
        let mut events = Vec::new();
        if let Some(mic) = &self.mic {
            while let Ok(event) = mic.events.try_recv() {
                events.push(event);
            }
        }
        for event in events {
            let actions = match event {
                MicEvent::Samples(samples) => self.listener.audio(&samples),
                MicEvent::Failed(message) => self.listener.mic_failed(&message),
            };
            self.run(actions);
        }
    }

    fn pump_model(&mut self) {
        let Some(rx) = &self.from_model else { return };
        let mut heard = Vec::new();
        while let Ok(item) = rx.try_recv() {
            heard.push(item);
        }
        for item in heard {
            let actions = match item {
                Heard::Text(text) => {
                    let (pet, desktop) = phrases(self.pet_phrase, &self.pet_name, self.desktop_name.as_deref());
                    self.listener.heard_for(&text, pet, desktop, None)
                }
                Heard::Failed(message) => self.listener.transcribe_failed(&message),
            };
            self.run(actions);
        }
    }

    fn run(&mut self, actions: Vec<Action>) {
        for action in actions {
            match action {
                Action::OpenMic => match Mic::start() {
                    Ok(mic) => {
                        self.mic = Some(mic);
                        self.listener.mic_started();
                    }
                    Err(e) => {
                        let follow = self.listener.mic_failed(&e);
                        self.run(follow);
                    }
                },
                Action::CloseMic => self.mic = None,
                Action::Transcribe(samples) => self.transcribe(samples),
                Action::DesktopWake { rest } => shared().desktop_woke = Some(rest),
                Action::Wake { rest } => {
                    // The conversation belongs to the chat from here. The chat clears the flag when it ends.
                    let mut s = shared();
                    s.woke = Some(rest);
                    s.conversation = true;
                    self.woke_at = Some(Instant::now());
                }
            }
        }
    }

    /// Hands an utterance to the model thread, which loads the model on the first one.
    fn transcribe(&mut self, samples: Vec<i16>) {
        if self.to_model.is_none() {
            let Some(root) = self.root.clone() else { return };
            let (tx, rx) = channel::<Vec<i16>>();
            let (back_tx, back_rx) = channel();
            thread::spawn(move || {
                let mut whisper = match Whisper::load(&wake_model::model_path(&root, &MODEL)) {
                    Ok(w) => w,
                    Err(e) => {
                        let _ = back_tx.send(Heard::Failed(e));
                        return;
                    }
                };
                while let Ok(samples) = rx.recv() {
                    let item = match whisper.transcribe(&samples) {
                        Ok(text) => Heard::Text(text),
                        Err(e) => Heard::Failed(e),
                    };
                    if back_tx.send(item).is_err() {
                        return;
                    }
                }
            });
            self.to_model = Some(tx);
            self.from_model = Some(back_rx);
        }
        if let Some(tx) = &self.to_model {
            if tx.send(samples).is_err() {
                self.to_model = None;
                let follow = self.listener.transcribe_failed("The speech model stopped.");
                self.run(follow);
            }
        }
    }

    fn publish(&mut self) {
        let snapshot = self.current();
        shared().snapshot = snapshot;
    }

    /// What Settings draws now. The listener keeps the last heard text, so a tick never resets it.
    fn current(&self) -> Snapshot {
        Snapshot {
            status: self.listener.status().clone(),
            model: self.model.clone(),
            last_heard: self.listener.last_heard().map(String::from),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_listener_opens_for_the_pet_phrase_or_the_companion_phrase() {
        assert!(!listening(false, None));
        assert!(!listening(false, Some("")));
        assert!(listening(true, None));
        assert!(listening(false, Some("Flame")));
        assert!(listening(true, Some("Flame")));
    }

    #[test]
    fn the_pet_name_is_passed_only_when_its_phrase_is_on() {
        assert_eq!(phrases(false, "Ghost", Some("Flame")), (None, Some("Flame")));
        assert_eq!(phrases(true, "Ghost", Some("Flame")), (Some("Ghost"), Some("Flame")));
        assert_eq!(phrases(true, "Ghost", None), (Some("Ghost"), None));
    }

    #[test]
    fn with_only_the_companion_phrase_on_hey_pet_does_not_start_a_conversation() {
        let mut controller = Controller::new();
        controller.pet_name = "Ghost".into();
        controller.set_desktop_name(Some("Flame"));
        assert!(controller.enabled);
        controller.listener.model_ready(None);
        controller.listener.mic_started();
        let (pet, desktop) = phrases(controller.pet_phrase, &controller.pet_name, controller.desktop_name.as_deref());
        let actions = controller.listener.heard_for("hey ghost open my tasks", pet, desktop, None);
        assert_eq!(actions, vec![]);
        let actions = controller.listener.heard_for("hey flame open my calendar", pet, desktop, None);
        assert!(actions.contains(&Action::DesktopWake { rest: "open my calendar".into() }), "{actions:?}");
    }

    #[test]
    fn turning_both_phrases_off_closes_the_listener() {
        let mut controller = Controller::new();
        controller.set_desktop_name(Some("Flame"));
        assert!(controller.enabled);
        controller.set_desktop_name(None);
        assert!(!controller.enabled);
        assert_eq!(*controller.listener.status(), Status::Off);
    }

    #[test]
    fn the_text_the_model_heard_reaches_the_snapshot_whether_or_not_it_woke_the_pet() {
        let mut controller = Controller::new();
        controller.pet_name = "Ghost".into();
        let actions = controller.listener.set_enabled(true, None);
        drop(actions);
        controller.listener.model_ready(None);
        controller.listener.mic_started();
        assert_eq!(*controller.listener.status(), Status::Waiting);
        assert_eq!(controller.current().last_heard, None);
        let (tx, rx) = channel();
        controller.from_model = Some(rx);
        tx.send(Heard::Text("remember the milk".into())).unwrap();
        controller.pump_model();
        assert_eq!(controller.current().last_heard.as_deref(), Some("remember the milk"));
        // The snapshot is built from the listener each tick, so a later tick keeps the text.
        assert_eq!(controller.current().last_heard.as_deref(), Some("remember the milk"));
    }
}
