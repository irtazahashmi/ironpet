//! The chat's voice buttons: a microphone that dictates into the input and the spoken reply. The rules (frames, the state machine,
//! which reply is read) are in `ironpet_shell_core::voice`, and the sockets in `voice_link`. This file wires them to the microphone
//! and the speaker and to the view.

use std::time::{Duration, Instant};

use gpui::{div, prelude::*, px, rgb, Context, MouseButton, SharedString};
use ironpet_shell_core::job_updates::JobUpdates;
use ironpet_shell_core::shortcuts::{Press, Shortcut};
use ironpet_shell_core::spoken::{Pill, SpokenConversation, Step};
use ironpet_shell_core::turn_detector;
use ironpet_shell_core::voice::{Action, Dictation, Phase, Speech, SpeechAction, SpokenReplies, VoiceSettings};
use ironpet_shell_core::voice_link::{Incoming, Outgoing, VoiceLink};
use ironpet_shell_core::wispr::{self, Bridge};

use super::ChatView;
use crate::ui;
use crate::voice_io::{Mic, MicEvent, Speaker};

/// How long the host may take to answer a finished recording.
const TRANSCRIBE_LIMIT: Duration = Duration::from_secs(120);

/// The bars of a recording, newest last: 25 a second, each the loudest moment of its 40 ms, falling slower than the voice.
#[derive(Default)]
struct Waveform {
    bars: std::collections::VecDeque<f32>,
    peak: f32,
    samples: usize,
}

impl Waveform {
    const BAR_SAMPLES: usize = 16_000 / 25;
    const KEPT: usize = 400;

    fn push(&mut self, mut samples: &[i16]) {
        while !samples.is_empty() {
            let (now, rest) = samples.split_at(samples.len().min(Self::BAR_SAMPLES - self.samples));
            samples = rest;
            self.peak = self.peak.max(turn_detector::level(now));
            self.samples += now.len();
            if self.samples == Self::BAR_SAMPLES {
                let bar = self.peak.max(self.bars.back().copied().unwrap_or(0.0) * 0.7);
                self.bars.push_back(bar);
                if self.bars.len() > Self::KEPT {
                    self.bars.pop_front();
                }
                (self.peak, self.samples) = (0.0, 0);
            }
        }
    }
}

/// How opaque a bar is at `x` points from the left edge of a bar area `room` points wide: the left third fades out, never fully.
fn bar_fade(x: f32, room: f32) -> f32 {
    (x / (room * 0.35)).clamp(0.15, 1.0)
}

/// The clock beside the bars: the time so far and the 5:00 the recording ends at.
fn clock_text(seconds: u32) -> String {
    let limit = ironpet_shell_core::voice::MAX_FRAMES / 10;
    let seconds = seconds.min(limit);
    format!("{}:{:02} / {}:{:02}", seconds / 60, seconds % 60, limit / 60, limit % 60)
}

pub(super) struct VoiceState {
    waveform: Waveform,
    jobs: JobUpdates,
    conversation: Option<SpokenConversation>,
    /// Esc anywhere on the computer ends the conversation, as the Mac's global Esc does.
    esc: Option<ironpet_shell_core::spoken::KeyEdge>,
    /// The key of the `listening.cancelSpokenMessage` row, read from the settings with the other voice settings.
    cancel_key: ironpet_shell_core::watched_key::Choice,
    wispr: Bridge,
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
    /// A message shown as being read, for the previews.
    #[cfg(feature = "previews")]
    pub(super) preview_reading: Option<String>,
}

impl VoiceState {
    pub(super) fn new() -> Self {
        Self {
            waveform: Waveform::default(),
            conversation: None,
            esc: None,
            cancel_key: Default::default(),
            wispr: Bridge::new(),
        jobs: JobUpdates::new(),
            settings: VoiceSettings { enabled: None, hold_to_talk: true, speech: false, speak_job_updates: true },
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
            #[cfg(feature = "previews")]
            preview_reading: None,
        }
    }

