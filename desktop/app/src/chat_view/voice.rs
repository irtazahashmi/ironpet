//! The chat's voice buttons: a microphone that dictates into the input and the spoken reply. The rules (frames, the state machine,
//! which reply is read) are in `ironpet_shell_core::voice`, and the sockets in `voice_link`. This file wires them to the microphone
//! and the speaker and to the view.

use std::time::{Duration, Instant};

use gpui::{div, prelude::*, px, rgb, Context, MouseButton, SharedString};
use ironpet_shell_core::voice::{Action, Dictation, Phase, Speech, SpeechAction, SpokenReplies, VoiceSettings};
use ironpet_shell_core::voice_link::{Incoming, Outgoing, VoiceLink};

use super::ChatView;
use crate::ui;
use crate::voice_io::{Mic, MicEvent, Speaker};

/// How long the host may take to answer a finished recording.
const TRANSCRIBE_LIMIT: Duration = Duration::from_secs(120);

pub(super) struct VoiceState {
    settings: VoiceSettings,
    dictation: Dictation,
    speech: Speech,
    replies: SpokenReplies,
    /// The text a transcript put in the input, to tell a dictated message from a typed one when it is sent.
    transcript: Option<String>,
    link: Option<VoiceLink>,
    connected: bool,
    /// Queued until the socket opens.
    outbox: Vec<Outgoing>,
    mic: Option<Mic>,
    speaker: Option<Speaker>,
    pumping: bool,
    transcribing_since: Option<Instant>,
    /// Why a reply could not be read aloud, shown until the next press.
    speech_note: Option<String>,
}

impl VoiceState {
    pub(super) fn new() -> Self {
        Self {
            settings: VoiceSettings { enabled: None, hold_to_talk: true, speech: false },
            dictation: Dictation::new(true),
            speech: Speech::new(),
            replies: SpokenReplies::new(),
            transcript: None,
            link: None,
            connected: false,
            outbox: Vec::new(),
            mic: None,
            speaker: None,
            pumping: false,
            transcribing_since: None,
            speech_note: None,
        }
    }

    pub(super) fn dictation_busy(&self) -> bool {
        self.dictation.busy()
    }

    fn reading(&self) -> bool {
        self.speech.speaking() || self.speaker.as_ref().is_some_and(Speaker::playing)
    }

    /// The line above the composer for voice, or none.
    pub(super) fn status(&self) -> Option<String> {
        let dictation = self.dictation.status();
        if !dictation.is_empty() {
            return Some(dictation);
        }
        if self.reading() {
            return Some("Reading the reply aloud.".into());
        }
        self.speech_note.clone()
    }

    #[cfg(feature = "previews")]
    pub(super) fn preview_recording(&mut self) {
        self.dictation.press("preview".into());
        self.dictation.connected();
        // 7.4 seconds of audio.
        self.dictation.audio(&vec![0i16; 16_000 * 7 + 6_400]);
    }

    #[cfg(feature = "previews")]
    pub(super) fn preview_unavailable(&mut self) {
        self.dictation.refuse("Voice is not available on this host.".into());
    }
}

impl ChatView {
    /// Reads the voice settings of the host: whether the button holds or toggles, and whether replies can be read aloud.
    pub(super) fn load_voice_settings(&mut self, cx: &mut Context<Self>) {
        self.on_host(
            cx,
            |client| client.settings().ok().map(|s| VoiceSettings::from_json(&s)),
            |this, settings, _| {
                if let Some(settings) = settings {
                    this.voice.dictation.set_hold_to_talk(settings.hold_to_talk);
                    this.voice.settings = settings;
                }
            },
        );
    }

    /// The voice note shortcut went down or up while the window was open or opening. It does what the microphone button does. The
    /// spoken message shortcut starts the same recording until the conversation loop is in.
    pub(super) fn take_voice_presses(&mut self, cx: &mut Context<Self>) {
        let presses = self.state.update(cx, |s, _| std::mem::take(&mut s.voice_presses));
        for press in presses {
            if press.down {
                self.mic_down(cx);
            } else {
                self.mic_up(cx);
            }
        }
    }

