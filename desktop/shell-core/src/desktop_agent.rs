//! The voice agent that controls the Mac. The server runs it and publishes a view after each change. This module reads that view and
//! decides what the desktop app draws: the avatar, the card with its buttons, the marker where the agent acts and the label. It also
//! has the requests the shortcut, the card and the x send. The server is a Mac, Windows or Linux computer with the agent on. A phone or a
//! device without Full control gets 403, and the app then shows nothing.

use serde::Deserialize;
use serde_json::json;

use crate::client::{Client, ClientError};

/// How the avatar looks, as the server names it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Look {
    Listening,
    Hearing,
    GotIt,
    Thinking,
    ActingClick,
    ActingTyping,
    Asking,
    Done,
    Failed,
    Stopped,
    /// Also what a look this app does not know draws.
    #[default]
    #[serde(other)]
    Off,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Mode {
    Listening,
    Working,
    Paused,
    Asking,
    Finished,
    Failed,
    #[default]
    #[serde(other)]
    Idle,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Companion {
    Star,
    Heart,
    #[default]
    #[serde(other)]
    Flame,
}

#[derive(Debug, Clone, Copy, PartialEq, Default, Deserialize)]
pub struct Point {
    pub x: f64,
    pub y: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Default, Deserialize)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl Rect {
    pub fn contains(&self, x: f64, y: f64) -> bool {
        x >= self.x && x < self.x + self.width && y >= self.y && y < self.y + self.height
    }

    pub fn center(&self) -> Point {
        Point { x: self.x + self.width / 2.0, y: self.y + self.height / 2.0 }
    }

    /// The rectangle grown on each side by this fraction of its width and of its height.
    pub fn grown_by(&self, fraction: f64) -> Rect {
        Rect { x: self.x - self.width * fraction, y: self.y - self.height * fraction, width: self.width * (1.0 + 2.0 * fraction), height: self.height * (1.0 + 2.0 * fraction) }
    }

    /// The rectangle grown by `by` on every side (shrunk when negative).
    pub fn grown(&self, by: f64) -> Rect {
        Rect { x: self.x - by, y: self.y - by, width: self.width + 2.0 * by, height: self.height + 2.0 * by }
    }
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct CardButton {
    pub title: String,
    /// `yes`, `no` or `settings`.
    pub role: String,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct Card {
    /// `question` or `failure`.
    #[serde(default)]
    pub kind: String,
    pub text: String,
    #[serde(default)]
    pub buttons: Vec<CardButton>,
    #[serde(default)]
    pub hint: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct Target {
    /// `outline` around a frame or `ring` around a point.
    pub shape: String,
    #[serde(default)]
    pub frame: Option<Rect>,
    #[serde(default)]
    pub point: Option<Point>,
    #[serde(default)]
    pub label: String,
    /// `none`, `click`, `typing` or `drag`.
    #[serde(default)]
    pub effect: String,
}

/// What an ink shape is, as the `draw` tool names it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ShapeKind {
    Box,
    Circle,
    Arrow,
    Underline,
    Line,
    Text,
    Highlight,
    Step,
    /// A kind this app does not know draws nothing.
    #[default]
    #[serde(other)]
    Unknown,
}

/// One mark of the `draw` tool, in screen points (y down from the first display's top left corner).
#[derive(Debug, Clone, PartialEq, Default, Deserialize)]
pub struct InkShape {
    #[serde(default)]
    pub kind: ShapeKind,
    /// Box, circle, underline and highlight: the area.
    #[serde(default)]
    pub rect: Option<Rect>,
    /// Arrow: from and to. Line: the path. Text and step: the anchor.
    #[serde(default)]
    pub points: Vec<Point>,
    #[serde(default)]
    pub label: String,
    /// Step: the number in the badge.
    #[serde(default)]
    pub number: i64,
}

/// The marks the agent's `draw` tool drew, and the big message.
#[derive(Debug, Clone, PartialEq, Default, Deserialize)]
pub struct Ink {
    #[serde(default)]
    pub id: i64,
    #[serde(default)]
    pub shapes: Vec<InkShape>,
    #[serde(default)]
    pub message: Option<String>,
    /// The window the marks are on. The message goes to the display holding its centre.
    #[serde(default)]
    pub window: Option<Rect>,
}

/// The running task, for the chip by the avatar.
#[derive(Debug, Clone, PartialEq, Default, Deserialize)]
pub struct Chip {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub title: String,
    /// Seconds since 1970 when the task began.
    #[serde(default)]
    pub started_at: f64,
    /// The end the model stated, such as "game over".
    #[serde(default)]
    pub until: Option<String>,
    /// `desktopControl.showTaskTime`.
    #[serde(default)]
    pub show_time: bool,
}

/// The flame's saved resting spot: a display (its UUID, upper case) and fractions of its visible frame from the left and from the bottom.
#[derive(Debug, Clone, PartialEq, Default, Deserialize)]
pub struct FlameHome {
    pub display_id: String,
    pub x: f64,
    pub y: f64,
}

/// A line of the view for the app to read aloud. `id` grows with every line, also across a restart of the server.
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct Speak {
    pub id: i64,
    pub text: String,
}

/// `GET /v1/desktop-agent`.
#[derive(Debug, Clone, PartialEq, Default, Deserialize)]
pub struct View {
    #[serde(default)]
    pub revision: i64,
    #[serde(default)]
    pub mode: Mode,
    #[serde(default)]
    pub look: Look,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub detail: String,
    #[serde(default)]
    pub label: Option<String>,
    #[serde(default)]
    pub card: Option<Card>,
    #[serde(default)]
    pub flame: Option<Point>,
    #[serde(default)]
    pub target: Option<Target>,
    #[serde(default)]
    pub thinking: bool,
    #[serde(default)]
    pub can_resume: bool,
    /// Desktop mode is on: the microphone stays open between requests.
    #[serde(default)]
    pub mode_on: bool,
    #[serde(default)]
    pub companion: Companion,
    /// The `draw` tool's marks. Read with `?part=ink`, so a stroke does not re-read the rest.
    #[serde(default)]
    pub ink: Option<Ink>,
    /// A line the app reads aloud with the saved voice. Its audio is `POST /v1/desktop-agent/speech/:id`.
    #[serde(default)]
    pub speak: Option<Speak>,
    /// The running task. Read with `?part=chip`.
    #[serde(default)]
    pub chip: Option<Chip>,
    #[serde(default)]
    pub flame_home: Option<FlameHome>,
    /// The phrase "Hey <name>" that wakes the agent, when the wake word is on for it.
    #[serde(default)]
    pub wake_name: Option<String>,
    /// Which device the run belongs to, from this device's side: `you` or `other`. Absent while nothing runs, and from a server that does
    /// not name owners.
    #[serde(default)]
    pub owner: Option<String>,
    /// How many earlier requests the next one carries along. Absent from a server that does not count them.
    #[serde(default, rename = "earlierRequests")]
    pub earlier_requests: Option<i64>,
}

impl View {
    /// What this computer draws. A run that belongs to another computer draws nothing here: the avatar, the card, the marker, the ink,
    /// the chip and the flame stay away. The settings the view carries (the flame's home, the wake phrase) stay.
    pub fn for_this_computer(self) -> View {
        if self.owner.as_deref() != Some("other") {
            return self;
        }
        View {
            revision: self.revision,
            companion: self.companion,
            flame_home: self.flame_home,
            wake_name: self.wake_name,
            owner: self.owner,
            // A count of requests, not the run: the pet menu still says how many the agent remembers.
            earlier_requests: self.earlier_requests,
            ..View::default()
        }
    }
}

/// What a press on the card, the x or the shortcut asks of the agent.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Action {
    Approve,
    Deny,
    Stop,
    Resume,
    /// Opens Settings in this app. The server has no route for it.
    OpenSettings,
}

impl Action {
    /// The route that carries the action out, or `None` when the app does it itself.
    pub fn path(self) -> Option<&'static str> {
        match self {
            Action::Approve => Some("/v1/desktop-agent/approve"),
            Action::Deny => Some("/v1/desktop-agent/deny"),
            Action::Stop => Some("/v1/desktop-agent/stop"),
            Action::Resume => Some("/v1/desktop-agent/resume"),
            Action::OpenSettings => None,
        }
    }

    /// The action of a card button's role.
    pub fn of_role(role: &str) -> Option<Action> {
        match role {
            "yes" => Some(Action::Approve),
            "no" => Some(Action::Deny),
            "settings" => Some(Action::OpenSettings),
            _ => None,
        }
    }
}

/// The colour of the avatar and the one character on it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AvatarStyle {
    /// `0xRRGGBB`.
    pub colour: u32,
    pub glyph: &'static str,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CardButtonModel {
    pub title: String,
    pub action: Action,
    /// The No button is quiet. The others are filled.
    pub quiet: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CardModel {
    pub text: String,
    pub hint: Option<String>,
    pub failure: bool,
    pub buttons: Vec<CardButtonModel>,
}

/// The marker to draw: an outline around a frame or a ring around a point, in screen points.
#[derive(Debug, Clone, PartialEq)]
pub enum Marker {
    Outline { frame: Rect, label: String, effect: String },
    Ring { point: Point, label: String, effect: String },
}

/// Holds the latest view and answers what to draw.
#[derive(Debug, Clone, Default)]
pub struct AgentModel {
    view: View,
}

impl AgentModel {
    pub fn new() -> Self {
        Self::default()
    }

    /// Takes a view the server sent. False when it is the one already shown.
    pub fn apply(&mut self, view: View) -> bool {
        if view == self.view {
            return false;
        }
        self.view = view;
        true
    }

    /// Takes one part of the view. `ink` and `chip` replace only that part, `state` everything but those two, and no part (a read of
    /// the whole view, or an event of an older server) everything. False when nothing changed.
    pub fn apply_part(&mut self, part: Option<&str>, view: View) -> bool {
        match part {
            Some("ink") => {
                let changed = self.view.ink != view.ink;
                self.view.ink = view.ink;
                changed
            }
            Some("chip") => {
                let changed = self.view.chip != view.chip;
                self.view.chip = view.chip;
                changed
            }
            Some("state") => {
                let mut next = view;
                next.ink = self.view.ink.take();
                next.chip = self.view.chip.take();
                self.apply(next)
            }
            _ => self.apply(view),
        }
    }

    pub fn ink(&self) -> Option<&Ink> {
        self.view.ink.as_ref().filter(|ink| !ink.shapes.is_empty() || ink.message.is_some())
    }

    pub fn chip(&self) -> Option<&Chip> {
        self.view.chip.as_ref()
    }

    pub fn flame_home(&self) -> Option<&FlameHome> {
        self.view.flame_home.as_ref()
    }

    /// The phrase that wakes the agent, or None when its wake word is off.
    pub fn wake_name(&self) -> Option<&str> {
        self.view.wake_name.as_deref().filter(|n| !n.is_empty())
    }

    /// Whether the flame may be dragged: it shows, and no task runs. The Mac's `canDrag(taskRunning:)`.
    pub fn can_drag(&self) -> bool {
        self.avatar_visible() && !self.busy() && self.view.chip.is_none()
    }

    /// The remembered resting spot after a drop, until the server's own read replaces it.
    pub fn set_flame_home(&mut self, home: Option<FlameHome>) {
        self.view.flame_home = home;
    }

    pub fn view(&self) -> &View {
        &self.view
    }

    /// The avatar shows for every look but Off.
    pub fn avatar_visible(&self) -> bool {
        self.view.look != Look::Off
    }

    pub fn avatar_style(&self) -> AvatarStyle {
        style_of(self.view.look)
    }

    /// The line under the avatar: the status label, else the title.
    pub fn label(&self) -> Option<String> {
        self.view.label.clone().filter(|l| !l.is_empty()).or_else(|| Some(self.view.title.clone()).filter(|t| !t.is_empty()))
    }

    pub fn card(&self) -> Option<CardModel> {
        let card = self.view.card.as_ref()?;
        let buttons = card
            .buttons
            .iter()
            .filter_map(|b| Some(CardButtonModel { title: b.title.clone(), action: Action::of_role(&b.role)?, quiet: b.role == "no" }))
            .collect();
        Some(CardModel { text: card.text.clone(), hint: card.hint.clone(), failure: card.kind == "failure", buttons })
    }

    pub fn marker(&self) -> Option<Marker> {
        let target = self.view.target.as_ref()?;
        match (target.shape.as_str(), target.frame, target.point) {
            ("outline", Some(frame), _) => Some(Marker::Outline { frame, label: target.label.clone(), effect: target.effect.clone() }),
            ("ring", _, Some(point)) => Some(Marker::Ring { point, label: target.label.clone(), effect: target.effect.clone() }),
            _ => None,
        }
    }

    /// Whether the shortcut ends a running request. While the agent works, asks or waits paused, a press is not a new request.
    pub fn busy(&self) -> bool {
        matches!(self.view.mode, Mode::Working | Mode::Asking | Mode::Paused)
    }

    /// What one Esc does, after the Mac's `escapePressed`. `recording` is whether this app holds an open recording. A recording is
    /// dropped. Else marks with no running task are cleared and nothing else happens. Else a running, asking or paused request stops.
    pub fn on_esc(&self, recording: bool) -> EscAction {
        if recording {
            EscAction::DropRecording
        } else if self.busy() {
            EscAction::Stop
        } else if self.ink().is_some() {
            EscAction::ClearInk
        } else {
            EscAction::Ignore
        }
    }

    /// Whether Esc has anything to do now. While it has not, the key is not watched at all.
    pub fn esc_wanted(&self, recording: bool) -> bool {
        self.on_esc(recording) != EscAction::Ignore
    }

    /// What the shortcut asks when a press arrives: idle and finished states start a recording, a paused agent resumes, a running
    /// one stops.
    pub fn on_press(&self) -> OnPress {
        match self.view.mode {
            Mode::Paused if self.view.can_resume => OnPress::Act(Action::Resume),
            Mode::Working | Mode::Asking | Mode::Paused => OnPress::Act(Action::Stop),
            Mode::Listening => OnPress::Finish,
            Mode::Idle | Mode::Finished | Mode::Failed => OnPress::Record,
        }
    }
}

impl AgentModel {
    /// Desktop mode is on, as the server says.
    pub fn mode_on(&self) -> bool {
        self.view.mode_on
    }

    /// How many earlier requests the next one carries along, when the server says.
    pub fn earlier_requests(&self) -> Option<i64> {
        self.view.earlier_requests
    }

    /// What the desktop mode machine reads from the view.
    pub fn mode_view(&self) -> crate::desktop_mode::ModeView {
        crate::desktop_mode::ModeView {
            mode_on: self.view.mode_on,
            busy: self.busy(),
            paused_resumable: self.view.mode == Mode::Paused && self.view.can_resume,
            ink: self.ink().is_some(),
            speak: self.view.speak.as_ref().map(|line| line.id),
        }
    }
}

impl Look {
    /// Whether the ring shows: while the microphone is open, in any look that is on screen. With the mode on the ring stays through the
    /// Done, Failed and Stopped looks, because it shows that the helper listens. The Mac's `DesktopAvatarLook.showsRing(micOpen:modeOn:)`.
    pub fn shows_ring(self, mic_open: bool, mode_on: bool) -> bool {
        if !mic_open || self == Look::Off {
            return false;
        }
        mode_on || !matches!(self, Look::Done | Look::Failed | Look::Stopped)
    }
}

/// What one press of Esc does to the voice agent.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EscAction {
    /// Throw the open recording away and send nothing.
    DropRecording,
    /// Fade the drawing out. Listening and tasks stay as they are.
    ClearInk,
    /// End the running, asking or paused request.
    Stop,
    /// Nothing to do, so the app in front keeps the key.
    Ignore,
}