    /// Whether the host can read a reply aloud, which is what the Mac calls `speech.canSpeak`.
    pub(super) fn can_speak(&self) -> bool {
        self.settings.speech
    }

    #[cfg(test)]
    pub(super) fn set_speech_for_test(&mut self, on: bool, link: Option<VoiceLink>) {
        self.settings.speech = on;
        self.connected = link.is_some();
        self.link = link;
    }

    pub(super) fn in_conversation(&self) -> bool {
        self.conversation.is_some()
    }

    pub(super) fn dictation_busy(&self) -> bool {
        self.dictation.busy()
    }

    fn reading(&self) -> bool {
        self.speech.speaking() || self.audio_left()
    }

    /// Audio of a reply is still queued or playing, though the host has sent all of it.
    fn audio_left(&self) -> bool {
        self.speaker.as_ref().is_some_and(Speaker::playing)
    }

    /// The id of the message being read now, for its button.
    pub(super) fn reading_item(&self) -> Option<String> {
        #[cfg(feature = "previews")]
        if let Some(item) = &self.preview_reading {
            return Some(item.clone());
        }
        self.speech.reading(self.audio_left()).map(str::to_string)
    }

    /// The line above the composer for voice, or none.
    pub(super) fn status(&self) -> Option<String> {
        // The bar in the message field says it while a recording is on.
        let dictation = if self.dictation.busy() { String::new() } else { self.dictation.status() };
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
        for ix in 0..180u32 {
            self.waveform.bars.push_back(0.2 + 0.7 * (ix as f32 * 0.37).sin().abs() * (ix as f32 * 0.11).cos().abs());
        }
    }

