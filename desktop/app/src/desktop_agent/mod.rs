//! The voice agent that controls the Mac, on the desktop app's side. The Mac server runs the agent and publishes its state. This
//! module records the request when the Desktop agent shortcut is pressed, sends it, and draws what the server says: the avatar, the
//! card that asks before a risky step, and the marker where the agent acts. A Mac, Windows or Linux server runs the agent. Nothing
//! opens in the desktop app on Linux, which has no voice agent of its own.
//!
//! The flame rests beside the pet (or where the person dropped it) and flies to the element the agent works on and back. Esc is read
//! from the keyboard state, as the spoken conversation does, and only while there is a recording to drop, a task to stop or a drawing
//! to clear, so an app in front keeps its Esc whenever there is nothing here to end. This app does not take the key from that app, as
//! the Mac app's hot key does while a task runs.

pub mod chip;
pub mod input_tap;
pub mod ink;
pub mod views;

use std::cell::RefCell;
use std::rc::Rc;
use std::time::{Duration, Instant};

use gpui::{
    point, px, size, App, AppContext as _, Bounds, Context, Entity, Pixels, Render, Window, WindowBackgroundAppearance, WindowBounds,
    WindowHandle, WindowKind, WindowOptions,
};
use ironpet_shell_core::client::ClientError;
use ironpet_shell_core::desktop_agent::{wav_bytes, Action, AgentModel, CardModel, EscAction, FlameHome, Mode, OnPress, Point as ScreenPoint, Rect};
use ironpet_shell_core::input_watch::{self, Sender};
use input_tap::InputWatch;
use ironpet_shell_core::desktop_mode::{Action as ModeAction, DesktopMode, DEFAULT_END_PAUSE};
use ironpet_shell_core::desktop_agent_ui::{self as ui, Display};
use ironpet_shell_core::shortcuts::Press;
use ironpet_shell_core::spoken::KeyEdge;
use ironpet_shell_core::watched_key::{from_settings, STOP_DESKTOP_AGENT_ID};

use chip::{chip_height, ChipView, CHIP_W};
use ink::InkView;
use views::{card_height, AvatarView, CardView, MarkerView, AVATAR_H, AVATAR_W, CARD_W, CIRCLE_AT};

use crate::state::AppState;
use crate::windows::Windows;
use crate::voice_io::{Mic, MicEvent};

/// The space between the windows and the display's right edge, and above its bottom edge.
const MARGIN: f32 = 24.0;
const LIFT: f32 = 120.0;
/// A recording shorter than this has no request in it: 0.3 s of 16 kHz samples.
const MIN_SAMPLES: usize = 4_800;
/// The longest request: two minutes.
const MAX_SAMPLES: usize = 16_000 * 120;
const NOTE_FOR: Duration = Duration::from_secs(6);

/// A request to the server in desktop mode. One thread sends them in order, so an on and a later off never swap places.
enum Post {
    Mode(bool, Option<&'static str>),
    Clip(Vec<i16>),
    /// A sentence said while a task runs. The server stops or pauses the task by its first words.
    Heard(Vec<i16>),
    /// The words after "Hey <companion>", as the first request.
    Text(String),
    StopByEsc,
    ClearInk,
    Resume,
}

/// What a `Post` brings back.
enum Posted {
    /// The answer to the mode's `on`.
    ModeOn(Result<(), String>),
    Failed(String),
    /// The server has no route for sentences heard during a task (404): they are dropped here, as before.
    HeardUnsupported,
}

enum Slot<V> {
    Closed,
    Opening,
    Open(WindowHandle<V>),
}

pub struct Agent {
    state: Entity<AppState>,
    /// The pet's window, read for the flame's resting place beside it.
    windows: Rc<RefCell<Windows>>,
    pet_bounds: Option<Rect>,
    pet_watched: Option<gpui::WindowId>,
    rest_side: Option<ui::Side>,
    /// Counts the flights, so a new one ends the one that runs.
    flight_gen: u32,
    esc_running: bool,
    /// The tap on this computer's own mouse and keyboard, while a run of this device acts here.
    input_watch: Option<InputWatch>,
    /// The watch could not start. It is not tried again until the run ends, so a refused tap does not retry on every change.
    input_watch_refused: bool,
    /// Counts the drawings and fades, so a fade ends when a new drawing replaces its windows.
    fade_gen: u32,
    marker_display: Option<usize>,
    avatar_hover: bool,
    open_settings: Rc<dyn Fn(&mut App)>,
    mic: Option<Mic>,
    /// Desktop mode: the microphone stays open and every finished sentence becomes a request.
    mode: DesktopMode,
    /// The clock the mode's events carry.
    began: Instant,
    posts: Option<std::sync::mpsc::Sender<Post>>,
    posted: Option<std::sync::mpsc::Receiver<Posted>>,
    /// The thread that reads the server's lines aloud, one after the other, and what it finished: the id and whether it played.
    speech: Option<std::sync::mpsc::Sender<i64>>,
    lines_done: Option<std::sync::mpsc::Receiver<(i64, bool)>>,
    samples: Vec<i16>,
    /// The server showed the avatar listening since this recording began.
    heard_listening: bool,
    pumping: bool,
    /// A refusal that happened here, such as no microphone. It shows as a failure card.
    note: Option<(String, Instant)>,
    avatar: Slot<AvatarView>,
    card: Slot<CardView>,
    /// The height the open card window was made for.
    card_open_height: f32,
    marker: Slot<MarkerView>,
    sent_areas: Vec<Rect>,
    chip: Slot<ChipView>,
    chip_open_height: f32,
    /// Where each open window was put, to move it when the flame's spot changes.
    avatar_at: Option<Rect>,
    card_at: Option<Rect>,
    chip_at: Option<Rect>,
    chip_ticking: bool,
    /// One window per display that holds marks, for the drawing `ink_key` names.
    ink_wins: Vec<InkWin>,
    ink_key: Option<(i64, bool)>,
    pointer_running: bool,
    /// The person dragged the avatar and the window is still moving.
    dragging: bool,
    drag_bounds: Option<Bounds<Pixels>>,
    drag_gen: u32,
}

struct InkWin {
    handle: WindowHandle<InkView>,
    has_message: bool,
}

/// Makes the controller at start. `open_settings` opens the app's Settings window for a card's Open Settings button.
pub fn make(state: &Entity<AppState>, windows: Rc<RefCell<Windows>>, open_settings: Rc<dyn Fn(&mut App)>, cx: &mut App) -> Entity<Agent> {
    cx.new(|cx| {
        cx.observe(state, |this: &mut Agent, _, cx| this.sync(cx)).detach();
        // Quitting closes the microphone and tells the server, so the mode does not stay on with nobody to listen.
        cx.on_app_quit(|this: &mut Agent, cx| {
            let actions = this.mode.quit();
            // The process may end before the posting thread sends, so the off goes out here and waits for its answer.
            let setup = this.state.read(cx).setup.clone();
            let (offs, rest): (Vec<_>, Vec<_>) = actions.into_iter().partition(|a| matches!(a, ModeAction::TurnOff(_)));
            this.run_actions(rest, cx);
            if let Some(setup) = setup {
                for off in offs {
                    if let ModeAction::TurnOff(reason) = off {
                        let _ = setup.client.desktop_agent_mode(false, Some(reason.tag()));
                    }
                }
            }
            async {}
        })
        .detach();
        Agent {
            state: state.clone(),
            windows,
            pet_bounds: None,
            pet_watched: None,
            rest_side: None,
            flight_gen: 0,
            esc_running: false,
            input_watch: None,
            input_watch_refused: false,
            fade_gen: 0,
            marker_display: None,
            avatar_hover: false,
            open_settings,
            mic: None,
            mode: DesktopMode::default(),
            began: Instant::now(),
            posts: None,
            posted: None,
            speech: None,
            lines_done: None,
            samples: Vec::new(),
            heard_listening: false,
            pumping: false,
            note: None,
            avatar: Slot::Closed,
            card: Slot::Closed,
            card_open_height: 0.0,
            marker: Slot::Closed,
            sent_areas: Vec::new(),
            chip: Slot::Closed,
            chip_open_height: 0.0,
            avatar_at: None,
            card_at: None,
            chip_at: None,
            chip_ticking: false,
            ink_wins: Vec::new(),
            ink_key: None,
            pointer_running: false,
            dragging: false,
            drag_bounds: None,
            drag_gen: 0,
        }
    })
}

impl Agent {
    fn model(&self, cx: &App) -> AgentModel {
        self.state.read(cx).desktop_agent.clone()
    }