/// What a press of the Desktop agent shortcut does.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OnPress {
    /// Start recording a request.
    Record,
    /// End the recording and send it.
    Finish,
    /// A request runs: send this action.
    Act(Action),
}

/// The avatar's colour and glyph for a look. Warm orange as the Mac's flame, yellow while it asks, green when done, red on failure.
pub fn style_of(look: Look) -> AvatarStyle {
    let (colour, glyph) = match look {
        Look::Off => (0x8E8E93, ""),
        Look::Listening | Look::Hearing => (0xFF9E33, "\u{25CF}"),
        Look::GotIt => (0xFF9E33, "!"),
        Look::Thinking => (0xFF9E33, "\u{2026}"),
        Look::ActingClick => (0xFF9E33, "\u{2196}"),
        Look::ActingTyping => (0xFF9E33, "\u{270E}"),
        Look::Asking => (0xFFCC00, "?"),
        Look::Done => (0x30D158, "\u{2713}"),
        Look::Failed => (0xFF453A, "\u{2715}"),
        Look::Stopped => (0x8E8E93, "\u{25A0}"),
    };
    AvatarStyle { colour, glyph }
}

impl Client {
    /// `GET /v1/desktop-agent`: the view to draw. A server that cannot run the agent answers 503, and any other paired device 403.
    pub fn desktop_agent(&self) -> Result<View, ClientError> {
        self.get("/v1/desktop-agent")
    }