    /// Speech is set up, and `reading` (when given) is the message shown as being read.
    #[cfg(feature = "previews")]
    pub(super) fn preview_speech(&mut self, reading: Option<&str>) {
        self.settings.speech = true;
        self.preview_reading = reading.map(str::to_string);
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
            |client| {
                client.settings().ok().map(|s| {
                    (VoiceSettings::from_json(&s), ironpet_shell_core::watched_key::from_settings(&s, ironpet_shell_core::watched_key::SPOKEN_ID))
                })
            },
            |this, settings, _| {
                if let Some((settings, cancel_key)) = settings {
                    this.voice.cancel_key = cancel_key;
                    // A conversation ends each message by itself, so the button's hold setting must not turn it back on.
                    if this.voice.conversation.is_none() {
                        this.voice.dictation.set_hold_to_talk(settings.hold_to_talk);
                    }
                    this.voice.settings = settings;
                }
            },
        );
    }

    /// The voice note shortcut went down or up while the window was open or opening. It does what the microphone button does. The
    /// spoken message shortcut starts the same recording until the conversation loop is in.
    pub(super) fn take_voice_presses(&mut self, cx: &mut Context<Self>) {
        if let Some(rest) = crate::wake::take_wake() {
            self.start_conversation_with(Some(rest), false, cx);
        }
        let presses = self.state.update(cx, |s, _| std::mem::take(&mut s.voice_presses));
        for press in presses {
            self.take_press(press, cx);
        }
    }

    fn take_press(&mut self, press: Press, cx: &mut Context<Self>) {
        match (press.shortcut, press.down) {
            (Shortcut::Voice, true) => self.mic_down(cx),
            (Shortcut::Voice, false) => self.mic_up(cx),
            (Shortcut::Spoken, true) => {
                if self.voice.conversation.is_some() {
                    self.end_conversation(cx);
                } else {
                    self.start_conversation(cx);
                }
            }
            _ => {}
        }
    }

    /// Reads when a message ends and when listening stops, from the host, and starts the first turn.
    fn start_conversation(&mut self, cx: &mut Context<Self>) {
        self.start_conversation_with(None, true, cx);
    }

    /// Starts the conversation. With `first` (what came after "Hey <pet name>" in the same breath) that text is the first message;
    /// without it the microphone opens for one.
    fn start_conversation_with(&mut self, first: Option<String>, by_user: bool, cx: &mut Context<Self>) {
        let Some(setup) = self.state.read(cx).setup.clone() else { return };
        // Desktop mode turns off, so the two never use the microphone together.
        crate::wake::note_conversation_start(by_user);
        let settings = setup.client.settings().ok();
        let number = |key: &str, default: f64| settings.as_ref().and_then(|s| s.get("voiceMode")?.get(key)?.as_f64()).unwrap_or(default);
        if let Some(settings) = settings.as_ref() {
            self.voice.cancel_key = ironpet_shell_core::watched_key::from_settings(settings, ironpet_shell_core::watched_key::SPOKEN_ID);
        }
        self.voice.esc = None;
        self.voice.dictation.set_hold_to_talk(false);
        let mut conversation = SpokenConversation::new(
            number("endPauseSeconds", turn_detector::DEFAULT_END_PAUSE),
            number("silenceSeconds", turn_detector::DEFAULT_SILENCE),
        );
        let steps = conversation.start(first.as_deref(), Instant::now());
        self.voice.conversation = Some(conversation);
        self.run_steps(steps, cx);
        self.sync_conversation_flag(cx);
        self.ensure_pump(cx);
    }

    /// Does what the conversation decided.
    fn run_steps(&mut self, steps: Vec<Step>, cx: &mut Context<Self>) {
        for step in steps {
            match step {
                Step::Listen => self.listen(cx),
                Step::StopRecording => {
                    // A second press stops a recording that is not hold to talk, and the host then transcribes it.
                    self.mic_down(cx);
                }
                Step::Send(text) => {
                    self.input.update(cx, |input, cx| input.set_text(&text, cx));
                    self.submit_as(true, cx);
                }
                Step::Say(line) => {
                    let actions = self.voice.speech.speak(&line);
                    self.run_speech(actions, cx);
                }
                Step::CheckJobs => self.check_jobs(cx),
                Step::End => self.end_conversation(cx),
            }
        }
    }

    /// Tells the "Hey <pet name>" listener whether a conversation holds the microphone.
    pub(super) fn sync_conversation_flag(&mut self, cx: &mut Context<Self>) {
        crate::wake::set_conversation(self.voice.conversation.is_some());
        // The floating pill says what the conversation is doing.
        let reading = self.voice.reading();
        let bar = match self.voice.conversation.as_ref().map(|c| c.pill(reading)) {
            None => crate::pill::Bar::Hidden,
            Some(pill) => {
                let (subtitle, listening) = match &pill {
                    Pill::Waiting { heard, .. } => (heard.clone(), false),
                    other => (None, matches!(other, Pill::Listening)),
                };
                crate::pill::Bar::Pill { title: pill.title().into(), subtitle, listening }
            }
        };
        crate::pill::set_conversation_bar(bar);
        if crate::wake::take_end_conversation() && self.voice.conversation.is_some() {
            self.end_conversation(cx);
        }
        if crate::pill::take_cancel() && self.voice.conversation.is_some() {
            self.end_conversation(cx);
        }
    }

    /// Opens the microphone for the next message of the conversation.
    fn listen(&mut self, cx: &mut Context<Self>) {
        self.mic_down(cx);
        // The press was refused (voice is off, or the microphone failed): there is no conversation to keep.
        if !self.voice.dictation.busy() {
            self.voice.conversation = None;
        }
        self.ensure_pump(cx);
    }

    pub(super) fn end_conversation(&mut self, cx: &mut Context<Self>) {
        if self.voice.conversation.take().is_some() {
            self.cancel_dictation(cx);
            self.stop_reading(cx);
            crate::pill::set_conversation_bar(crate::pill::Bar::Hidden);
            crate::wake::set_conversation(false);
            self.load_voice_settings(cx);
        }
    }

    /// Feeds the microphone's samples to the conversation.
    fn conversation_samples(&mut self, samples: &[i16], cx: &mut Context<Self>) {
        let Some(conversation) = self.voice.conversation.as_mut() else { return };
        let seconds = samples.len() as f64 / f64::from(ironpet_shell_core::voice::SAMPLE_RATE);
        let steps = conversation.samples(turn_detector::level(samples), seconds);
        self.run_steps(steps, cx);
    }

    /// A transcript arrived during a conversation: it goes to the chat as a spoken message and the reply is awaited.
    fn conversation_transcript(&mut self, cx: &mut Context<Self>) {
        let text = self.input.read(cx).text().trim().to_string();
        let Some(conversation) = self.voice.conversation.as_mut() else { return };
        if conversation.heard(&text, Instant::now()).is_empty() {
            return;
        }
        self.submit_as(true, cx);
    }

    /// Looks at the agent sessions for job results, which the conversation says aloud once nothing else is being read.
    fn check_jobs(&mut self, cx: &mut Context<Self>) {
        if !(self.voice.settings.speak_job_updates && self.voice.settings.speech) {
            return;
        }
        self.on_host(
            cx,
            |client| client.agent_sessions().ok(),
            move |this, sessions, cx| {
                let Some(sessions) = sessions else { return };
                let Some(conversation) = this.voice.conversation.as_mut() else { return };
                let lines = this.voice.jobs.changed(&sessions, conversation.waiting(), true);
                conversation.jobs_seen(lines);
                cx.notify();
            },
        );
    }

    /// Checked on every tick: job lines are said, and when the reply is written and read, the next turn starts.
    fn conversation_tick(&mut self, cx: &mut Context<Self>) {
        let running = self.state.read(cx).chat().running();
        let reading = self.voice.reading();
        let dictating = self.voice.dictation.busy();
        if self.voice.conversation.is_none() {
            self.voice.esc = None;
            return;
        }
        let cancel_key = self.voice.cancel_key.clone();
        let esc = self.voice.esc.get_or_insert_with(|| ironpet_shell_core::spoken::KeyEdge::new(crate::global_esc::down(&cancel_key)));
        if esc.rose(crate::global_esc::down(&cancel_key)) {
            self.end_conversation(cx);
            return;
        }
        let Some(conversation) = self.voice.conversation.as_mut() else { return };
        let steps = conversation.tick(Instant::now(), running, reading, dictating, self.voice.settings.speak_job_updates && self.voice.settings.speech);
        self.run_steps(steps, cx);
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
    pub(super) fn cancel_dictation(&mut self, cx: &mut Context<Self>) {
        let actions = self.voice.dictation.cancel();
        self.run_actions(actions, cx);
        cx.notify();
    }

    /// The button of a message: stops it while it is read, otherwise reads it on this computer, replacing any other reading.
    pub(super) fn toggle_reading(&mut self, item: &str, cx: &mut Context<Self>) {
        if self.voice.reading_item().as_deref() == Some(item) {
            self.stop_reading(cx);
        } else {
            // The socket is dropped when idle, so it opens again for this.
            self.ensure_link(cx);
            if self.voice.link.is_none() {
                // No host to ask: marking the message as read would leave its button on "Stop reading" for good.
                self.voice.speech_note = Some("Not paired with a host.".into());
                cx.notify();
                return;
            }
            let actions = self.voice.speech.speak(item);
            self.run_speech(actions, cx);
        }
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
        let items = self.state.read(cx).chat().items().to_vec();
        self.voice.replies.sent(&items);
    }

    /// The chat changed: the reply to a dictated message may be complete.
    pub(super) fn voice_chat_changed(&mut self, cx: &mut Context<Self>) {
        let reply = {
            let state = self.state.read(cx);
            self.voice.replies.reply(state.chat().items(), state.chat().running(), self.voice.settings.speech)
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
                    Ok(mic) => {
                        self.voice.waveform = Waveform::default();
                        self.voice.mic = Some(mic);
                    }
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
                Action::Insert(text) => {
                    self.insert_transcript(&text, cx);
                    if self.voice.conversation.is_some() {
                        self.conversation_transcript(cx);
                    }
                }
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
        self.voice.link = Some(VoiceLink::open(setup.client.base_url(), setup.client.trust(), setup.client.token()));
        self.voice.connected = false;
    }

    fn drop_link(&mut self) {
        if let Some(link) = self.voice.link.take() {
            let _ = link.outgoing.send(Outgoing::Close);
        }
        self.voice.connected = false;
        self.voice.outbox.clear();
    }

    /// Wispr Flow cannot type into this window's field, so while the window is open the host's copy of its history is asked for
    /// dictations addressed to this app, and each one goes into the input. On a Mac only. The text is never sent.
    pub(super) fn start_wispr(&mut self, cx: &mut Context<Self>) {
        if !cfg!(target_os = "macos") {
            return;
        }
        cx.spawn(async move |this, cx| loop {
            cx.background_executor().timer(Duration::from_millis(wispr::POLL_MS)).await;
            let Ok(Some(question)) = this.update(cx, |this, _| this.voice.wispr.next_question()) else { break };
            let Ok(Some(setup)) = this.update(cx, |this, cx| this.state.read(cx).setup.clone()) else { continue };
            let asked = cx.background_spawn(async move { setup.client.wispr(wispr::DESKTOP_BUNDLE_ID, question) }).await;
            let answer = match asked {
                Ok(answer) => answer,
                Err(_) => {
                    let _ = this.update(cx, |this, _| this.voice.wispr.failed());
                    continue;
                }
            };
            let alive = this.update(cx, |this, cx| {
                for text in this.voice.wispr.answer(answer) {
                    this.receive_dictation(&text, cx);
                }
            });
            if alive.is_err() {
                break;
            }
        })
        .detach();
    }

    /// Text from Wispr Flow's history. It is inserted but not sent, and skipped when Wispr typed it into the field itself.
    fn receive_dictation(&mut self, text: &str, cx: &mut Context<Self>) {
        self.input.update(cx, |input, cx| {
            if wispr::already_typed(&input.text(), text) {
                return;
            }
            let joined = wispr::inserted(&input.text(), text);
            input.set_text(&joined, cx);
        });
        cx.notify();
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
                MicEvent::Samples(samples) => {
                    self.voice.waveform.push(&samples);
                    cx.notify();
                    self.conversation_samples(&samples, cx);
                    self.voice.dictation.audio(&samples)
                }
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
        self.conversation_tick(cx);
        self.sync_conversation_flag(cx);
        // A transcript the host could not make ends the conversation instead of listening again for ever.
        if matches!(self.voice.dictation.phase(), Phase::Error(_)) && self.voice.conversation.is_some() {
            // The error stays on the field, so this does not go through `end_conversation`, which clears it.
            self.voice.conversation = None;
            crate::pill::set_conversation_bar(crate::pill::Bar::Hidden);
            crate::wake::set_conversation(false);
            self.load_voice_settings(cx);
        }
        self.voice.mic.is_some() || self.voice.link.is_some() || self.voice.dictation.busy() || self.voice.reading() || self.voice.conversation.is_some()
    }

    /// The bars and the clock that take the place of the message field's text while a recording is on or its text is being made.
    pub(super) fn voice_bar(&self) -> Option<gpui::Div> {
        let dictation = &self.voice.dictation;
        let caption = match dictation.phase() {
            _ if !dictation.busy() => return None,
            Phase::Transcribing => Some("Transcribing\u{2026}"),
            _ if self.voice.mic.is_none() && dictation.seconds() == 0 => Some("Opening microphone\u{2026}"),
            _ => None,
        };
        let bars: Vec<f32> = self.voice.waveform.bars.iter().copied().collect();
        let accent = gpui::Hsla::from(rgb(ui::palette().accent));
        let waveform = gpui::canvas(
            |_, _, _| (),
            move |bounds, _, window, _| {
                let (width, pitch) = (3.0_f32, 5.5_f32);
                let (room, tall) = (f32::from(bounds.size.width), f32::from(bounds.size.height));
                for (age, level) in bars.iter().rev().enumerate() {
                    let x = room - (age as f32 + 1.0) * pitch;
                    if x < 0.0 {
                        break;
                    }
                    let height = (level * tall).max(width);
                    // Older bars fade out toward the left edge.
                    let fade = bar_fade(x, room);
                    let at = bounds.origin + gpui::point(px(x), px((tall - height) / 2.0));
                    window.paint_quad(
                        gpui::fill(gpui::Bounds::new(at, gpui::size(px(width), px(height))), accent.opacity(fade)).corner_radii(px(width / 2.0)),
                    );
                }
            },
        )
        .size_full();
        let seconds = dictation.seconds();
        let words = caption.map_or_else(|| clock_text(seconds), str::to_string);
        Some(
            div()
                .flex()
                .items_center()
                .gap(px(10.0))
                .px(px(6.0))
                .h(px(28.0))
                .child(div().flex_1().min_w_0().h_full().opacity(if caption.is_some() { 0.3 } else { 1.0 }).child(waveform))
                .child(div().flex_none().text_size(crate::ui::tpx(12.0)).text_color(rgb(ui::palette().muted)).child(SharedString::from(words))),
        )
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
            .size(px(36.0))
            .flex()
            .items_center()
            .justify_center()
            .rounded_full()
            .bg(if recording { rgb(background) } else { ui::composer_fill() })
            .border_1()
            .border_color(if recording { rgb(background) } else { ui::composer_edge() })
            // While the text is made the button keeps its room, so the field does not change its width.
            .opacity(if waiting { 0.0 } else if off { 0.5 } else { 1.0 })
            .cursor_pointer();
        if reading {
            return base
                .text_color(rgb(p.muted))
                .child(SharedString::from("\u{25A0}"))
                .on_click(cx.listener(|this, _, _, cx| this.stop_reading(cx)))
                .into_any_element();
        }
        base.when(!recording, |b| b.hover(|s| s.bg(crate::ui::field_hover_fill())))
            .child(if recording {
                div().size(px(12.0)).rounded(px(2.5)).bg(rgb(colour)).into_any_element()
            } else {
                gpui::svg().path("icons/microphone.svg").size(px(18.0)).text_color(rgb(colour)).into_any_element()
            })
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_waveform_makes_25_bars_a_second_that_fall_slowly() {
        let mut wave = Waveform::default();
        wave.push(&vec![20_000; 16_000]);
        assert_eq!(wave.bars.len(), 25);
        let loud = wave.bars[24];
        assert!(loud > 0.8);
        // Two chunks of half a bar make one bar, and silence falls to 70% first.
        wave.push(&[0; 320]);
        assert_eq!(wave.bars.len(), 25);
        wave.push(&[0; 320]);
        assert!((wave.bars[25] - loud * 0.7).abs() < 0.001);
        wave.push(&vec![0; 16_000 * 60]);
        assert_eq!(wave.bars.len(), Waveform::KEPT);
    }

    #[test]
    fn the_bars_keep_the_last_400_and_the_oldest_fade_out_on_the_left() {
        let mut wave = Waveform::default();
        wave.push(&vec![5_000; Waveform::BAR_SAMPLES * 430]);
        assert_eq!(wave.bars.len(), 400);
        // Newest bar at the right edge is solid, older ones are fainter, and none vanishes.
        let room = 200.0;
        let fades: Vec<f32> = [190.0, 100.0, 40.0, 10.0, 0.0].iter().map(|x| bar_fade(*x, room)).collect();
        assert_eq!(fades[0], 1.0);
        assert!(fades.windows(2).all(|w| w[0] >= w[1]));
        assert_eq!(fades[4], 0.15);
    }

    #[test]
    fn the_clock_counts_up_to_five_minutes_and_stops_there() {
        assert_eq!(clock_text(0), "0:00 / 5:00");
        assert_eq!(clock_text(65), "1:05 / 5:00");
        assert_eq!(clock_text(300), "5:00 / 5:00");
        assert_eq!(clock_text(900), "5:00 / 5:00");
    }
}
