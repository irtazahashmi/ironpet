//! Dictation into any app: the Dictation shortcut records through the microphone, the host transcribes, and the text is typed where
//! the cursor is. It has no window, so the app that has the focus keeps it. The rules are the chat microphone's (`voice::Dictation`).

use std::time::{Duration, Instant};

use gpui::{App, AppContext, Context, Entity};
use ironpet_shell_core::shortcuts::Press;
use ironpet_shell_core::voice::{Action, Dictation, Phase, VoiceSettings};
use ironpet_shell_core::voice_link::{Incoming, Outgoing, VoiceLink};

use crate::paste::{type_text, Typed};
use crate::state::AppState;
use crate::voice_io::{Mic, MicEvent};

const TRANSCRIBE_LIMIT: Duration = Duration::from_secs(120);

/// What the bar shows.
#[derive(Debug, Clone, PartialEq)]
pub enum Bar {
    Hidden,
    /// Recording, with the loudness of the last moments, newest last.
    Listening(Vec<f32>),
    Transcribing,
    /// A refusal or a note, such as "The text is on the clipboard".
    Note(String),
}

pub struct Dictator {
    levels: std::collections::VecDeque<f32>,
    note_until: Option<Instant>,
    state: Entity<AppState>,
    dictation: Dictation,
    link: Option<VoiceLink>,
    connected: bool,
    outbox: Vec<Outgoing>,
    mic: Option<Mic>,
    pumping: bool,
    since: Option<Instant>,
    /// The line to show the person, or None while idle. The app reads it for its notice.
    pub note: Option<String>,
}

impl Dictator {
    pub fn new(state: Entity<AppState>) -> Self {
        Self { levels: Default::default(), note_until: None, state, dictation: Dictation::new(true), link: None, connected: false, outbox: Vec::new(), mic: None, pumping: false, since: None, note: None }
    }

    /// What the bar shows now.
    pub fn bar(&self) -> Bar {
        match self.dictation.phase() {
            Phase::Connecting | Phase::Recording => Bar::Listening(self.levels.iter().copied().collect()),
            Phase::Transcribing => Bar::Transcribing,
            _ => match &self.note {
                Some(note) if self.note_until.is_some_and(|t| t > Instant::now()) => Bar::Note(note.clone()),
                _ => Bar::Hidden,
            },
        }
    }

    /// The close button: drops the recording and sends nothing to transcribe.
    pub fn cancel(&mut self, cx: &mut Context<Self>) {
        let actions = self.dictation.cancel();
        self.note = None;
        self.note_until = None;
        self.run(actions, cx);
        cx.notify();
    }

    /// The shortcut went down or up. Hold to talk records between them, and without it a second press stops.
    pub fn press(&mut self, press: Press, cx: &mut Context<Self>) {
        if press.down {
            if self.dictation.busy() {
                let actions = self.dictation.press(String::new());
                self.run(actions, cx);
                return;
            }
            let Some(setup) = self.state.read(cx).setup.clone() else { return };
            // The host says whether voice is on and whether the key holds.
            let settings = setup.client.settings().ok().map(|s| VoiceSettings::from_json(&s));
            if let Some(settings) = &settings {
                self.dictation.set_hold_to_talk(settings.hold_to_talk);
                if let Some(reason) = settings.unavailable_reason() {
                    self.note = Some(reason.to_string());
                    self.note_until = Some(Instant::now() + Duration::from_secs(5));
                    cx.notify();
                    return;
                }
            }
            self.note = Some("Listening".into());
            let actions = self.dictation.press(ironpet_shell_core::chat::new_client_id());
            self.run(actions, cx);
        } else {
            let actions = self.dictation.release();
            self.run(actions, cx);
        }
        cx.notify();
    }

    fn run(&mut self, actions: Vec<Action>, cx: &mut Context<Self>) {
        let mut queue = std::collections::VecDeque::from(actions);
        while let Some(action) = queue.pop_front() {
            match action {
                Action::StartMic => match Mic::start() {
                    Ok(mic) => self.mic = Some(mic),
                    Err(e) => queue.extend(self.dictation.mic_failed(e)),
                },
                Action::StopMic => self.mic = None,
                Action::Connect => {
                    if self.connected {
                        queue.extend(self.dictation.connected());
                    } else {
                        self.ensure_link(cx);
                    }
                }
                Action::Send(text) => self.send(Outgoing::Text(text)),
                Action::SendBinary(bytes) => self.send(Outgoing::Binary(bytes)),
                Action::Insert(text) => {
                    self.note = None;
                    let typed = type_text(&text, cx);
                    if typed == Typed::OnClipboard {
                        self.note = Some("The text is on the clipboard. Paste it where you want it.".into());
                        self.note_until = Some(Instant::now() + Duration::from_secs(5));
                    }
                }
            }
        }
        self.sync_note();
        self.ensure_pump(cx);
    }