    /// `POST /v1/desktop-agent/listening`: the recording started.
    pub fn desktop_agent_listening(&self) -> Result<(), ClientError> {
        self.post::<serde_json::Value>("/v1/desktop-agent/listening", json!({})).map(|_| ())
    }

    /// `POST /v1/desktop-agent/start` with the recording as a WAV. The answer comes at once, and the states follow as events.
    pub fn desktop_agent_start_clip(&self, wav: &[u8]) -> Result<(), ClientError> {
        self.post_bytes::<serde_json::Value>("/v1/desktop-agent/start", "audio/wav", wav).map(|_| ())
    }

    /// `POST /v1/desktop-agent/heard` with a sentence said while a task runs. The answer is what the server made of it: `stopped`,
    /// `paused`, `ignored` or `own_voice`. A server without the route answers 404.
    pub fn desktop_agent_heard(&self, wav: &[u8]) -> Result<String, ClientError> {
        let reply: serde_json::Value = self.post_bytes("/v1/desktop-agent/heard", "audio/wav", wav)?;
        Ok(reply.get("outcome").and_then(|v| v.as_str()).unwrap_or("ignored").to_string())
    }

    /// `POST /v1/desktop-agent/speech/:id`: the audio of a line of the view, as WAV chunks to play in order. Empty when the server cannot
    /// speak.
    pub fn desktop_agent_speech(&self, id: i64) -> Result<Vec<Vec<u8>>, ClientError> {
        use base64::Engine;
        let reply: serde_json::Value = self.post(&format!("/v1/desktop-agent/speech/{id}"), json!({}))?;
        Ok(reply
            .get("chunks")
            .and_then(|c| c.as_array())
            .map(|list| {
                list.iter().filter_map(|c| c.as_str()).filter_map(|c| base64::engine::general_purpose::STANDARD.decode(c).ok()).collect()
            })
            .unwrap_or_default())
    }