    /// The card to draw: the server's, else the refusal that happened here.
    pub fn card_now(&self, cx: &App) -> Option<CardModel> {
        self.model(cx).card().or_else(|| {
            let (text, _) = self.note.as_ref()?;
            Some(CardModel { text: text.clone(), hint: None, failure: true, buttons: Vec::new() })
        })
    }

    /// The Desktop agent shortcut went down. It records, sends the recording, stops the run or resumes a paused one.
    pub fn press(&mut self, press: Press, cx: &mut Context<Self>) {
        if !press.down || !cfg!(any(target_os = "macos", windows)) {
            return;
        }
        let model = self.model(cx);
        // In the mode the microphone is always open, so a press is never "finish the recording".
        if self.mode.is_on() {
            let actions = self.mode.press(self.clock(), &model.mode_view());
            self.run_actions(actions, cx);
            return;
        }
        if self.mic.is_some() {
            self.finish_recording(cx);
            return;
        }
        if let Some(text) = self.shortcut_blocked(model.on_press(), cx) {
            // The app captures nothing, the microphone stays closed, and nothing is posted.
            self.say(text, cx);
            return;
        }
        match model.on_press() {
            OnPress::Record => {
                let actions = self.mode.press(self.clock(), &model.mode_view());
                self.run_actions(actions, cx);
            }
            OnPress::Finish => self.start_recording(cx),
            OnPress::Act(action) => self.state.update(cx, |s, _| s.desktop_agent_act(action)),
        }
    }

    /// "Hey <companion>" was heard: the mode turns on as for the shortcut, and the words after the phrase become the first request.
    pub fn wake(&mut self, rest: &str, cx: &mut Context<Self>) {
        if !cfg!(any(target_os = "macos", windows)) {
            return;
        }
        // With a server on another computer the phrase starts nothing until the voice agent is on for this computer.
        if let Some(text) = self.state.read(cx).setup.as_ref().and_then(|s| ironpet_shell_core::voice_agent_here::note(s.voice_agent_decision(), &s.host_name)) {
            self.say(text, cx);
            return;
        }
        let actions = self.mode.wake(self.clock(), rest);
        self.run_actions(actions, cx);
    }

    /// With a server on another computer, a press that would start listening does nothing until the voice agent is turned on for this
    /// computer, and Desktop control with it. The note says what to turn on. A press that stops or answers always goes through.
    fn shortcut_blocked(&self, press: OnPress, cx: &App) -> Option<String> {
        if !matches!(press, OnPress::Record | OnPress::Finish) {
            return None;
        }
        let setup = self.state.read(cx).setup.as_ref()?;
        ironpet_shell_core::voice_agent_here::note(setup.voice_agent_decision(), &setup.host_name)
    }

    /// Seconds on the clock the mode's events carry.
    fn clock(&self) -> f64 {
        self.began.elapsed().as_secs_f64()
    }

    /// Whether the microphone is open, for the ring.
    pub fn mic_open(&self) -> bool {
        self.mic.is_some()
    }

    /// The x on the avatar: turns the mode off, else drops a recording, else stops the run.
    pub fn stop(&mut self, cx: &mut Context<Self>) {
        if self.mode.is_on() {
            let actions = self.mode.close_button();
            self.run_actions(actions, cx);
        } else if self.mic.is_some() {
            self.drop_recording(cx);
        } else {
            self.state.update(cx, |s, _| s.desktop_agent_act(Action::Stop));
        }
    }

    /// A button of the card.
    pub fn act(&mut self, action: Action, _window: &mut Window, cx: &mut Context<Self>) {
        if action == Action::OpenSettings {
            (self.open_settings)(cx);
        } else {
            self.state.update(cx, |s, _| s.desktop_agent_act(action));
        }
    }

    /// Does what the mode machine decided: opens and closes the microphone, and sends requests to the server in order.
    fn run_actions(&mut self, actions: Vec<ModeAction>, cx: &mut Context<Self>) {
        for action in actions {
            match action {
                ModeAction::OpenMic => {
                    let Some(setup) = self.state.read(cx).setup.clone() else {
                        let _ = self.mode.post_on_done(false);
                        return;
                    };
                    // The end pause is the Desktop agent setting, read once per mode.
                    if let Ok(settings) = setup.client.settings() {
                        let pause = settings.get("desktopControl").and_then(|c| c.get("agentEndPauseSeconds")).and_then(|v| v.as_f64()).unwrap_or(DEFAULT_END_PAUSE);
                        self.mode.set_end_pause(pause);
                        // Only a server that has the heard route takes sentences during a task.
                        let talks = settings.get("desktopControl").and_then(|c| c.get("talkDuringTask")).and_then(|v| v.as_bool()).unwrap_or(false);
                        self.mode.set_heard_supported(talks);
                    }
                    match Mic::start() {
                        Ok(mic) => {
                            self.note = None;
                            self.mic = Some(mic);
                            self.samples.clear();
                            self.mode.mic_opened(self.clock());
                            self.start_posts(setup);
                            crate::wake::set_desktop_mode(true);
                            // The mode and a spoken conversation never hold the microphone together.
                            crate::wake::request_end_conversation();
                            self.ensure_pump(cx);
                            self.ensure_esc(cx);
                        }
                        Err(e) => {
                            let more = self.mode.post_on_done(false);
                            self.run_actions(more, cx);
                            self.say(e, cx);
                            return;
                        }
                    }
                    self.refresh_ring(cx);
                }
                ModeAction::CloseMic => {
                    self.mic = None;
                    self.samples.clear();
                    crate::wake::set_desktop_mode(false);
                    self.refresh_ring(cx);
                }
                ModeAction::RestartMic => {
                    self.mic = None;
                    match Mic::start() {
                        Ok(mic) => {
                            self.mic = Some(mic);
                            self.mode.mic_opened(self.clock());
                        }
                        Err(_) => {
                            let more = self.mode.mic_failed();
                            self.run_actions(more, cx);
                        }
                    }
                }
                ModeAction::PostOn => self.post(Post::Mode(true, None)),
                ModeAction::TurnOff(reason) => self.post(Post::Mode(false, Some(reason.tag()))),
                ModeAction::Send(samples) => self.post(Post::Clip(samples)),
                ModeAction::SendHeard(samples) => self.post(Post::Heard(samples)),
                ModeAction::SendText(text) => self.post(Post::Text(text)),
                ModeAction::Play(id) => self.play_line(id, cx),
                ModeAction::StopByEsc => self.post(Post::StopByEsc),
                ModeAction::ClearInk => self.post(Post::ClearInk),
                ModeAction::Resume => self.post(Post::Resume),
            }
        }
    }

    /// The ring follows the microphone, which the state does not know.
    fn refresh_ring(&self, cx: &mut Context<Self>) {
        self.state.update(cx, |_, cx| cx.notify());
    }