    pub(super) fn mic_down(&mut self, cx: &mut Context<Self>) {
        if self.voice.dictation.busy() {
            // A second press: toggle mode stops, hold mode ignores it.
            let actions = self.voice.dictation.press(String::new());
            self.run_actions(actions, cx);
            cx.notify();
            return;
        }
        self.load_voice_settings(cx);
        if let Some(reason) = self.voice.settings.unavailable_reason() {
            self.voice.dictation.refuse(reason.into());
            cx.notify();
            return;
        }
        // A press that finds the reply being read cuts it off first.
        self.stop_reading(cx);
        self.voice.speech_note = None;
        let actions = self.voice.dictation.press(new_stream_id());
        self.run_actions(actions, cx);
        cx.notify();
    }

    pub(super) fn mic_up(&mut self, cx: &mut Context<Self>) {
        let actions = self.voice.dictation.release();
        self.run_actions(actions, cx);
        cx.notify();
    }

    /// Esc while recording.
    #[allow(dead_code)]
    pub(super) fn cancel_dictation(&mut self, cx: &mut Context<Self>) {
        let actions = self.voice.dictation.cancel();
        self.run_actions(actions, cx);
        cx.notify();
    }

    pub(super) fn stop_reading(&mut self, cx: &mut Context<Self>) {
        let actions = self.voice.speech.stop();
        self.run_speech(actions, cx);
        if let Some(speaker) = &self.voice.speaker {
            speaker.stop();
        }
    }

    /// A message is being sent: when it came from the microphone, its reply is read once the turn ends.
    pub(super) fn voice_sent(&mut self, text: &str, cx: &mut Context<Self>) {
        let dictated = self.voice.transcript.take().is_some_and(|t| text.contains(&t));
        if dictated {
            self.voice.replies.dictated();
        }
        let items = self.state.read(cx).chat.items().to_vec();
        self.voice.replies.sent(&items);
    }

    /// The chat changed: the reply to a dictated message may be complete.
    pub(super) fn voice_chat_changed(&mut self, cx: &mut Context<Self>) {
        let reply = {
            let state = self.state.read(cx);
            self.voice.replies.reply(state.chat.items(), state.chat.running(), self.voice.settings.speech)
        };
        if let Some(item) = reply {
            let actions = self.voice.speech.speak(&item);
            self.run_speech(actions, cx);
        }
    }

    fn run_actions(&mut self, actions: Vec<Action>, cx: &mut Context<Self>) {
        let mut queue = std::collections::VecDeque::from(actions);
        while let Some(action) = queue.pop_front() {
            match action {
                Action::StartMic => match Mic::start() {
                    Ok(mic) => self.voice.mic = Some(mic),
                    Err(e) => queue.extend(self.voice.dictation.mic_failed(e)),
                },
                Action::StopMic => self.voice.mic = None,
                Action::Connect => {
                    if self.voice.connected {
                        queue.extend(self.voice.dictation.connected());
                    } else {
                        self.ensure_link(cx);
                    }
                }
                Action::Send(text) => self.send_out(Outgoing::Text(text)),
                Action::SendBinary(bytes) => self.send_out(Outgoing::Binary(bytes)),
                Action::Insert(text) => self.insert_transcript(&text, cx),
            }
        }
        self.ensure_pump(cx);
    }