    /// `POST /v1/desktop-agent/speech/:id/ended`: the line finished playing, so the server counts the echo's tail from now.
    pub fn desktop_agent_speech_ended(&self, id: i64) -> Result<(), ClientError> {
        self.post::<serde_json::Value>(&format!("/v1/desktop-agent/speech/{id}/ended"), json!({})).map(|_| ())
    }

    /// `GET /v1/desktop-agent?part=`: `ink`, `chip` or `state`, so a stroke of ink does not re-read the card and the avatar.
    pub fn desktop_agent_part(&self, part: &str) -> Result<View, ClientError> {
        self.get(&format!("/v1/desktop-agent?part={part}"))
    }

    /// `POST /v1/desktop-agent/ink/clear`: the x on the big message. With `message_only` and marks left, only the message goes.
    pub fn desktop_agent_clear_ink(&self, message_only: bool) -> Result<(), ClientError> {
        self.post::<serde_json::Value>("/v1/desktop-agent/ink/clear", json!({ "message_only": message_only })).map(|_| ())
    }

    /// `POST /v1/desktop-agent/stop` with `{"by":"esc"}`, so the server records that Esc ended the task.
    pub fn desktop_agent_stop_by_esc(&self) -> Result<(), ClientError> {
        self.post::<serde_json::Value>("/v1/desktop-agent/stop", json!({ "by": "esc" })).map(|_| ())
    }

    /// `POST /v1/desktop-agent/mode`: turns desktop mode on, or off for `reason` (see `desktop_mode::OffReason::tag`). The server stops a
    /// running task when the mode turns off.
    pub fn desktop_agent_mode(&self, on: bool, reason: Option<&str>) -> Result<(), ClientError> {
        let body = match reason {
            Some(reason) if !on => json!({ "on": false, "reason": reason }),
            _ => json!({ "on": on }),
        };
        self.post::<serde_json::Value>("/v1/desktop-agent/mode", body).map(|_| ())
    }

    /// `POST /v1/desktop-agent/new-conversation`: the next request starts with no earlier ones, the pet menu's "New desktop conversation".
    pub fn desktop_agent_new_conversation(&self) -> Result<(), ClientError> {
        self.post::<serde_json::Value>("/v1/desktop-agent/new-conversation", json!({})).map(|_| ())
    }

    /// `POST /v1/desktop-agent/task/stop`: the x on the task chip.
    pub fn desktop_agent_stop_task(&self) -> Result<(), ClientError> {
        self.post::<serde_json::Value>("/v1/desktop-agent/task/stop", json!({})).map(|_| ())
    }

    /// `POST /v1/desktop-agent/flame-home`: where the flame was dropped, or `None` for beside the pet.
    pub fn desktop_agent_set_flame_home(&self, home: Option<&FlameHome>) -> Result<(), ClientError> {
        let body = match home {
            Some(h) => json!({ "display_id": h.display_id, "x": h.x, "y": h.y }),
            None => json!({ "clear": true }),
        };
        self.post::<serde_json::Value>("/v1/desktop-agent/flame-home", body).map(|_| ())
    }

    /// `POST /v1/desktop-agent/start` with words instead of a recording.
    pub fn desktop_agent_start_text(&self, transcript: &str) -> Result<(), ClientError> {
        self.post::<serde_json::Value>("/v1/desktop-agent/start", json!({ "transcript": transcript })).map(|_| ())
    }

    /// Sends a card button, the x or the shortcut. `OpenSettings` has no route and does nothing here.
    pub fn desktop_agent_act(&self, action: Action) -> Result<(), ClientError> {
        match action.path() {
            Some(path) => self.post::<serde_json::Value>(path, json!({})).map(|_| ()),
            None => Ok(()),
        }
    }

