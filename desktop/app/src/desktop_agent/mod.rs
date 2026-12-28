//! The voice agent that controls the Mac, on the desktop app's side. The Mac server runs the agent and publishes its state. This
//! module records the request when the Desktop agent shortcut is pressed, sends it, and draws what the server says: the avatar, the
//! card that asks before a risky step, and the marker where the agent acts. Nothing opens on Linux or Windows, whose servers have no
//! voice agent.

pub mod chip;
pub mod ink;
pub mod views;

use std::rc::Rc;
use std::time::{Duration, Instant};

use gpui::{
    point, px, size, App, AppContext as _, Bounds, Context, Entity, Pixels, Render, Window, WindowBackgroundAppearance, WindowBounds,
    WindowHandle, WindowKind, WindowOptions,
};
use ironpet_shell_core::client::ClientError;
use ironpet_shell_core::desktop_agent::{wav_bytes, Action, AgentModel, CardModel, FlameHome, Mode, OnPress, Point as ScreenPoint, Rect};
use ironpet_shell_core::desktop_agent_ui::{self as ui, Display};
use ironpet_shell_core::shortcuts::Press;

use chip::{chip_height, ChipView, CHIP_W};
use ink::InkView;
use views::{card_height, AvatarView, CardView, MarkerView, AVATAR_H, AVATAR_W, CARD_W, CIRCLE_AT};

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
        let Some(primary) = cx.primary_display() else { return };
        let display = primary.bounds();
        let displays = Self::displays(cx);
        let (dx, dy) = (f32::from(display.origin.x), f32::from(display.origin.y));
        let (dw, dh) = (f32::from(display.size.width), f32::from(display.size.height));
        // Where the flame rests: the spot the person dragged it to, else the bottom right of the main display.
        let home = model.flame_home().and_then(|h| h.resolve(&displays));
        let home_display = home
            .and_then(|p| ui::display_index(p, &displays.iter().map(|d| d.visible).collect::<Vec<_>>()))
            .map(|i| displays[i].visible)
            .unwrap_or(Rect { x: dx as f64, y: dy as f64, width: dw as f64, height: dh as f64 });
        let avatar_rect = match home {
            Some(point) => ui::avatar_rect(point, (AVATAR_W as f64, AVATAR_H as f64), CIRCLE_AT, &home_display),
            None => Rect { x: (dx + dw - MARGIN - AVATAR_W) as f64, y: (dy + dh - LIFT - AVATAR_H) as f64, width: AVATAR_W as f64, height: AVATAR_H as f64 },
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
        let stacked = ui::stack_beside(&avatar_rect, &home_display, &sizes, 12.0);
        let mut stacked = stacked.into_iter();
        let chip_rect = chip_lines.is_some().then(|| stacked.next()).flatten();
        let card_rect = card_now.is_some().then(|| stacked.next()).flatten();

        if model.avatar_visible() {
            // A moved spot moves the window. While it is being dragged the window is the person's.
            if !self.dragging && moved(self.avatar_at, avatar_rect) {
                close(&mut self.avatar, cx);
            }
            if matches!(self.avatar, Slot::Closed) {
                self.avatar = Slot::Opening;
                self.avatar_at = Some(avatar_rect);
                let (state, agent) = (self.state.clone(), cx.entity());
                self.open(
                    rect_bounds(avatar_rect),
                    false,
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
        self.sync_ink(&model, cx);
        // The areas of the avatar, the card and the chip, so a click of the agent never lands on them.
        let mut areas = Vec::new();
        if !matches!(self.avatar, Slot::Closed) {
            areas.push(avatar_rect);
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
        cx.notify();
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
        for win in std::mem::take(&mut self.ink_wins) {
            let _ = win.handle.update(cx, |_, window, _| window.remove_window());
        }
        self.ink_key = key;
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
                    cx.new(|_| InkView { agent, ink, frame, shown: part, shown_at, hover: false })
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
                    if has_message {
                        this.ensure_pointer(cx);
                    }
                });
            })
            .detach();
        }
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
        let mut alive = false;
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

    /// The x on the big message: it goes, and the marks stay when there are any. Without marks the drawing ends.
    pub fn message_closed(&mut self, cx: &mut Context<Self>) {
        let marks_left = self.model(cx).ink().is_some_and(|i| !i.shapes.is_empty());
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

#[cfg(not(target_os = "macos"))]
fn ignore_mouse(_window: &Window) {}

#[cfg(not(target_os = "macos"))]
fn set_ignore_mouse(_window: &Window, _ignore: bool) {}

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

#[cfg(not(target_os = "macos"))]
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

#[cfg(not(target_os = "macos"))]
fn global_mouse() -> Option<(f64, f64)> {
    None
}