    fn run_speech(&mut self, actions: Vec<SpeechAction>, cx: &mut Context<Self>) {
        for action in actions {
            match action {
                SpeechAction::Send(text) => {
                    self.ensure_link(cx);
                    self.send_out(Outgoing::Text(text));
                }
                SpeechAction::Play(wav) => {
                    if self.voice.speaker.is_none() {
                        match Speaker::open() {
                            Ok(speaker) => self.voice.speaker = Some(speaker),
                            Err(e) => {
                                self.voice.speech_note = Some(e);
                                let stop = self.voice.speech.stop();
                                self.run_speech(stop, cx);
                                continue;
                            }
                        }
                    }
                    if let Some(Err(e)) = self.voice.speaker.as_ref().map(|s| s.play(&wav)) {
                        self.voice.speech_note = Some(e);
                    }
                }
                SpeechAction::ClearPlayback => {
                    if let Some(speaker) = &self.voice.speaker {
                        speaker.stop();
                    }
                }
            }
        }
        self.ensure_pump(cx);
    }

    fn send_out(&mut self, out: Outgoing) {
        match (&self.voice.link, self.voice.connected) {
            (Some(link), true) => {
                let _ = link.outgoing.send(out);
            }
            (Some(_), false) => self.voice.outbox.push(out),
            // The link is gone. What was queued for it is dropped, as the person has already been told.
            (None, _) => {}
        }
    }

    fn ensure_link(&mut self, cx: &mut Context<Self>) {
        if self.voice.link.is_some() {
            return;
        }
        let Some(setup) = self.state.read(cx).setup.clone() else {
            let actions = self.voice.dictation.connect_failed("Not paired with a host.".into());
            self.run_actions(actions, cx);
            return;
        };
        self.voice.link = Some(VoiceLink::open(setup.client.base_url(), setup.client.token()));
        self.voice.connected = false;
    }

    fn drop_link(&mut self) {
        if let Some(link) = self.voice.link.take() {
            let _ = link.outgoing.send(Outgoing::Close);
        }
        self.voice.connected = false;
        self.voice.outbox.clear();
    }

    fn insert_transcript(&mut self, text: &str, cx: &mut Context<Self>) {
        self.input.update(cx, |input, cx| {
            let existing = input.text().trim_end().to_string();
            let joined = if existing.is_empty() { text.to_string() } else { format!("{existing} {text}") };
            input.set_text(&joined, cx);
        });
        self.voice.transcript = Some(text.to_string());
    }