    /// `POST /v1/desktop-agent/areas`: the screen frames of the card and the avatar, so a click of the agent never lands on them.
    pub fn desktop_agent_areas(&self, areas: &[Rect]) -> Result<(), ClientError> {
        let list: Vec<_> = areas.iter().map(|r| json!({ "x": r.x, "y": r.y, "width": r.width, "height": r.height })).collect();
        self.post::<serde_json::Value>("/v1/desktop-agent/areas", json!({ "areas": list })).map(|_| ())
    }
}

/// A recording as a WAV file: 16 kHz, mono, 16-bit samples, which is what `start` takes.
pub fn wav_bytes(samples: &[i16]) -> Vec<u8> {
    let rate = crate::voice::SAMPLE_RATE;
    let data = (samples.len() * 2) as u32;
    let mut out = Vec::with_capacity(44 + samples.len() * 2);
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&(36 + data).to_le_bytes());
    out.extend_from_slice(b"WAVEfmt ");
    out.extend_from_slice(&16u32.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&rate.to_le_bytes());
    out.extend_from_slice(&(rate * 2).to_le_bytes());
    out.extend_from_slice(&2u16.to_le_bytes());
    out.extend_from_slice(&16u16.to_le_bytes());
    out.extend_from_slice(b"data");
    out.extend_from_slice(&data.to_le_bytes());
    for sample in samples {
        out.extend_from_slice(&sample.to_le_bytes());
    }
    out
}