    /// Starts the thread that sends the mode's requests in order.
    fn start_posts(&mut self, setup: crate::state::Setup) {
        let (post_tx, post_rx) = std::sync::mpsc::channel::<Post>();
        let (done_tx, done_rx) = std::sync::mpsc::channel::<Posted>();
        std::thread::spawn(move || {
            let (client, server) = (setup.client, setup.host_name);
            while let Ok(post) = post_rx.recv() {
                // A sentence heard during a task waits for its transcription on the server. It goes on its own thread, so an Esc or an
                // off that follows is not held behind it.
                if let Post::Heard(samples) = post {
                    let (client, done_tx) = (client.clone(), done_tx.clone());
                    std::thread::spawn(move || {
                        // The answer says what the server did. The task's own view follows as an event, so nothing is drawn here. A 404 is
                        // a server without the route. Any other failure is a sentence that came after the task ended.
                        if let Err(ClientError::Api { status: 404, .. }) = client.desktop_agent_heard(&wav_bytes(&samples)) {
                            let _ = done_tx.send(Posted::HeardUnsupported);
                        }
                    });
                    continue;
                }
                match post {
                    Post::Mode(on, reason) => {
                        let result = client.desktop_agent_mode(on, reason).map_err(|e| Self::failure_text(&e, &server));
                        if on {
                            let _ = done_tx.send(Posted::ModeOn(result));
                        }
                    }
                    Post::Clip(samples) => {
                        // A request that arrives while another runs is refused with 409. That sentence was not meant for a new request.
                        if let Err(e) = client.desktop_agent_start_clip(&wav_bytes(&samples)) {
                            if !Self::own_conflict(&e) {
                                let _ = done_tx.send(Posted::Failed(Self::failure_text(&e, &server)));
                            }
                        }
                    }
                    Post::Heard(_) => {}
                    Post::Text(text) => {
                        if let Err(e) = client.desktop_agent_start_text(&text) {
                            if !Self::own_conflict(&e) {
                                let _ = done_tx.send(Posted::Failed(Self::failure_text(&e, &server)));
                            }
                        }
                    }
                    Post::StopByEsc => {
                        let _ = client.desktop_agent_stop_by_esc();
                    }
                    Post::ClearInk => {
                        let _ = client.desktop_agent_clear_ink(false);
                    }
                    Post::Resume => {
                        let _ = client.desktop_agent_act(Action::Resume);
                    }
                }
            }
        });
        self.posts = Some(post_tx);
        self.posted = Some(done_rx);
    }

    /// Reads a line of the server's view aloud with the voice the server holds: fetches its audio, plays it to the end, then tells the
    /// server, so its echo guard counts the tail from the real end, and tells the mode, which keeps the microphone's sound out for the tail.
    fn play_line(&mut self, id: i64, cx: &mut Context<Self>) {
        let Some(setup) = self.state.read(cx).setup.clone() else {
            self.mode.line_ended(self.clock(), false);
            return;
        };
        if self.speech.is_none() {
            let (line_tx, line_rx) = std::sync::mpsc::channel::<i64>();
            let (done_tx, done_rx) = std::sync::mpsc::channel::<(i64, bool)>();
            std::thread::spawn(move || {
                let client = setup.client;
                while let Ok(id) = line_rx.recv() {
                    let played = match client.desktop_agent_speech(id) {
                        Ok(wavs) if !wavs.is_empty() => Self::play_to_the_end(&wavs),
                        _ => false,
                    };
                    let _ = client.desktop_agent_speech_ended(id);
                    let _ = done_tx.send((id, played));
                }
            });
            self.speech = Some(line_tx);
            self.lines_done = Some(done_rx);
        }
        if let Some(speech) = &self.speech {
            let _ = speech.send(id);
        }
    }

    /// Plays the chunks in order and waits until the speaker is quiet. False when the speaker could not be opened.
    fn play_to_the_end(wavs: &[Vec<u8>]) -> bool {
        let Ok(speaker) = crate::voice_io::Speaker::open() else { return false };
        for wav in wavs {
            if speaker.play(wav).is_err() {
                return false;
            }
        }
        let limit = Instant::now() + Duration::from_secs(180);
        while speaker.playing() && Instant::now() < limit {
            std::thread::sleep(Duration::from_millis(40));
        }
        // The device still holds a little sound after its queue is empty.
        std::thread::sleep(Duration::from_millis(150));
        true
    }

    fn post(&self, post: Post) {
        if let Some(posts) = &self.posts {
            let _ = posts.send(post);
        }
    }

    fn say(&mut self, text: String, cx: &mut Context<Self>) {
        self.note = Some((text, Instant::now()));
        self.sync(cx);
        cx.spawn(async move |this, cx| {
            cx.background_executor().timer(NOTE_FOR + Duration::from_millis(200)).await;
            let _ = this.update(cx, |this, cx| {
                if this.note.as_ref().is_some_and(|(_, at)| at.elapsed() >= NOTE_FOR) {
                    this.note = None;
                    this.sync(cx);
                }
            });
        })
        .detach();
    }

    /// A 409 for a sentence that came while this computer's own request ran. It was not meant for a new request, so it says nothing. A
    /// 409 because another computer owns the agent is not this: the person is told.
    fn own_conflict(error: &ClientError) -> bool {
        matches!(error, ClientError::Api { status: 409, message, .. } if !message.contains("another computer"))
    }

    fn failure_text(error: &ClientError, server: &str) -> String {
        match error {
            ClientError::Api { status: status @ (403 | 409), .. } => {
                ironpet_shell_core::voice_agent_here::failure_note(*status, server).unwrap_or_else(|| error.to_string())
            }
            ClientError::Api { status: 503 | 404, .. } => {
                "The desktop agent needs the IronPet server on this Mac, with Desktop control turned on in Settings, Desktop agent.".to_string()
            }
            other => other.to_string(),
        }
    }

    fn start_recording(&mut self, cx: &mut Context<Self>) {
        let Some(setup) = self.state.read(cx).setup.clone() else { return };
        self.note = None;
        if let Err(e) = setup.client.desktop_agent_listening() {
            self.say(Self::failure_text(&e, &setup.host_name), cx);
            return;
        }
        match Mic::start() {
            Ok(mic) => {
                self.mic = Some(mic);
                self.samples.clear();
                self.heard_listening = false;
                self.ensure_pump(cx);
                self.ensure_esc(cx);
            }
            Err(e) => {
                // The server shows Listening until it is told otherwise.
                let _ = setup.client.desktop_agent_act(Action::Stop);
                self.say(e, cx);
            }
        }
    }

    fn finish_recording(&mut self, cx: &mut Context<Self>) {
        self.mic = None;
        let samples = std::mem::take(&mut self.samples);
        let Some(setup) = self.state.read(cx).setup.clone() else { return };
        if samples.len() < MIN_SAMPLES {
            let _ = setup.client.desktop_agent_act(Action::Stop);
            return;
        }
        if let Err(e) = setup.client.desktop_agent_start_clip(&wav_bytes(&samples)) {
            let _ = setup.client.desktop_agent_act(Action::Stop);
            self.say(Self::failure_text(&e, &setup.host_name), cx);
        }
    }