    fn ensure_pump(&mut self, cx: &mut Context<Self>) {
        if self.voice.pumping {
            return;
        }
        self.voice.pumping = true;
        cx.spawn(async move |this, cx| loop {
            cx.background_executor().timer(Duration::from_millis(30)).await;
            let keep = this.update(cx, |this, cx| {
                let keep = this.pump_once(cx);
                if !keep {
                    this.voice.pumping = false;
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

    /// Moves what the microphone and the socket produced into the state machines. False when nothing is left to watch.
    fn pump_once(&mut self, cx: &mut Context<Self>) -> bool {
        let mut mic_events = Vec::new();
        if let Some(mic) = &self.voice.mic {
            while let Ok(event) = mic.events.try_recv() {
                mic_events.push(event);
            }
        }
        for event in mic_events {
            let actions = match event {
                MicEvent::Samples(samples) => self.voice.dictation.audio(&samples),
                MicEvent::Failed(message) => self.voice.dictation.mic_failed(message),
            };
            self.run_actions(actions, cx);
        }
        let mut incoming = Vec::new();
        if let Some(link) = &self.voice.link {
            while let Ok(event) = link.incoming.try_recv() {
                incoming.push(event);
            }
        }
        for event in incoming {
            match event {
                Incoming::Connected => {
                    self.voice.connected = true;
                    if let Some(link) = &self.voice.link {
                        for out in self.voice.outbox.drain(..) {
                            let _ = link.outgoing.send(out);
                        }
                    }
                    let actions = self.voice.dictation.connected();
                    self.run_actions(actions, cx);
                }
                Incoming::Failed(message) => {
                    self.voice.link = None;
                    self.voice.connected = false;
                    self.voice.outbox.clear();
                    if self.voice.speech.speaking() {
                        self.voice.speech_note = Some(message.clone());
                    }
                    self.voice.speech.closed();
                    let actions = self.voice.dictation.connect_failed(message);
                    self.run_actions(actions, cx);
                }
                Incoming::Message(message) => {
                    let actions = self.voice.dictation.message(&message);
                    self.run_actions(actions, cx);
                    let actions = self.voice.speech.message(&message);
                    self.run_speech(actions, cx);
                    if let Some(note) = self.voice.speech.error() {
                        self.voice.speech_note = Some(note.to_string());
                        self.voice.speech.clear_error();
                    }
                }
                Incoming::Binary(bytes) => {
                    let actions = self.voice.speech.binary(&bytes);
                    self.run_speech(actions, cx);
                }
                Incoming::Closed(why) => {
                    self.voice.link = None;
                    self.voice.connected = false;
                    self.voice.outbox.clear();
                    self.voice.speech.closed();
                    let actions = self.voice.dictation.closed(why);
                    self.run_actions(actions, cx);
                }
            }
        }
        if self.voice.dictation.phase() == &Phase::Transcribing {
            let since = *self.voice.transcribing_since.get_or_insert_with(Instant::now);
            if since.elapsed() > TRANSCRIBE_LIMIT {
                let actions = self.voice.dictation.closed(Some("The host took too long to answer.".into()));
                self.run_actions(actions, cx);
            }
        } else {
            self.voice.transcribing_since = None;
        }
        // The socket is kept only while a dictation or a reply needs it.
        if self.voice.link.is_some() && !self.voice.dictation.busy() && !self.voice.speech.speaking() && self.voice.outbox.is_empty() {
            self.drop_link();
        }
        self.voice.mic.is_some() || self.voice.link.is_some() || self.voice.dictation.busy() || self.voice.reading()
    }

    /// The microphone button, or the stop button while a reply is read aloud.
    pub(super) fn voice_button(&self, cx: &mut Context<Self>) -> gpui::AnyElement {
        let p = ui::palette();
        let reading = self.voice.reading() && !self.voice.dictation.busy();
        let recording = self.voice.dictation.recording();
        let waiting = self.voice.dictation.phase() == &Phase::Transcribing;
        let off = self.voice.settings.unavailable_reason().is_some();
        let failed = matches!(self.voice.dictation.phase(), Phase::Error(_));
        // The Mac shows no microphone while voice is off. It appears once voice is set up, or while it is working.
        if (off || self.voice.settings.enabled != Some(true)) && !recording && !reading && !failed && !waiting {
            return div().into_any_element();
        }
        let (background, colour) = if recording {
            (p.bad, p.on_accent)
        } else if failed {
            (p.field_bg, p.bad)
        } else {
            (p.field_bg, p.muted)
        };
        let base = div()
            .id("voice")
            .flex_none()
            .size(px(28.0))
            .flex()
            .items_center()
            .justify_center()
            .rounded_full()
            .bg(rgb(background))
            .opacity(if off || waiting { 0.5 } else { 1.0 })
            .cursor_pointer();
        if reading {
            return base
                .text_color(rgb(p.muted))
                .child(SharedString::from("\u{25A0}"))
                .on_click(cx.listener(|this, _, _, cx| this.stop_reading(cx)))
                .into_any_element();
        }
        base.hover(|s| s.bg(rgb(ui::palette().field_hover)))
            .child(gpui::svg().path("icons/microphone.svg").size(px(16.0)).text_color(rgb(colour)))
            // The press and the release are separate: hold to talk records between them.
            .on_mouse_down(MouseButton::Left, cx.listener(|this, _, _, cx| {
                cx.stop_propagation();
                this.mic_down(cx);
            }))
            .on_mouse_up(MouseButton::Left, cx.listener(|this, _, _, cx| this.mic_up(cx)))
            .on_mouse_up_out(MouseButton::Left, cx.listener(|this, _, _, cx| this.mic_up(cx)))
            .into_any_element()
    }
}

/// The id of one stream, which the host echoes in the transcript.
pub(super) fn new_stream_id() -> String {
    ironpet_shell_core::chat::new_client_id()
}