/// The answer to a read of the view that is no reason to show an error: the server is not a Mac, or the agent is off.
pub fn is_quiet_failure(error: &ClientError) -> bool {
    matches!(error, ClientError::Api { status: 503 | 403 | 404, .. })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::client::fake::serve;

    fn view(json: &str) -> View {
        serde_json::from_str(json).unwrap()
    }

    #[test]
    fn each_state_the_server_names_gives_its_look() {
        for (name, look) in [
            ("off", Look::Off),
            ("listening", Look::Listening),
            ("hearing", Look::Hearing),
            ("gotIt", Look::GotIt),
            ("thinking", Look::Thinking),
            ("actingClick", Look::ActingClick),
            ("actingTyping", Look::ActingTyping),
            ("asking", Look::Asking),
            ("done", Look::Done),
            ("failed", Look::Failed),
            ("stopped", Look::Stopped),
        ] {
            let mut model = AgentModel::new();
            model.apply(view(&format!(r#"{{"revision":1,"look":"{name}"}}"#)));
            assert_eq!(model.view().look, look, "{name}");
            assert_eq!(model.avatar_visible(), look != Look::Off, "{name}");
        }
        assert_eq!(view(r#"{"look":"somethingNew"}"#).look, Look::Off, "an unknown look draws nothing");
    }

    #[test]
    fn a_view_owned_by_another_computer_draws_nothing_here_and_one_owned_by_this_computer_draws_everything() {
        let full = r#"{"revision":7,"look":"actingClick","mode":"working","title":"Working","owner":"OWNER","mode_on":true,
            "target":{"shape":"outline","frame":{"x":10,"y":20,"width":30,"height":40},"effect":"click"},
            "card":{"kind":"approval","text":"Send it?","buttons":[]},"flame":{"x":5,"y":6},"flame_home":{"display_id":"1","x":0.5,"y":0.5},"wake_name":"Mochi",
            "chip":{"id":"t","title":"Task","started_at":1.0,"show_time":true},"ink":{"id":1,"shapes":[]}}"#;
        let mine = view(&full.replace("OWNER", "you")).for_this_computer();
        let mut model = AgentModel::new();
        model.apply(mine);
        assert_eq!(model.view().look, Look::ActingClick);
        assert!(model.view().target.is_some() && model.view().card.is_some() && model.view().flame.is_some() && model.view().chip.is_some());

        let theirs = view(&full.replace("OWNER", "other")).for_this_computer();
        assert_eq!(theirs.revision, 7);
        assert_eq!(theirs.wake_name.as_deref(), Some("Mochi"), "the settings the view carries stay");
        assert!(theirs.flame_home.is_some());
        let mut model = AgentModel::new();
        model.apply(theirs);
        assert_eq!(model.view().look, Look::Off);
        assert!(!model.avatar_visible());
        assert!(model.view().target.is_none() && model.view().card.is_none() && model.view().flame.is_none());
        assert!(model.view().chip.is_none() && model.view().ink.is_none() && !model.view().mode_on && model.view().title.is_empty());
        // A server that names no owner draws as before.
        assert_eq!(view(r#"{"look":"done"}"#).for_this_computer().look, Look::Done);
    }

    #[test]
    fn a_look_has_its_own_colour_and_glyph() {
        assert_eq!(style_of(Look::Asking).colour, 0xFFCC00);
        assert_eq!(style_of(Look::Done).glyph, "\u{2713}");
        assert_eq!(style_of(Look::Failed).colour, 0xFF453A);
        assert_ne!(style_of(Look::Done), style_of(Look::Failed));
        assert_eq!(style_of(Look::Off).glyph, "");
    }

    #[test]
    fn the_question_card_has_buttons_that_map_to_actions() {
        let mut model = AgentModel::new();
        model.apply(view(
            r#"{"revision":4,"mode":"asking","look":"asking","title":"Asking","card":{"kind":"question","text":"Send this message to Ana?","buttons":[{"title":"Yes","role":"yes"},{"title":"No","role":"no"}],"hint":"Or say yes or no."}}"#,
        ));
        let card = model.card().unwrap();
        assert_eq!(card.text, "Send this message to Ana?");
        assert!(!card.failure);
        assert_eq!(card.hint.as_deref(), Some("Or say yes or no."));
        assert_eq!(
            card.buttons,
            [
                CardButtonModel { title: "Yes".into(), action: Action::Approve, quiet: false },
                CardButtonModel { title: "No".into(), action: Action::Deny, quiet: true },
            ]
        );
        assert!(model.busy());
    }

    #[test]
    fn a_failure_card_offers_settings_and_the_app_opens_it() {
        let mut model = AgentModel::new();
        model.apply(view(
            r#"{"revision":2,"mode":"failed","look":"failed","card":{"kind":"failure","text":"No key","buttons":[{"title":"Open Settings","role":"settings"}]}}"#,
        ));
        let card = model.card().unwrap();
        assert!(card.failure);
        assert_eq!(card.buttons[0].action, Action::OpenSettings);
        assert_eq!(Action::OpenSettings.path(), None);
    }

    #[test]
    fn the_marker_is_an_outline_around_a_frame_or_a_ring_around_a_point() {
        let mut model = AgentModel::new();
        model.apply(view(r#"{"revision":1,"target":{"shape":"outline","frame":{"x":10,"y":20,"width":100,"height":40},"label":"Send","effect":"click"}}"#));
        assert_eq!(
            model.marker(),
            Some(Marker::Outline { frame: Rect { x: 10.0, y: 20.0, width: 100.0, height: 40.0 }, label: "Send".into(), effect: "click".into() })
        );
        model.apply(view(r#"{"revision":2,"target":{"shape":"ring","point":{"x":5,"y":6},"label":"","effect":"none"}}"#));
        assert!(matches!(model.marker(), Some(Marker::Ring { point: Point { x: 5.0, y: 6.0 }, .. })));
        model.apply(view(r#"{"revision":3,"target":{"shape":"ring","label":""}}"#));
        assert_eq!(model.marker(), None, "a ring with no point cannot be drawn");
        model.apply(view(r#"{"revision":4}"#));
        assert_eq!(model.marker(), None);
    }

    #[test]
    fn the_label_is_the_status_line_or_the_title() {
        let mut model = AgentModel::new();
        model.apply(view(r#"{"revision":1,"title":"Thinking","label":"Reading the window"}"#));
        assert_eq!(model.label().as_deref(), Some("Reading the window"));
        model.apply(view(r#"{"revision":2,"title":"Thinking"}"#));
        assert_eq!(model.label().as_deref(), Some("Thinking"));
        model.apply(view(r#"{"revision":3}"#));
        assert_eq!(model.label(), None);
    }

    #[test]
    fn the_same_view_twice_changes_nothing() {
        let mut model = AgentModel::new();
        assert!(model.apply(view(r#"{"revision":1,"look":"thinking"}"#)));
        assert!(!model.apply(view(r#"{"revision":1,"look":"thinking"}"#)));
    }

    #[test]
    fn the_shortcut_records_finishes_stops_or_resumes_by_mode() {
        let press = |json: &str| {
            let mut model = AgentModel::new();
            model.apply(view(json));
            model.on_press()
        };
        assert_eq!(press(r#"{"mode":"idle"}"#), OnPress::Record);
        assert_eq!(press(r#"{"mode":"finished","look":"done"}"#), OnPress::Record);
        assert_eq!(press(r#"{"mode":"failed"}"#), OnPress::Record);
        assert_eq!(press(r#"{"mode":"listening"}"#), OnPress::Finish);
        assert_eq!(press(r#"{"mode":"working"}"#), OnPress::Act(Action::Stop));
        assert_eq!(press(r#"{"mode":"asking"}"#), OnPress::Act(Action::Stop));
        assert_eq!(press(r#"{"mode":"paused","can_resume":true}"#), OnPress::Act(Action::Resume));
        assert_eq!(press(r#"{"mode":"paused"}"#), OnPress::Act(Action::Stop));
    }

    #[test]
    fn approve_deny_stop_and_resume_go_to_their_routes() {
        let fake = serve(vec![(200, "{}"), (200, "{}"), (200, "{}"), (200, "{}")]);
        let client = Client::new(&fake.url, Some("t".into()));
        for action in [Action::Approve, Action::Deny, Action::Stop, Action::Resume] {
            client.desktop_agent_act(action).unwrap();
        }
        client.desktop_agent_act(Action::OpenSettings).unwrap();
        let seen = fake.seen.lock().unwrap();
        let lines: Vec<_> = seen.iter().map(|s| s.line.as_str()).collect();
        assert_eq!(
            lines,
            [
                "POST /v1/desktop-agent/approve HTTP/1.1",
                "POST /v1/desktop-agent/deny HTTP/1.1",
                "POST /v1/desktop-agent/stop HTTP/1.1",
                "POST /v1/desktop-agent/resume HTTP/1.1",
            ],
            "Open Settings sends nothing"
        );
    }

    #[test]
    fn a_new_desktop_conversation_posts_to_its_route_and_the_count_of_earlier_requests_is_read_when_the_server_sends_it() {
        let fake = serve(vec![(200, r#"{"cleared":true}"#)]);
        let client = Client::new(&fake.url, Some("t".into()));
        client.desktop_agent_new_conversation().unwrap();
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "POST /v1/desktop-agent/new-conversation HTTP/1.1");
        assert_eq!(seen[0].body, "{}");
        let mut model = AgentModel::new();
        assert_eq!(model.earlier_requests(), None, "nothing is known before the first read");
        model.apply(serde_json::from_str(r#"{"mode":"idle","earlierRequests":3}"#).unwrap());
        assert_eq!(model.earlier_requests(), Some(3));
        model.apply(serde_json::from_str(r#"{"mode":"idle"}"#).unwrap());
        assert_eq!(model.earlier_requests(), None, "an older server sends no count");
    }

    #[test]
    fn the_recording_goes_to_start_as_a_wav_and_the_areas_as_json() {
        let fake = serve(vec![(202, r#"{"started":true}"#), (202, r#"{"started":true}"#), (200, r#"{"areas":1}"#), (200, "{}")]);
        let client = Client::new(&fake.url, Some("t".into()));
        client.desktop_agent_start_clip(b"RIFFxxxx").unwrap();
        client.desktop_agent_start_text("open Notes").unwrap();
        client.desktop_agent_areas(&[Rect { x: 1.0, y: 2.0, width: 3.0, height: 4.0 }]).unwrap();
        client.desktop_agent_listening().unwrap();
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "POST /v1/desktop-agent/start HTTP/1.1");
        assert_eq!(seen[0].header("content-type"), Some("audio/wav"));
        assert_eq!(seen[0].body, "RIFFxxxx");
        assert_eq!(seen[1].header("content-type"), Some("application/json"));
        assert!(seen[1].body.contains(r#""transcript":"open Notes""#));
        assert_eq!(seen[2].line, "POST /v1/desktop-agent/areas HTTP/1.1");
        assert!(seen[2].body.contains(r#""width":3.0"#));
        assert_eq!(seen[3].line, "POST /v1/desktop-agent/listening HTTP/1.1");
    }

    #[test]
    fn a_recording_becomes_a_16_khz_mono_wav_the_reader_accepts() {
        let wav = wav_bytes(&[0, 1000, -1000, 32767]);
        assert_eq!(&wav[..4], b"RIFF");
        assert_eq!(wav.len(), 44 + 8);
        let parsed = crate::voice::parse_wav(&wav).expect("the voice reader parses it");
        assert_eq!(parsed.rate, 16_000);
        assert_eq!(parsed.channels, 1);
    }

    #[test]
    fn a_part_of_the_view_replaces_only_that_part() {
        let mut model = AgentModel::new();
        model.apply(view(r#"{"revision":1,"mode":"working","look":"thinking","ink":{"id":1,"shapes":[{"kind":"box","rect":{"x":1,"y":2,"width":3,"height":4}}]},"chip":{"id":"7","title":"Open Notes"}}"#));
        assert_eq!(model.ink().unwrap().shapes[0].kind, ShapeKind::Box);
        assert_eq!(model.chip().unwrap().title, "Open Notes");
        // The state part keeps the ink and the chip it has.
        assert!(model.apply_part(Some("state"), view(r#"{"revision":2,"mode":"asking","look":"asking"}"#)));
        assert_eq!(model.view().mode, Mode::Asking);
        assert!(model.ink().is_some() && model.chip().is_some());
        // The ink part changes the ink alone, and a null clears it.
        assert!(model.apply_part(Some("ink"), view(r#"{"revision":3,"ink":null}"#)));
        assert!(model.ink().is_none());
        assert_eq!(model.view().mode, Mode::Asking);
        assert!(!model.apply_part(Some("ink"), view(r#"{"revision":4,"ink":null}"#)), "the same part twice changes nothing");
        assert!(model.apply_part(Some("chip"), view(r#"{"revision":5,"chip":null}"#)));
        assert!(model.chip().is_none());
        // A whole read replaces everything.
        assert!(model.apply_part(None, view(r#"{"revision":6,"look":"done","wake_name":"Flame","flame_home":{"display_id":"AB","x":0.5,"y":0.25}}"#)));
        assert_eq!(model.wake_name(), Some("Flame"));
        assert_eq!(model.flame_home().unwrap().display_id, "AB");
        // An unknown shape draws nothing.
        assert_eq!(view(r#"{"ink":{"shapes":[{"kind":"blob"}]}}"#).ink.unwrap().shapes[0].kind, ShapeKind::Unknown);
    }

    #[test]
    fn the_x_the_chip_the_spot_and_the_wake_word_have_their_routes() {
        let fake = serve(vec![
            (200, r#"{"cleared":true}"#),
            (200, r#"{"cleared":true}"#),
            (200, r#"{"stopped":true}"#),
            (200, r#"{"saved":true}"#),
            (200, r#"{"saved":true}"#),
            (200, r#"{"revision":3,"ink":null}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        client.desktop_agent_clear_ink(true).unwrap();
        client.desktop_agent_clear_ink(false).unwrap();
        client.desktop_agent_stop_task().unwrap();
        client.desktop_agent_set_flame_home(Some(&FlameHome { display_id: "AB".into(), x: 0.5, y: 0.25 })).unwrap();
        client.desktop_agent_set_flame_home(None).unwrap();
        client.desktop_agent_part("ink").unwrap();
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "POST /v1/desktop-agent/ink/clear HTTP/1.1");
        assert!(seen[0].body.contains(r#""message_only":true"#));
        assert!(seen[1].body.contains(r#""message_only":false"#));
        assert_eq!(seen[2].line, "POST /v1/desktop-agent/task/stop HTTP/1.1");
        assert_eq!(seen[3].line, "POST /v1/desktop-agent/flame-home HTTP/1.1");
        assert!(seen[3].body.contains(r#""display_id":"AB""#));
        assert!(seen[4].body.contains(r#""clear":true"#));
        assert_eq!(seen[5].line, "GET /v1/desktop-agent?part=ink HTTP/1.1");
    }

    #[test]
    fn a_server_that_cannot_run_the_agent_fails_quietly() {
        let fake = serve(vec![(503, r#"{"error":{"code":"unavailable","message":"no"}}"#), (403, r#"{"error":{"code":"desktop_only","message":"no"}}"#)]);
        let client = Client::new(&fake.url, Some("t".into()));
        assert!(is_quiet_failure(&client.desktop_agent().unwrap_err()));
        assert!(is_quiet_failure(&client.desktop_agent().unwrap_err()));
        assert!(!is_quiet_failure(&ClientError::Transport("down".into())));
    }

    #[test]
    fn esc_drops_a_recording_stops_a_task_clears_ink_and_otherwise_leaves_the_key_alone() {
        let ink = r#""ink":{"id":1,"shapes":[{"kind":"box","rect":{"x":1,"y":1,"width":5,"height":5}}]}"#;
        let model = |mode: &str, with_ink: bool| {
            let mut m = AgentModel::new();
            let extra = if with_ink { format!(",{ink}") } else { String::new() };
            m.apply(view(&format!(r#"{{"revision":1,"mode":"{mode}"{extra}}}"#)));
            m
        };
        // A recording is dropped first, whatever else shows.
        assert_eq!(model("listening", false).on_esc(true), EscAction::DropRecording);
        assert_eq!(model("working", true).on_esc(true), EscAction::DropRecording);
        // A running, asking or paused request is stopped.
        for mode in ["working", "asking", "paused"] {
            assert_eq!(model(mode, false).on_esc(false), EscAction::Stop, "{mode}");
            assert_eq!(model(mode, true).on_esc(false), EscAction::Stop, "{mode} with ink");
        }
        // Ink with nothing running only fades.
        for mode in ["idle", "finished", "failed"] {
            assert_eq!(model(mode, true).on_esc(false), EscAction::ClearInk, "{mode}");
        }
        // Nothing to do: the key is not watched, so the app in front keeps it.
        for mode in ["idle", "finished", "failed", "listening"] {
            let m = model(mode, false);
            assert_eq!(m.on_esc(false), EscAction::Ignore, "{mode}");
            assert!(!m.esc_wanted(false), "{mode}");
        }
        assert!(model("working", false).esc_wanted(false));
        assert!(model("idle", false).esc_wanted(true));
    }

    #[test]
    fn a_stop_by_esc_goes_to_the_stop_route_with_its_reason_and_a_dropped_recording_never_starts() {
        let fake = serve(vec![(200, r#"{"stopped":true}"#), (200, r#"{"stopped":true}"#)]);
        let client = Client::new(&fake.url, Some("t".into()));
        client.desktop_agent_stop_by_esc().unwrap();
        client.desktop_agent_act(Action::Stop).unwrap();
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "POST /v1/desktop-agent/stop HTTP/1.1");
        assert!(seen[0].body.contains(r#""by":"esc""#));
        assert_eq!(seen[1].line, "POST /v1/desktop-agent/stop HTTP/1.1");
        assert!(!seen[1].body.contains("esc"), "the x and the shortcut stay without a reason");
        assert!(seen.iter().all(|r| !r.line.contains("/start")));
    }

    #[test]
    fn the_mode_goes_to_its_route_and_an_off_carries_its_reason() {
        use crate::desktop_mode::OffReason;
        let fake = serve(vec![(200, r#"{"on":true}"#), (200, r#"{"on":false}"#), (200, r#"{"on":false}"#), (200, r#"{"on":false}"#)]);
        let client = Client::new(&fake.url, Some("t".into()));
        client.desktop_agent_mode(true, None).unwrap();
        client.desktop_agent_mode(false, Some(OffReason::EscTwice.tag())).unwrap();
        client.desktop_agent_mode(false, Some(OffReason::MicStalled.tag())).unwrap();
        // A recording on this computer starts: the mode turns off with the meeting reason.
        crate::meeting_recorder::turn_desktop_mode_off(&client);
        let seen = fake.seen.lock().unwrap();
        assert!(seen.iter().all(|r| r.line == "POST /v1/desktop-agent/mode HTTP/1.1"));
        assert_eq!(seen[0].body, r#"{"on":true}"#);
        assert_eq!(seen[1].body, r#"{"on":false,"reason":"esc-twice"}"#);
        assert_eq!(seen[2].body, r#"{"on":false,"reason":"mic-stalled"}"#);
        assert_eq!(seen[3].line, "POST /v1/desktop-agent/mode HTTP/1.1");
        assert_eq!(seen[3].body, r#"{"on":false,"reason":"meeting"}"#, "S7: the mode-off is posted when a recording starts here");
    }

    #[test]
    fn the_view_says_whether_the_mode_is_on_and_an_older_server_says_nothing() {
        assert!(view(r#"{"mode":"listening","look":"listening","mode_on":true}"#).mode_on);
        assert!(!view(r#"{"mode":"listening","look":"listening"}"#).mode_on);
        let mut model = AgentModel::new();
        model.apply(view(r#"{"mode":"working","look":"thinking","mode_on":true,"can_resume":true}"#));
        let seen = model.mode_view();
        assert!(seen.mode_on && seen.busy && !seen.paused_resumable);
        model.apply(view(r#"{"mode":"paused","look":"listening","mode_on":true,"can_resume":true}"#));
        assert!(model.mode_view().paused_resumable);
    }

    #[test]
    fn the_ring_shows_while_the_microphone_is_open_in_every_look_but_off() {
        let looks = [
            Look::Listening,
            Look::Hearing,
            Look::GotIt,
            Look::Thinking,
            Look::ActingClick,
            Look::ActingTyping,
            Look::Asking,
            Look::Done,
            Look::Failed,
            Look::Stopped,
        ];
        for look in looks {
            assert!(look.shows_ring(true, true), "{look:?} in the mode");
            assert!(!look.shows_ring(false, true), "{look:?} with the microphone closed");
            assert!(!look.shows_ring(false, false), "{look:?}");
        }
        assert!(!Look::Off.shows_ring(true, true));
        // Outside the mode a result look has no ring.
        for look in [Look::Done, Look::Failed, Look::Stopped] {
            assert!(!look.shows_ring(true, false), "{look:?}");
        }
        assert!(Look::Listening.shows_ring(true, false));
    }
}