    /// Throws the recording away and tells the server to go back to idle.
    fn drop_recording(&mut self, cx: &mut Context<Self>) {
        self.mic = None;
        self.samples.clear();
        if let Some(setup) = self.state.read(cx).setup.clone() {
            let _ = setup.client.desktop_agent_act(Action::Stop);
        }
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
                keep
            });
            if !matches!(keep, Ok(true)) {
                break;
            }
        })
        .detach();
    }

    fn pump(&mut self, cx: &mut Context<Self>) -> bool {
        if self.mode.is_on() {
            return self.pump_mode(cx);
        }
        let mut failed = None;
        if let Some(mic) = &self.mic {
            while let Ok(event) = mic.events.try_recv() {
                match event {
                    MicEvent::Samples(samples) => self.samples.extend(samples),
                    MicEvent::Failed(message) => failed = Some(message),
                }
            }
        }
        if let Some(message) = failed {
            self.drop_recording(cx);
            self.say(message, cx);
            return false;
        }
        if self.samples.len() >= MAX_SAMPLES {
            self.finish_recording(cx);
            return false;
        }
        self.mic.is_some()
    }

    /// One look at the microphone in desktop mode: the sentences it heard, the answers of the server, a conversation that started, and
    /// the watchdog.
    fn pump_mode(&mut self, cx: &mut Context<Self>) -> bool {
        let now = self.clock();
        let mut actions = Vec::new();
        let mut failed = false;
        if let Some(mic) = &self.mic {
            while let Ok(event) = mic.events.try_recv() {
                match event {
                    MicEvent::Samples(samples) => actions.extend(self.mode.audio(&samples, now)),
                    MicEvent::Failed(_) => failed = true,
                }
            }
        }
        if failed {
            actions.extend(self.mode.mic_failed());
        }
        let mut notes = Vec::new();
        let mut refused = false;
        if let Some(posted) = &self.posted {
            while let Ok(done) = posted.try_recv() {
                match done {
                    Posted::ModeOn(Ok(())) => actions.extend(self.mode.post_on_done(true)),
                    Posted::ModeOn(Err(text)) => {
                        refused = true;
                        notes.push(text);
                    }
                    Posted::Failed(text) => notes.push(text),
                    Posted::HeardUnsupported => self.mode.set_heard_supported(false),
                }
            }
        }
        if let Some(done) = &self.lines_done {
            while let Ok((_, played)) = done.try_recv() {
                self.mode.line_ended(now, played);
            }
        }
        if refused {
            actions.extend(self.mode.post_on_done(false));
        }
        if let Some(by_user) = crate::wake::take_conversation_start() {
            actions.extend(self.mode.conversation_started(by_user));
        }
        actions.extend(self.mode.tick(now));
        self.run_actions(actions, cx);
        if let Some(text) = notes.into_iter().next() {
            self.say(text, cx);
        }
        self.mode.is_on()
    }

    /// Opens, closes and reports the windows to match what the server says. It runs after each change of the state.
    pub fn sync(&mut self, cx: &mut Context<Self>) {
        if !cfg!(any(target_os = "macos", windows)) {
            return;
        }
        let model = self.model(cx);
        // The server turned the mode off (a call, a meeting, a locked screen, Settings) or the connection is gone: the microphone closes.
        let mut actions = self.mode.view_changed(&model.mode_view());
        if !self.state.read(cx).online {
            actions.extend(self.mode.connection_lost());
        }
        if !actions.is_empty() {
            self.run_actions(actions, cx);
        }
        // A recording ends here when the server went back to idle: the x of another client, or a stop. In the mode the server goes
        // Working and back, and the microphone is the mode's.
        if self.mic.is_some() && !self.mode.is_on() {
            if model.view().mode == Mode::Listening {
                self.heard_listening = true;
            } else if self.heard_listening {
                self.mic = None;
                self.samples.clear();
            }
        }
        self.sync_input_watch(&model, cx);
        let Some(primary) = cx.primary_display() else { return };
        let display = primary.bounds();
        let displays = Self::displays(cx);
        let frames: Vec<Rect> = displays.iter().map(|d| d.visible).collect();
        let (dx, dy) = (f32::from(display.origin.x), f32::from(display.origin.y));
        let (dw, dh) = (f32::from(display.size.width), f32::from(display.size.height));
        let main_display = Rect { x: dx as f64, y: dy as f64, width: dw as f64, height: dh as f64 };
        let frame_of = |p: ScreenPoint| ui::display_index(p, &frames).map(|i| frames[i]).unwrap_or(main_display);
        self.watch_pet(cx);
        // Where the flame rests: the spot the person dragged it to, else beside the pet, else the bottom right of the main display.
        let home = model.flame_home().and_then(|h| h.resolve(&displays));
        let pet = self.pet_rect(cx);
        let rest_center = ui::rest_center(home, pet, &frames, &mut self.rest_side);
        let default_rect = Rect { x: (dx + dw - MARGIN - AVATAR_W) as f64, y: (dy + dh - LIFT - AVATAR_H) as f64, width: AVATAR_W as f64, height: AVATAR_H as f64 };
        let rest_rect = match rest_center {
            Some(point) => ui::avatar_rect(point, (AVATAR_W as f64, AVATAR_H as f64), CIRCLE_AT, &frame_of(point)),
            None => default_rect,
        };
        let home_display = frame_of(ui::circle_center(&rest_rect, CIRCLE_AT));
        // During a task the flame flies to the element and back.
        let flying = model.view().flame.map(|f| ui::flame_target(f, &frames));
        let avatar_rect = match flying {
            Some(point) => ui::avatar_rect(point, (AVATAR_W as f64, AVATAR_H as f64), CIRCLE_AT, &frame_of(point)),
            None => rest_rect,
        };
        let card_now = self.card_now(cx);
        let card_h = card_now.as_ref().map(card_height).unwrap_or(0.0);
        let chip_lines = model.chip().map(chip::ChipView::lines);
        let chip_h = chip_lines.as_ref().map(chip_height).unwrap_or(0.0);
        // The chip stands next to the avatar and the card above it, or both below it at the top of the display.
        let mut sizes = Vec::new();
        if chip_lines.is_some() {
            sizes.push((CHIP_W as f64, chip_h as f64));
        }
        if card_now.is_some() {
            sizes.push((CARD_W as f64, card_h as f64));
        }
        let stacked = ui::stack_beside(&rest_rect, &home_display, &sizes, 12.0);
        let mut stacked = stacked.into_iter();
        let chip_rect = chip_lines.is_some().then(|| stacked.next()).flatten();
        let card_rect = card_now.is_some().then(|| stacked.next()).flatten();

        if model.avatar_visible() {
            // A moved spot moves the window. While it is being dragged the window is the person's. A flight that already goes to this
            // spot runs on, so each state change does not restart it.
            if !self.dragging && matches!(self.avatar, Slot::Open(_)) && moved(self.avatar_at, avatar_rect) {
                self.avatar_at = Some(avatar_rect);
                self.fly_avatar(avatar_rect, cx);
            }
            if matches!(self.avatar, Slot::Closed) {
                self.avatar = Slot::Opening;
                self.avatar_hover = false;
                self.avatar_at = Some(avatar_rect);
                let (state, agent) = (self.state.clone(), cx.entity());
                self.open(
                    rect_bounds(avatar_rect),
                    true,
                    move |window, cx| {
                        let view = cx.new(|_| AvatarView { state, agent: agent.clone(), pressed: None });
                        view.update(cx, |_, vcx| {
                            vcx.observe_window_bounds(window, move |_, window, vcx| {
                                let bounds = window.bounds();
                                agent.update(vcx, |a, acx| a.avatar_moved(bounds, acx));
                            })
                            .detach();
                        });
                        view
                    },
                    |this, h| this.avatar = h,
                    cx,
                );
            }
        } else {
            close(&mut self.avatar, cx);
            self.flight_gen = self.flight_gen.wrapping_add(1);
        }
        // A window keeps the height it opened with, so a card of another height is a new window.
        if let Some(rect) = card_rect {
            if matches!(self.card, Slot::Open(_)) && ((self.card_open_height - card_h).abs() > 0.5 || moved(self.card_at, rect)) {
                close(&mut self.card, cx);
            }
            if matches!(self.card, Slot::Closed) {
                self.card = Slot::Opening;
                self.card_open_height = card_h;
                self.card_at = Some(rect);
                let (state, agent) = (self.state.clone(), cx.entity());
                self.open(rect_bounds(rect), false, move |_, cx| cx.new(|_| CardView { state, agent }), |this, h| this.card = h, cx);
            }
        } else {
            close(&mut self.card, cx);
        }
        // The chip of the running task. Its x stops the task and the agent stays on.
        if let Some(rect) = chip_rect {
            if matches!(self.chip, Slot::Open(_)) && ((self.chip_open_height - chip_h).abs() > 0.5 || moved(self.chip_at, rect)) {
                close(&mut self.chip, cx);
            }
            if matches!(self.chip, Slot::Closed) {
                self.chip = Slot::Opening;
                self.chip_open_height = chip_h;
                self.chip_at = Some(rect);
                let state = self.state.clone();
                self.open(rect_bounds(rect), false, move |_, cx| cx.new(|_| ChipView { state }), |this, h| this.chip = h, cx);
            }
            self.tick_chip(cx);
        } else {
            close(&mut self.chip, cx);
        }
        // The marker covers the display that holds its target and lets every click through. A target on another display reopens it there.
        if let Some(shown) = model.marker() {
            let at = match &shown {
                ironpet_shell_core::desktop_agent::Marker::Outline { frame, .. } => frame.center(),
                ironpet_shell_core::desktop_agent::Marker::Ring { point, .. } => *point,
            };
            let index = ui::display_index(at, &frames);
            if matches!(self.marker, Slot::Open(_)) && self.marker_display != index {
                close(&mut self.marker, cx);
            }
            if matches!(self.marker, Slot::Closed) {
                self.marker = Slot::Opening;
                self.marker_display = index;
                let state = self.state.clone();
                let frame = index.map(|i| frames[i]).unwrap_or(main_display);
                self.open(rect_bounds(frame), true, move |_, cx| cx.new(|_| MarkerView { state, origin: (frame.x, frame.y) }), |this, h| this.marker = h, cx);
            }
        } else {
            close(&mut self.marker, cx);
            self.marker_display = None;
        }
        self.sync_ink(&model, cx);
        // The areas of the avatar, the card and the chip, so a click of the agent never lands on them.
        let mut areas = Vec::new();
        if !matches!(self.avatar, Slot::Closed) {
            // Away from its resting place only the circle is in the way, not the whole window the label hangs in.
            areas.push(match flying {
                Some(point) => ui::circle_frame(point),
                None => avatar_rect,
            });
            self.ensure_pointer(cx);
        }
        if !matches!(self.card, Slot::Closed) {
            areas.extend(card_rect);
        }
        if !matches!(self.chip, Slot::Closed) {
            areas.extend(chip_rect);
        }
        if areas != self.sent_areas {
            self.sent_areas = areas.clone();
            if let Some(setup) = self.state.read(cx).setup.clone() {
                std::thread::spawn(move || {
                    let _ = setup.client.desktop_agent_areas(&areas);
                });
            }
        }
        self.ensure_esc(cx);
        cx.notify();
    }

    /// The pet window's bounds, from its last move or read now.
    fn pet_rect(&mut self, cx: &mut Context<Self>) -> Option<Rect> {
        if self.pet_bounds.is_none() {
            let pet = self.windows.try_borrow().ok()?.pet?;
            let bounds = pet.update(cx, |_, window, _| window.bounds()).ok()?;
            self.pet_bounds = Some(bounds_rect(bounds));
        }
        self.pet_bounds
    }

    /// Follows the pet window's moves, once for each window.
    fn watch_pet(&mut self, cx: &mut Context<Self>) {
        let Some(pet) = self.windows.try_borrow().ok().and_then(|w| w.pet) else { return };
        if self.pet_watched == Some(pet.window_id()) {
            return;
        }
        self.pet_watched = Some(pet.window_id());
        self.pet_bounds = None;
        let agent = cx.entity();
        let _ = pet.update(cx, |_, window, vcx| {
            vcx.observe_window_bounds(window, move |_, window, vcx| {
                let bounds = bounds_rect(window.bounds());
                agent.update(vcx, |a, acx| a.pet_moved(bounds, acx));
            })
            .detach();
        });
    }

    /// The pet moved or was resized: a flame that rests beside it follows.
    fn pet_moved(&mut self, bounds: Rect, cx: &mut Context<Self>) {
        if self.pet_bounds == Some(bounds) {
            return;
        }
        self.pet_bounds = Some(bounds);
        if self.model(cx).avatar_visible() {
            self.sync(cx);
        }
    }

    /// Moves the avatar window to `to` in `ui::flight`'s steps, 0.2 s in all, or at once with Reduce Motion. A later flight ends this one.
    fn fly_avatar(&mut self, to: Rect, cx: &mut Context<Self>) {
        let Slot::Open(handle) = &self.avatar else { return };
        let handle = *handle;
        self.flight_gen = self.flight_gen.wrapping_add(1);
        let generation = self.flight_gen;
        let primary_height = cx.primary_display().map(|d| f32::from(d.bounds().size.height) as f64).unwrap_or(0.0);
        let goal = ScreenPoint { x: to.x, y: to.y };
        let from = handle
            .update(cx, |_, window, _| bounds_rect(window.bounds()))
            .map(|b| ScreenPoint { x: b.x, y: b.y })
            .unwrap_or(goal);
        let steps = ui::flight(from, goal, reduce_motion());
        if steps.len() == 1 {
            let _ = handle.update(cx, |_, window, _| move_window(window, goal, AVATAR_H as f64, primary_height));
            return;
        }
        let interval = Duration::from_secs_f64(ui::FLY_SECONDS / steps.len() as f64);
        cx.spawn(async move |this, cx| {
            for step in steps {
                cx.background_executor().timer(interval).await;
                let go = this.update(cx, |this, _| this.flight_gen == generation && !this.dragging);
                if !matches!(go, Ok(true)) {
                    return;
                }
                let _ = handle.update(cx, |_, window, _| move_window(window, step, AVATAR_H as f64, primary_height));
            }
        })
        .detach();
    }

    /// Watches Esc while there is a recording to drop, a task to stop or a drawing to clear, and not otherwise. It reads the keyboard
    /// state, so the app in front gets the key in every case.
    /// Whether Esc has something to do. In the mode the open microphone is not a recording to drop.
    fn esc_wanted(&self, cx: &App) -> bool {
        let model = self.model(cx);
        if self.mode.is_on() {
            return self.mode.esc_wanted(self.clock(), &model.mode_view());
        }
        model.esc_wanted(self.mic.is_some())
    }

    fn ensure_esc(&mut self, cx: &mut Context<Self>) {
        if self.esc_running || !self.esc_wanted(cx) {
            return;
        }
        let Some(setup) = self.state.read(cx).setup.clone() else { return };
        self.esc_running = true;
        cx.spawn(async move |this, cx| {
            // The key of the `listening.stopDesktopAgent` row, Esc unless the settings say otherwise. Read off the main thread.
            let key = cx
                .background_executor()
                .spawn(async move { setup.client.settings().map(|s| from_settings(&s, STOP_DESKTOP_AGENT_ID)).unwrap_or_default() })
                .await;
            // An Esc already held when this starts is not a press.
            let mut edge = KeyEdge::new(crate::global_esc::down(&key));
            loop {
                cx.background_executor().timer(Duration::from_millis(50)).await;
                let keep = this.update(cx, |this, cx| {
                    if !this.esc_wanted(cx) {
                        this.esc_running = false;
                        return false;
                    }
                    if edge.rose(crate::global_esc::down(&key)) {
                        this.esc_pressed(cx);
                    }
                    true
                });
                if !matches!(keep, Ok(true)) {
                    break;
                }
            }
        })
        .detach();
    }

    /// One press of Esc: drops the recording, else clears the drawing when no task runs, else stops the task.
    fn esc_pressed(&mut self, cx: &mut Context<Self>) {
        if self.mode.is_on() {
            let actions = self.mode.esc(self.clock(), &self.model(cx).mode_view());
            self.run_actions(actions, cx);
            return;
        }
        let action = self.model(cx).on_esc(self.mic.is_some());
        match action {
            EscAction::DropRecording => self.drop_recording(cx),
            EscAction::ClearInk | EscAction::Stop => {
                let Some(setup) = self.state.read(cx).setup.clone() else { return };
                std::thread::spawn(move || {
                    let _ = if action == EscAction::Stop { setup.client.desktop_agent_stop_by_esc() } else { setup.client.desktop_agent_clear_ink(false) };
                });
            }
            EscAction::Ignore => {}
        }
    }

    /// Starts the watch of the user's own mouse and keyboard while a run this device owns acts on this computer, and ends it when that
    /// stops (`input_watch::watch_wanted`). Nothing is watched or posted at any other time.
    fn sync_input_watch(&mut self, model: &AgentModel, cx: &App) {
        let mine = input_watch::run_is_mine(model);
        let setup = self.state.read(cx).setup.clone();
        // The switches are files, so they are read only when a run of this device is on, and again while a watch runs.
        let wanted = mine && setup.as_ref().is_some_and(|s| input_watch::watch_wanted(s.voice_agent_decision(), model));
        if !wanted {
            self.input_watch = None;
            self.input_watch_refused = false;
            return;
        }
        if self.input_watch.is_some() || self.input_watch_refused {
            return;
        }
        let Some(setup) = setup else { return };
        match InputWatch::start(Sender::to_server(setup.client.clone())) {
            Ok(watch) => self.input_watch = Some(watch),
            Err(_) => self.input_watch_refused = true,
        }
    }

    /// The displays as the flame's saved spot sees them: UUID in upper case, frame, main or not.
    fn displays(cx: &App) -> Vec<Display> {
        let primary = cx.primary_display().map(|d| d.id());
        cx.displays()
            .iter()
            .map(|d| {
                let b = d.bounds();
                Display {
                    id: d.uuid().map(|u| u.to_string().to_uppercase()).unwrap_or_else(|_| format!("{:?}", d.id())),
                    visible: Rect { x: f32::from(b.origin.x) as f64, y: f32::from(b.origin.y) as f64, width: f32::from(b.size.width) as f64, height: f32::from(b.size.height) as f64 },
                    is_main: Some(d.id()) == primary,
                }
            })
            .collect()
    }

    /// The drawing's windows follow the ink the server says: a new drawing, or the same one without its message, is new windows.
    fn sync_ink(&mut self, model: &AgentModel, cx: &mut Context<Self>) {
        let key = model.ink().map(|i| (i.id, i.message.is_some()));
        if key == self.ink_key {
            return;
        }
        let before = self.ink_key;
        self.ink_key = key;
        self.fade_gen = self.fade_gen.wrapping_add(1);
        // The drawing ended: its windows fade out over 0.8 s. A new drawing, or the same one without its message, replaces them at once.
        if ui::ink_change_fades(before, key, !self.ink_wins.is_empty()) {
            self.fade_ink(cx);
            return;
        }
        for win in std::mem::take(&mut self.ink_wins) {
            let _ = win.handle.update(cx, |_, window, _| window.remove_window());
        }
        let Some(shown) = model.ink().cloned() else { return };
        let displays = Self::displays(cx);
        let frames: Vec<Rect> = displays.iter().map(|d| d.visible).collect();
        let split = ui::split_by_display(&shown, &frames);
        let shown_at = Instant::now();
        for (index, part) in split.into_iter().enumerate() {
            if part.shapes.is_empty() && !part.message {
                continue;
            }
            let frame = frames[index];
            let has_message = part.message;
            let (agent, ink) = (cx.entity(), shown.clone());
            let task = cx.open_window(
                WindowOptions {
                    window_bounds: Some(WindowBounds::Windowed(rect_bounds(frame))),
                    titlebar: None,
                    focus: false,
                    show: true,
                    kind: WindowKind::PopUp,
                    is_movable: false,
                    is_resizable: false,
                    is_minimizable: false,
                    window_background: WindowBackgroundAppearance::Transparent,
                    app_id: Some("ai.ironpet.desktop".into()),
                    ..Default::default()
                },
                move |window, cx| {
                    crate::pet_frame::strip_frame(window);
                    prepare_ink(window);
                    cx.new(|_| InkView { agent, ink, frame, shown: part, shown_at, hover: false, fading_since: None })
                },
            );
            cx.spawn(async move |this, cx| {
                let Ok(handle) = task.await else { return };
                let _ = this.update(cx, |this, cx| {
                    if this.ink_key != key {
                        let _ = handle.update(cx, |_, window, _| window.remove_window());
                        return;
                    }
                    this.ink_wins.push(InkWin { handle, has_message });
                    if let Slot::Open(avatar) = &this.avatar {
                        let _ = avatar.update(cx, |_, window, _| lift(window));
                    }
                    if has_message {
                        this.ensure_pointer(cx);
                    }
                });
            })
            .detach();
        }
    }

    /// Fades the drawing's windows out and removes them. A new drawing before it ends removes them at once (`sync_ink`).
    fn fade_ink(&mut self, cx: &mut Context<Self>) {
        let generation = self.fade_gen;
        let began = Instant::now();
        for win in &self.ink_wins {
            let _ = win.handle.update(cx, |view, _, _| view.fading_since = Some(began));
        }
        cx.spawn(async move |this, cx| loop {
            cx.background_executor().timer(Duration::from_millis(16)).await;
            let keep = this.update(cx, |this, cx| {
                if this.fade_gen != generation {
                    return false;
                }
                let over = began.elapsed().as_secs_f64() >= ui::FADE_OUT;
                for win in &this.ink_wins {
                    if over {
                        let _ = win.handle.update(cx, |_, window, _| window.remove_window());
                    } else {
                        let _ = win.handle.update(cx, |_, _, vcx| vcx.notify());
                    }
                }
                if over {
                    this.ink_wins.clear();
                }
                !over
            });
            if !matches!(keep, Ok(true)) {
                break;
            }
        })
        .detach();
    }

    /// While the big message shows, the pointer is watched: on the message the window takes clicks (the x), everywhere else they pass.
    fn ensure_pointer(&mut self, cx: &mut Context<Self>) {
        if self.pointer_running {
            return;
        }
        self.pointer_running = true;
        cx.spawn(async move |this, cx| loop {
            cx.background_executor().timer(Duration::from_millis(40)).await;
            let keep = this.update(cx, |this, cx| {
                let keep = this.pointer_tick(cx);
                if !keep {
                    this.pointer_running = false;
                }
                keep
            });
            if !matches!(keep, Ok(true)) {
                break;
            }
        })
        .detach();
    }

    fn pointer_tick(&mut self, cx: &mut Context<Self>) -> bool {
        let mouse = global_mouse();
        let mut alive = self.avatar_pointer(mouse, cx);
        for win in self.ink_wins.iter().filter(|w| w.has_message) {
            let live = win
                .handle
                .update(cx, |view, window, vcx| {
                    let Some(pad) = view.pad() else { return false };
                    let elapsed = view.shown_at.elapsed().as_secs_f64();
                    let area = ui::message_close_area(&pad);
                    let inside = ui::message_closeable(elapsed)
                        && mouse.is_some_and(|(x, y)| area.contains(x - view.frame.x, y - view.frame.y));
                    if inside != view.hover {
                        view.hover = inside;
                        set_ignore_mouse(window, !inside);
                    }
                    // The message fades, so the window draws again until it is gone.
                    if elapsed < ui::MESSAGE_HOLD + ui::FADE_OUT + 0.1 {
                        vcx.notify();
                    }
                    elapsed < ui::MESSAGE_HOLD + ui::FADE_OUT + 0.1 || view.hover
                })
                .unwrap_or(false);
            alive |= live;
        }
        alive
    }

    /// The avatar window takes the mouse only while the pointer is on the circle (grown by 8 points) or the x, or a drag is on. Everywhere
    /// else the clicks pass to the app below. True while the avatar is open.
    fn avatar_pointer(&mut self, mouse: Option<(f64, f64)>, cx: &mut Context<Self>) -> bool {
        let Slot::Open(handle) = &self.avatar else { return false };
        let handle = *handle;
        let hit = self.dragging
            || match (mouse, self.avatar_at) {
                (Some((x, y)), Some(at)) => {
                    let x_button = Rect { x: AVATAR_W as f64 - 22.0, y: 0.0, width: 22.0, height: 22.0 };
                    ui::avatar_hit(ScreenPoint { x: x - at.x, y: y - at.y }, CIRCLE_AT, &x_button)
                }
                _ => false,
            };
        if hit == self.avatar_hover {
            return true;
        }
        self.avatar_hover = hit;
        let _ = handle.update(cx, |_, window, _| set_ignore_mouse(window, !hit));
        true
    }

    /// The x on the big message: it goes, and the marks stay when there are any. Without marks the drawing ends.
    pub fn message_closed(&mut self, cx: &mut Context<Self>) {
        let marks_left = self.model(cx).ink().is_some_and(|i| !i.shapes.is_empty());
        if !marks_left {
            // The message goes at once, with no fade.
            for win in std::mem::take(&mut self.ink_wins) {
                let _ = win.handle.update(cx, |_, window, _| window.remove_window());
            }
        }
        self.state.update(cx, |s, _| s.desktop_agent_clear_ink(marks_left));
    }

    /// The running time on the chip changes by the minute, so it draws again every 20 seconds while it shows the time.
    fn tick_chip(&mut self, cx: &mut Context<Self>) {
        if self.chip_ticking || !self.model(cx).chip().is_some_and(|c| c.show_time) {
            return;
        }
        self.chip_ticking = true;
        cx.spawn(async move |this, cx| loop {
            cx.background_executor().timer(Duration::from_secs(20)).await;
            let keep = this.update(cx, |this, cx| match &this.chip {
                Slot::Open(handle) if this.model(cx).chip().is_some_and(|c| c.show_time) => {
                    let _ = handle.update(cx, |_, _, vcx| vcx.notify());
                    true
                }
                _ => {
                    this.chip_ticking = false;
                    false
                }
            });
            if !matches!(keep, Ok(true)) {
                break;
            }
        })
        .detach();
    }

    /// Whether the person may drag the avatar now: no task runs.
    pub fn can_drag(&self, cx: &App) -> bool {
        self.model(cx).can_drag()
    }

    /// The person began to drag the avatar window. The platform moves it until the mouse goes up.
    pub fn drag_began(&mut self, cx: &mut Context<Self>) {
        self.dragging = true;
        self.drag_bounds = None;
        // A press with no move leaves nothing to drop. Without this the next move of the window, made by `sync`, would count as a drop.
        self.drag_gen = self.drag_gen.wrapping_add(1);
        let generation = self.drag_gen;
        cx.spawn(async move |this, cx| {
            cx.background_executor().timer(Duration::from_millis(1500)).await;
            let _ = this.update(cx, |this, _| {
                if this.drag_gen == generation && this.drag_bounds.is_none() {
                    this.dragging = false;
                }
            });
        })
        .detach();
    }

    /// The avatar window moved. While it is dragged, the drop is the moment the moves stop for a third of a second.
    pub fn avatar_moved(&mut self, bounds: Bounds<Pixels>, cx: &mut Context<Self>) {
        if !self.dragging {
            return;
        }
        self.drag_bounds = Some(bounds);
        self.drag_gen = self.drag_gen.wrapping_add(1);
        let generation = self.drag_gen;
        cx.spawn(async move |this, cx| {
            cx.background_executor().timer(Duration::from_millis(350)).await;
            let _ = this.update(cx, |this, cx| {
                if this.drag_gen == generation {
                    this.dropped(cx);
                }
            });
        })
        .detach();
    }

    /// The flame was dropped: its spot is saved, and the windows beside it move there.
    fn dropped(&mut self, cx: &mut Context<Self>) {
        self.dragging = false;
        let Some(bounds) = self.drag_bounds.take() else { return };
        let window = Rect {
            x: f32::from(bounds.origin.x) as f64,
            y: f32::from(bounds.origin.y) as f64,
            width: AVATAR_W as f64,
            height: AVATAR_H as f64,
        };
        let centre = ui::circle_center(&window, CIRCLE_AT);
        if let Some(home) = FlameHome::make(ScreenPoint { x: centre.x, y: centre.y }, &Self::displays(cx)) {
            self.avatar_at = Some(window);
            self.state.update(cx, |s, _| s.desktop_agent_drop(home));
        }
        self.sync(cx);
    }

    fn open<V: Render + 'static>(
        &mut self,
        bounds: Bounds<Pixels>,
        click_through: bool,
        build: impl FnOnce(&mut Window, &mut App) -> Entity<V> + 'static,
        set: fn(&mut Agent, Slot<V>),
        cx: &mut Context<Self>,
    ) {
        let task = cx.open_window(
            WindowOptions {
                window_bounds: Some(WindowBounds::Windowed(bounds)),
                titlebar: None,
                focus: false,
                show: true,
                kind: WindowKind::PopUp,
                is_movable: false,
                is_resizable: false,
                is_minimizable: false,
                window_background: WindowBackgroundAppearance::Transparent,
                app_id: Some("ai.ironpet.desktop".into()),
                ..Default::default()
            },
            move |window, cx| {
                crate::pet_frame::strip_frame(window);
                keep_out_of_screenshots(window);
                if click_through {
                    ignore_mouse(window);
                }
                build(window, cx)
            },
        );
        cx.spawn(async move |this, cx| {
            let slot = match task.await {
                Ok(handle) => Slot::Open(handle),
                Err(_) => Slot::Closed,
            };
            let _ = this.update(cx, |this, cx| {
                set(this, slot);
                // What the server said while the window opened.
                this.sync(cx);
            });
        })
        .detach();
    }
}

