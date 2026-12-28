//! The voice agent that controls the Mac, on the desktop app's side. The Mac server runs the agent and publishes its state. This
//! module records the request when the Desktop agent shortcut is pressed, sends it, and draws what the server says: the avatar, the
//! card that asks before a risky step, and the marker where the agent acts. Nothing opens on Linux or Windows, whose servers have no
//! voice agent.

pub mod views;

use std::rc::Rc;
use std::time::{Duration, Instant};

use gpui::{
    point, px, size, App, AppContext as _, Bounds, Context, Entity, Pixels, Render, Window, WindowBackgroundAppearance, WindowBounds,
    WindowHandle, WindowKind, WindowOptions,
};
use ironpet_shell_core::client::ClientError;
use ironpet_shell_core::desktop_agent::{wav_bytes, Action, AgentModel, CardModel, Mode, OnPress, Rect};
use ironpet_shell_core::shortcuts::Press;

use views::{card_height, AvatarView, CardView, MarkerView, AVATAR_H, AVATAR_W, CARD_W};

use crate::state::AppState;
use crate::voice_io::{Mic, MicEvent};

/// The space between the windows and the display's right edge, and above its bottom edge.
const MARGIN: f32 = 24.0;
const LIFT: f32 = 120.0;
/// A recording shorter than this has no request in it: 0.3 s of 16 kHz samples.
const MIN_SAMPLES: usize = 4_800;
/// The longest request: two minutes.
const MAX_SAMPLES: usize = 16_000 * 120;
const NOTE_FOR: Duration = Duration::from_secs(6);

enum Slot<V> {
    Closed,
    Opening,
    Open(WindowHandle<V>),
}

pub struct Agent {
    state: Entity<AppState>,
    open_settings: Rc<dyn Fn(&mut App)>,
    mic: Option<Mic>,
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
}