    /// A refusal of the state machine shows as the note.
    fn sync_note(&mut self) {
        if let Phase::Error(message) = self.dictation.phase() {
            self.note = Some(message.clone());
            self.note_until = Some(Instant::now() + Duration::from_secs(5));
        }
    }

    fn send(&mut self, out: Outgoing) {
        match (&self.link, self.connected) {
            (Some(link), true) => {
                let _ = link.outgoing.send(out);
            }
            (Some(_), false) => self.outbox.push(out),
            (None, _) => {}
        }
    }

    fn ensure_link(&mut self, cx: &mut Context<Self>) {
        if self.link.is_some() {
            return;
        }
        let Some(setup) = self.state.read(cx).setup.clone() else {
            let actions = self.dictation.connect_failed("Not paired with a host.".into());
            self.run(actions, cx);
            return;
        };
        self.link = Some(VoiceLink::open(setup.client.base_url(), setup.client.token()));
        self.connected = false;
    }

    fn ensure_pump(&mut self, cx: &mut Context<Self>) {
        if self.pumping {
            return;
        }
        self.pumping = true;
        cx.spawn(async move |this, cx| loop {
            cx.background_executor().timer(Duration::from_millis(30)).await;
            let keep = this.update(cx, |this, cx| {
                let keep = this.pump(cx);
                if !keep {
                    this.pumping = false;
                }
                cx.notify();
                keep
            });
            if !matches!(keep, Ok(true)) {
                break;
            }
        })
        .detach();
    }

    fn pump(&mut self, cx: &mut Context<Self>) -> bool {
        let mut mic_events = Vec::new();
        if let Some(mic) = &self.mic {
            while let Ok(event) = mic.events.try_recv() {
                mic_events.push(event);
            }
        }
        for event in mic_events {
            let actions = match event {
                MicEvent::Samples(samples) => {
                    self.levels.push_back(ironpet_shell_core::turn_detector::level(&samples));
                    while self.levels.len() > crate::pill::DOTS {
                        self.levels.pop_front();
                    }
                    self.dictation.audio(&samples)
                }
                MicEvent::Failed(message) => self.dictation.mic_failed(message),
            };
            self.run(actions, cx);
        }
        let mut incoming = Vec::new();
        if let Some(link) = &self.link {
            while let Ok(event) = link.incoming.try_recv() {
                incoming.push(event);
            }
        }
        for event in incoming {
            let actions = match event {
                Incoming::Connected => {
                    self.connected = true;
                    if let Some(link) = &self.link {
                        for out in self.outbox.drain(..) {
                            let _ = link.outgoing.send(out);
                        }
                    }
                    self.dictation.connected()
                }
                Incoming::Failed(message) => {
                    self.link = None;
                    self.connected = false;
                    self.outbox.clear();
                    self.dictation.connect_failed(message)
                }
                Incoming::Message(message) => self.dictation.message(&message),
                Incoming::Binary(_) => Vec::new(),
                Incoming::Closed(why) => {
                    self.link = None;
                    self.connected = false;
                    self.outbox.clear();
                    self.dictation.closed(why)
                }
            };
            self.run(actions, cx);
        }
        if self.dictation.phase() == &Phase::Transcribing {
            let since = *self.since.get_or_insert_with(Instant::now);
            if since.elapsed() > TRANSCRIBE_LIMIT {
                let actions = self.dictation.closed(Some("The host took too long to answer.".into()));
                self.run(actions, cx);
            }
        } else {
            self.since = None;
        }
        if self.link.is_some() && !self.dictation.busy() && self.outbox.is_empty() {
            if let Some(link) = self.link.take() {
                let _ = link.outgoing.send(Outgoing::Close);
            }
            self.connected = false;
        }
        self.mic.is_some() || self.link.is_some() || self.dictation.busy()
    }
}

/// Makes the entity at start.
pub fn make(state: &Entity<AppState>, cx: &mut App) -> Entity<Dictator> {
    cx.new(|_| Dictator::new(state.clone()))
}