fn rect_bounds(rect: Rect) -> Bounds<Pixels> {
    Bounds::new(point(px(rect.x as f32), px(rect.y as f32)), size(px(rect.width as f32), px(rect.height.max(1.0) as f32)))
}

fn bounds_rect(bounds: Bounds<Pixels>) -> Rect {
    Rect {
        x: f32::from(bounds.origin.x) as f64,
        y: f32::from(bounds.origin.y) as f64,
        width: f32::from(bounds.size.width) as f64,
        height: f32::from(bounds.size.height) as f64,
    }
}

/// Whether a window opened at `was` is more than two points from where it should be now.
fn moved(was: Option<Rect>, now: Rect) -> bool {
    was.is_some_and(|w| (w.x - now.x).abs() > 2.0 || (w.y - now.y).abs() > 2.0)
}

fn close<V: 'static>(slot: &mut Slot<V>, cx: &mut App) {
    if let Slot::Open(handle) = std::mem::replace(slot, Slot::Closed) {
        let _ = handle.update(cx, |_, window, _| window.remove_window());
    }
}

/// Lets every click pass through the window to the app below it. The marker covers the display, and the person keeps working.
#[cfg(target_os = "macos")]
fn ignore_mouse(window: &Window) {
    set_ignore_mouse(window, true);
}