/// Makes the controller at start. `open_settings` opens the app's Settings window for a card's Open Settings button.
pub fn make(state: &Entity<AppState>, open_settings: Rc<dyn Fn(&mut App)>, cx: &mut App) -> Entity<Agent> {
    cx.new(|cx| {
        cx.observe(state, |this: &mut Agent, _, cx| this.sync(cx)).detach();
        Agent {
            state: state.clone(),
            open_settings,
            mic: None,
            samples: Vec::new(),
            heard_listening: false,
            pumping: false,
            note: None,
            avatar: Slot::Closed,
            card: Slot::Closed,
            card_open_height: 0.0,
            marker: Slot::Closed,
            sent_areas: Vec::new(),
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
        if !press.down || !cfg!(target_os = "macos") {
            return;
        }
        if self.mic.is_some() {
            self.finish_recording(cx);
            return;
        }
        match self.model(cx).on_press() {
            OnPress::Record | OnPress::Finish => self.start_recording(cx),
            OnPress::Act(action) => self.state.update(cx, |s, _| s.desktop_agent_act(action)),
        }
    }

    /// The x on the avatar: drops a recording, else stops the run.
    pub fn stop(&mut self, cx: &mut Context<Self>) {
        if self.mic.is_some() {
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

    fn failure_text(error: &ClientError) -> String {
        match error {
            ClientError::Api { status: 503 | 404, .. } => {
                "The desktop agent needs the IronPet server on this Mac, with Desktop control turned on in Settings.".to_string()
            }
            other => other.to_string(),
        }
    }

    fn start_recording(&mut self, cx: &mut Context<Self>) {
        let Some(setup) = self.state.read(cx).setup.clone() else { return };
        self.note = None;
        if let Err(e) = setup.client.desktop_agent_listening() {
            self.say(Self::failure_text(&e), cx);
            return;
        }
        match Mic::start() {
            Ok(mic) => {
                self.mic = Some(mic);
                self.samples.clear();
                self.heard_listening = false;
                self.ensure_pump(cx);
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
            self.say(Self::failure_text(&e), cx);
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

    /// Opens, closes and reports the windows to match what the server says. It runs after each change of the state.
    pub fn sync(&mut self, cx: &mut Context<Self>) {
        if !cfg!(target_os = "macos") {
            return;
        }
        let model = self.model(cx);
        // A recording ends here when the server went back to idle: Esc twice, the x of another client, or a stop.
        if self.mic.is_some() {
            if model.view().mode == Mode::Listening {
                self.heard_listening = true;
            } else if self.heard_listening {
                self.mic = None;
                self.samples.clear();
            }
        }
        let Some(display) = cx.primary_display().map(|d| d.bounds()) else { return };
        let (dx, dy) = (f32::from(display.origin.x), f32::from(display.origin.y));
        let (dw, dh) = (f32::from(display.size.width), f32::from(display.size.height));
        let avatar_rect = Rect {
            x: (dx + dw - MARGIN - AVATAR_W) as f64,
            y: (dy + dh - LIFT - AVATAR_H) as f64,
            width: AVATAR_W as f64,
            height: AVATAR_H as f64,
        };
        let card_now = self.card_now(cx);
        let card_h = card_now.as_ref().map(card_height).unwrap_or(0.0);
        let card_rect = Rect {
            x: (dx + dw - MARGIN - CARD_W) as f64,
            y: avatar_rect.y - 12.0 - card_h as f64,
            width: CARD_W as f64,
            height: card_h as f64,
        };

        if model.avatar_visible() {
            if matches!(self.avatar, Slot::Closed) {
                self.avatar = Slot::Opening;
                let (state, agent) = (self.state.clone(), cx.entity());
                self.open(rect_bounds(avatar_rect), false, move |_, cx| cx.new(|_| AvatarView { state, agent }), |this, h| this.avatar = h, cx);
            }
        } else {
            close(&mut self.avatar, cx);
        }
        // A window keeps the height it opened with, so a card of another height is a new window.
        if card_now.is_some() {
            if matches!(self.card, Slot::Open(_)) && (self.card_open_height - card_h).abs() > 0.5 {
                close(&mut self.card, cx);
            }
            if matches!(self.card, Slot::Closed) {
                self.card = Slot::Opening;
                self.card_open_height = card_h;
                let (state, agent) = (self.state.clone(), cx.entity());
                self.open(rect_bounds(card_rect), false, move |_, cx| cx.new(|_| CardView { state, agent }), |this, h| this.card = h, cx);
            }
        } else {
            close(&mut self.card, cx);
        }
        // The marker covers the display and lets every click through.
        if model.marker().is_some() {
            if matches!(self.marker, Slot::Closed) {
                self.marker = Slot::Opening;
                let state = self.state.clone();
                let bounds = Bounds::new(display.origin, display.size);
                self.open(bounds, true, move |_, cx| cx.new(|_| MarkerView { state }), |this, h| this.marker = h, cx);
            }
        } else {
            close(&mut self.marker, cx);
        }
        // The areas of the avatar and the card, so a click of the agent never lands on them.
        let mut areas = Vec::new();
        if !matches!(self.avatar, Slot::Closed) {
            areas.push(avatar_rect);
        }
        if !matches!(self.card, Slot::Closed) && card_now.is_some() {
            areas.push(card_rect);
        }
        if areas != self.sent_areas {
            self.sent_areas = areas.clone();
            if let Some(setup) = self.state.read(cx).setup.clone() {
                std::thread::spawn(move || {
                    let _ = setup.client.desktop_agent_areas(&areas);
                });
            }
        }
        cx.notify();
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

fn close<V: 'static>(slot: &mut Slot<V>, cx: &mut App) {
    if let Slot::Open(handle) = std::mem::replace(slot, Slot::Closed) {
        let _ = handle.update(cx, |_, window, _| window.remove_window());
    }
}

/// Lets every click pass through the window to the app below it. The marker covers the display, and the person keeps working.
#[cfg(target_os = "macos")]
fn ignore_mouse(window: &Window) {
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
            let _: () = msg_send![panel, setIgnoresMouseEvents: Bool::YES];
        }
    }
}

#[cfg(not(target_os = "macos"))]
fn ignore_mouse(_window: &Window) {}