/// Lets clicks pass through the window (true) or takes them (false).
#[cfg(target_os = "macos")]
fn set_ignore_mouse(window: &Window, ignore: bool) {
    use objc2::msg_send;
    use objc2::runtime::{AnyObject, Bool};
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};

    let Ok(handle) = HasWindowHandle::window_handle(window) else { return };
    let RawWindowHandle::AppKit(appkit) = handle.as_raw() else { return };
    // SAFETY: the handle holds the window's NSView, alive while `window` is borrowed, and this runs on the main thread.
    unsafe {
        let view = appkit.ns_view.as_ptr() as *mut AnyObject;
        let panel: *mut AnyObject = msg_send![view, window];
        if !panel.is_null() {
            let _: () = msg_send![panel, setIgnoresMouseEvents: Bool::new(ignore)];
        }
    }
}

#[cfg(not(any(target_os = "macos", windows)))]
fn ignore_mouse(_window: &Window) {}

#[cfg(not(any(target_os = "macos", windows)))]
fn set_ignore_mouse(_window: &Window, _ignore: bool) {}

/// Leaves the window out of every screenshot and screen recording, so the agent never sees its own flame, card or marks.
#[cfg(target_os = "macos")]
fn keep_out_of_screenshots(window: &Window) {
    use objc2::msg_send;
    use objc2::runtime::AnyObject;
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};

    let Ok(handle) = HasWindowHandle::window_handle(window) else { return };
    let RawWindowHandle::AppKit(appkit) = handle.as_raw() else { return };
    // SAFETY: the handle holds the window's NSView, alive while `window` is borrowed, and this runs on the main thread.
    unsafe {
        let view = appkit.ns_view.as_ptr() as *mut AnyObject;
        let panel: *mut AnyObject = msg_send![view, window];
        if !panel.is_null() {
            // NSWindowSharingNone.
            let _: () = msg_send![panel, setSharingType: 0usize];
        }
    }
}

#[cfg(not(any(target_os = "macos", windows)))]
fn keep_out_of_screenshots(_window: &Window) {}

/// Moves the window so its top left corner is at `to` (y down from the main display's top left). AppKit's origin is the window's bottom
/// left corner, y up from the main display's bottom left.
#[cfg(target_os = "macos")]
fn move_window(window: &Window, to: ScreenPoint, height: f64, primary_height: f64) {
    use objc2::msg_send;
    use objc2::runtime::AnyObject;
    use objc2_foundation::NSPoint;
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};

    let Ok(handle) = HasWindowHandle::window_handle(window) else { return };
    let RawWindowHandle::AppKit(appkit) = handle.as_raw() else { return };
    // SAFETY: the handle holds the window's NSView, alive while `window` is borrowed, and this runs on the main thread.
    unsafe {
        let view = appkit.ns_view.as_ptr() as *mut AnyObject;
        let panel: *mut AnyObject = msg_send![view, window];
        if !panel.is_null() {
            let origin = NSPoint { x: to.x, y: primary_height - to.y - height };
            let _: () = msg_send![panel, setFrameOrigin: origin];
        }
    }
}

#[cfg(not(any(target_os = "macos", windows)))]
fn move_window(_window: &Window, _to: ScreenPoint, _height: f64, _primary_height: f64) {}

/// Whether the person asked the system for less motion.
#[cfg(target_os = "macos")]
fn reduce_motion() -> bool {
    use objc2::msg_send;
    use objc2::runtime::{AnyObject, Bool};

    // SAFETY: a plain query of the shared workspace, made on the main thread.
    unsafe {
        let workspace: *mut AnyObject = msg_send![objc2::class!(NSWorkspace), sharedWorkspace];
        if workspace.is_null() {
            return false;
        }
        let reduce: Bool = msg_send![workspace, accessibilityDisplayShouldReduceMotion];
        reduce.as_bool()
    }
}

#[cfg(not(any(target_os = "macos", windows)))]
fn reduce_motion() -> bool {
    false
}

/// An ink window passes clicks, sits one level under the avatar's and stays out of screenshots, as the Mac's ink panels do.
#[cfg(target_os = "macos")]
fn prepare_ink(window: &Window) {
    use objc2::msg_send;
    use objc2::runtime::AnyObject;
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};

    set_ignore_mouse(window, true);
    let Ok(handle) = HasWindowHandle::window_handle(window) else { return };
    let RawWindowHandle::AppKit(appkit) = handle.as_raw() else { return };
    // SAFETY: the handle holds the window's NSView, alive while `window` is borrowed, and this runs on the main thread.
    unsafe {
        let view = appkit.ns_view.as_ptr() as *mut AnyObject;
        let panel: *mut AnyObject = msg_send![view, window];
        if !panel.is_null() {
            let level: isize = msg_send![panel, level];
            let _: () = msg_send![panel, setLevel: level - 1];
            // NSWindowSharingNone.
            let _: () = msg_send![panel, setSharingType: 0usize];
        }
    }
}

#[cfg(not(any(target_os = "macos", windows)))]
fn prepare_ink(_window: &Window) {}

/// The pointer in screen points, y down from the main display's top left corner (CoreGraphics' space, the same as GPUI's).
#[cfg(target_os = "macos")]
fn global_mouse() -> Option<(f64, f64)> {
    use core_graphics::event::CGEvent;
    use core_graphics::event_source::{CGEventSource, CGEventSourceStateID};

    let source = CGEventSource::new(CGEventSourceStateID::CombinedSessionState).ok()?;
    let location = CGEvent::new(source).ok()?.location();
    Some((location.x, location.y))
}

#[cfg(not(any(target_os = "macos", windows)))]
fn global_mouse() -> Option<(f64, f64)> {
    None
}

// MARK: Windows
//
// The helper's windows on Windows are click-through (`WS_EX_LAYERED | WS_EX_TRANSPARENT`), never take focus (`WS_EX_NOACTIVATE`) and stay out
// of every capture (`WDA_EXCLUDEFROMCAPTURE`, Windows 10 version 2004 or later). Positions the agent works in are GPUI's logical ones, and
// `desktop_coords` converts them to the physical pixels Win32 uses, on the display that holds the point.

/// The window's own HWND, for the Win32 calls below. None where the handle is not a Win32 one.
#[cfg(windows)]
fn hwnd_of(window: &Window) -> Option<windows_sys::Win32::Foundation::HWND> {
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};

    let handle = HasWindowHandle::window_handle(window).ok()?;
    let RawWindowHandle::Win32(win32) = handle.as_raw() else { return None };
    Some(win32.hwnd.get() as windows_sys::Win32::Foundation::HWND)
}

/// Lets every click pass through the window to the app below it. The marker covers the display, and the person keeps working.
#[cfg(windows)]
fn ignore_mouse(window: &Window) {
    set_ignore_mouse(window, true);
}

/// Lets clicks pass through the window (true) or takes them (false). The window never takes focus either way.
#[cfg(windows)]
fn set_ignore_mouse(window: &Window, ignore: bool) {
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        GetWindowLongW, SetLayeredWindowAttributes, SetWindowLongW, GWL_EXSTYLE, LWA_ALPHA, WS_EX_LAYERED, WS_EX_NOACTIVATE, WS_EX_TRANSPARENT,
    };

    let Some(hwnd) = hwnd_of(window) else { return };
    // SAFETY: the handle is the window's own HWND, alive while `window` is borrowed, and this runs on the window's thread.
    unsafe {
        let style = GetWindowLongW(hwnd, GWL_EXSTYLE) as u32;
        let wanted = if ignore { style | WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_NOACTIVATE } else { (style | WS_EX_LAYERED | WS_EX_NOACTIVATE) & !WS_EX_TRANSPARENT };
        if wanted != style {
            SetWindowLongW(hwnd, GWL_EXSTYLE, wanted as i32);
            // A layered window draws nothing until it has its attributes. Fully opaque keeps the look as it was.
            SetLayeredWindowAttributes(hwnd, 0, 255, LWA_ALPHA);
        }
    }
}

/// Leaves the window out of every screenshot and screen recording, so the agent never sees its own flame, card or marks. Windows 10
/// before version 2004 does not know this, and the voice agent does not start there.
#[cfg(windows)]
fn keep_out_of_screenshots(window: &Window) {
    use windows_sys::Win32::UI::WindowsAndMessaging::SetWindowDisplayAffinity;

    /// `WDA_EXCLUDEFROMCAPTURE`.
    const EXCLUDE_FROM_CAPTURE: u32 = 0x11;
    let Some(hwnd) = hwnd_of(window) else { return };
    // SAFETY: the handle is the window's own HWND and this runs on the window's thread, after the window exists.
    unsafe { SetWindowDisplayAffinity(hwnd, EXCLUDE_FROM_CAPTURE) };
}

/// Moves the window so its top left corner is at `to`, a GPUI logical point.
#[cfg(windows)]
fn move_window(window: &Window, to: ScreenPoint, _height: f64, _primary_height: f64) {
    use windows_sys::Win32::UI::WindowsAndMessaging::{SetWindowPos, SWP_NOACTIVATE, SWP_NOSIZE, SWP_NOZORDER};

    let Some(hwnd) = hwnd_of(window) else { return };
    let Some((x, y)) = ironpet_shell_core::desktop_coords::logical_to_physical(&crate::desktop_control::displays(), to.x, to.y) else { return };
    // SAFETY: the handle is the window's own HWND. The call moves the window and leaves its size, its place in the stack and focus.
    unsafe { SetWindowPos(hwnd, std::ptr::null_mut(), x.round() as i32, y.round() as i32, 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE) };
}

/// Whether the person turned off animations in Windows (Settings, Accessibility, Visual effects).
#[cfg(windows)]
fn reduce_motion() -> bool {
    use windows_sys::Win32::UI::WindowsAndMessaging::SystemParametersInfoW;

    /// `SPI_GETCLIENTAREAANIMATION`.
    const GET_CLIENT_AREA_ANIMATION: u32 = 0x1042;
    let mut animations: i32 = 1;
    // SAFETY: the out parameter is a BOOL, which is what this query writes.
    let ok = unsafe { SystemParametersInfoW(GET_CLIENT_AREA_ANIMATION, 0, &mut animations as *mut i32 as *mut std::ffi::c_void, 0) } != 0;
    ok && animations == 0
}

/// An ink window passes clicks and stays out of screenshots. It sits in the topmost band, and the avatar is raised above it afterwards
/// (`lift`), because a window just made topmost lands on top of the band.
#[cfg(windows)]
fn prepare_ink(window: &Window) {
    set_ignore_mouse(window, true);
    keep_out_of_screenshots(window);
    stack(window, true);
}

/// Puts the window on top of the topmost band, without taking focus or moving it.
#[cfg(windows)]
fn lift(window: &Window) {
    stack(window, true);
}

#[cfg(windows)]
fn stack(window: &Window, topmost: bool) {
    use windows_sys::Win32::UI::WindowsAndMessaging::{SetWindowPos, HWND_NOTOPMOST, HWND_TOPMOST, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE};

    let Some(hwnd) = hwnd_of(window) else { return };
    // SAFETY: the handle is the window's own HWND. The call only changes the z-order.
    unsafe { SetWindowPos(hwnd, if topmost { HWND_TOPMOST } else { HWND_NOTOPMOST }, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE) };
}

#[cfg(not(windows))]
fn lift(_window: &Window) {}

/// The pointer as a GPUI logical point: `GetCursorPos` gives physical pixels of the virtual screen.
#[cfg(windows)]
fn global_mouse() -> Option<(f64, f64)> {
    use windows_sys::Win32::Foundation::POINT;
    use windows_sys::Win32::UI::WindowsAndMessaging::GetCursorPos;

    crate::screen_capture::aware();
    let mut at = POINT { x: 0, y: 0 };
    // SAFETY: `at` is a valid out pointer.
    if unsafe { GetCursorPos(&mut at) } == 0 {
        return None;
    }
    ironpet_shell_core::desktop_coords::physical_to_logical(&crate::desktop_control::displays(), f64::from(at.x), f64::from(at.y))
}
