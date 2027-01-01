//! The recording panel: a small floating card while the server records a meeting, as the Mac's `MeetingPanel` does. It shows the
//! app being recorded, the time, who is speaking and a Stop recording button, and takes no focus so the call app keeps the keyboard.
//! A server that cannot record never shows it. When a meeting ends the controller opens the "Who is this?" prompt.

use std::time::Duration;

use gpui::{
    div, px, rgb, size, App, AppContext as _, Bounds, Context, Entity, IntoElement, ParentElement as _, Render,
    StatefulInteractiveElement as _, Styled as _, Window, WindowBackgroundAppearance, WindowBounds, WindowHandle, WindowKind, WindowOptions,
};
use ironpet_shell_core::meeting_live::{self, LiveModel, Panel};

use crate::state::AppState;
use crate::ui;

pub const WIDTH: f32 = 300.0;
pub const HEIGHT: f32 = 112.0;
const RED: u32 = 0xff453a;

/// The card for one state of the panel. The previews draw it without a window.
pub fn card(panel: &Panel, error: Option<&str>, on_stop: impl Fn(&mut Window, &mut App) + 'static) -> gpui::Div {
    let p = ui::palette();
    let mut body = div().w_full().p_3().flex().flex_col().gap_2().rounded_lg().bg(rgb(p.content_bg)).border_1().border_color(rgb(p.field_bg));
    match panel {
        Panel::Recording { title, elapsed, speaker, levels, place } => {
            let mut meter = div().flex().items_end().gap_0p5().h(px(16.0));
            for level in levels.iter().flat_map(|l| [*l, *l * 0.7]).take(12) {
                meter = meter.child(div().w(px(3.0)).h(px(3.0 + 13.0 * level)).rounded_full().bg(rgb(p.accent)));
            }
            body = body
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap_2()
                        .child(div().flex_none().size(px(8.0)).rounded_full().bg(rgb(RED)))
                        .child(div().flex_1().min_w(px(0.0)).overflow_hidden().text_ellipsis().text_size(px(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).text_color(rgb(p.text)).child(title.clone()))
                        .child(meter)
                        .child(div().text_size(px(12.0)).text_color(rgb(p.muted)).child(elapsed.clone())),
                );
            if let Some(place) = place {
                body = body.child(div().w_full().overflow_hidden().text_ellipsis().text_size(px(11.0)).text_color(rgb(p.muted)).child(place.clone()));
            }
            body = body
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap_2()
                        .child(div().flex_1().min_w(px(0.0)).overflow_hidden().text_ellipsis().text_size(px(11.0)).text_color(rgb(p.muted)).child(match speaker {
                            Some(name) => format!("{name} is speaking"),
                            None => "Recording".to_string(),
                        }))
                        .child(ui::button("stop-recording", meeting_live::STOP_LABEL, RED).on_click(move |_, window, cx| on_stop(window, cx))),
                );
        }
        Panel::Working { text } => {
            body = body.child(div().text_size(px(12.0)).text_color(rgb(p.muted)).child(*text));
        }
    }
    if let Some(error) = error {
        body = body.child(div().text_size(px(11.0)).text_color(rgb(p.warn)).child(error.to_string()));
    }
    body
}

pub struct PanelView {
    model: Entity<Model>,
}

/// The live model, shared by the controller and the window.
pub struct Model {
    pub live: LiveModel,
}

use ironpet_shell_core::inbox::now;

impl Render for PanelView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        ui::follow_appearance(window);
        // The Text size is the main window's. The stop button this panel shares with it draws at Medium.
        ui::set_text_scale(1.0);
        let model = self.model.clone();
        let (panel, error) = {
            let m = self.model.read(cx);
            (m.live.panel(now()), m.live.error.clone())
        };
        let Some(panel) = panel else { return div() };
        div().size_full().p_1().child(card(&panel, error.as_deref(), move |_, cx| {
            // A recording on this computer ends here. Nothing is sent to the server's `stop`, which would end the server's own recording.
            if crate::meeting_client::recording() {
                let model = model.clone();
                cx.spawn(async move |cx| {
                    cx.background_executor().spawn(async { crate::meeting_client::stop() }).await;
                    cx.update(|cx| {
                        model.update(cx, |m, cx| {
                            m.live.local = None;
                            cx.notify();
                        })
                    });
                })
                .detach();
                return;
            }
            let Some(client) = client_of(cx) else { return };
            let mut live = model.read(cx).live.clone();
            let task = cx.background_executor().spawn(async move {
                live.stop(client.as_ref());
                live
            });
            let model = model.clone();
            cx.spawn(async move |cx| {
                let fresh = task.await;
                cx.update(|cx| {
                    model.update(cx, |m, cx| {
                        m.live = fresh;
                        cx.notify();
                    })
                });
            })
            .detach();
        }))
    }
}

/// The client of the running app, for a press in the window.
pub(crate) fn client_of(cx: &App) -> Option<std::sync::Arc<ironpet_shell_core::client::Client>> {
    cx.try_global::<ClientGlobal>().map(|g| g.0.clone())
}

struct ClientGlobal(std::sync::Arc<ironpet_shell_core::client::Client>);
impl gpui::Global for ClientGlobal {}

#[derive(Default)]
enum Slot {
    #[default]
    Closed,
    Opening,
    Open(WindowHandle<PanelView>),
}

static RECORDING: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// A meeting is being recorded on this computer now. The main window stays open then, whatever has the focus.
pub fn recording() -> bool {
    RECORDING.load(std::sync::atomic::Ordering::Relaxed)
}

/// Starts the poll that opens the panel while a meeting records and the speaker prompt when one ends. One call from `main`.
pub fn start(cx: &mut App, state: &Entity<AppState>) {
    let model = cx.new(|_| Model { live: LiveModel::default() });
    let slot = std::rc::Rc::new(std::cell::RefCell::new(Slot::default()));
    let state = state.clone();
    cx.spawn(async move |cx| loop {
        let setup = cx.update(|cx| state.read(cx).setup.clone());
        let visible = cx.update(|cx| model.read(cx).live.visible(now()));
        if let Some(setup) = setup {
            let client = setup.client.clone();
            cx.update(|cx| cx.set_global(ClientGlobal(client.clone())));
            let mut live = cx.update(|cx| model.read(cx).live.clone());
            let resume_client = client.clone();
            let task = cx.background_executor().spawn(async move {
                let ended = live.refresh(client.as_ref());
                live.local = crate::meeting_client::status();
                (live, ended)
            });
            let (fresh, ended) = task.await;
            crate::meeting_client::resume_once(&resume_client);
            cx.update(|cx| {
                model.update(cx, |m, cx| {
                    m.live = fresh;
                    cx.notify();
                });
                let show = model.read(cx).live.visible(now());
                RECORDING.store(show, std::sync::atomic::Ordering::Relaxed);
                let current = std::mem::take(&mut *slot.borrow_mut());
                match (show, current) {
                    (true, Slot::Closed) => open(cx, &model, &slot),
                    (false, Slot::Open(handle)) => {
                        let _ = handle.update(cx, |_, window, _| window.remove_window());
                    }
                    (true, Slot::Open(handle)) => {
                        let _ = handle.update(cx, |_, _, cx| cx.notify());
                        *slot.borrow_mut() = Slot::Open(handle);
                    }
                    (_, other) => *slot.borrow_mut() = other,
                }
                if ended {
                    crate::speaker_prompt::open(cx);
                }
            });
        }
        let wait = if visible || crate::meeting_client::recording() { Duration::from_secs(1) } else { Duration::from_secs(5) };
        cx.background_executor().timer(wait).await;
    })
    .detach();
}

fn open(cx: &mut App, model: &Entity<Model>, slot: &std::rc::Rc<std::cell::RefCell<Slot>>) {
    let Some(display) = cx.primary_display().map(|d| d.bounds()) else { return };
    *slot.borrow_mut() = Slot::Opening;
    let origin = gpui::point(display.right() - px(WIDTH) - px(24.0), display.top() + px(48.0));
    let model = model.clone();
    let task = cx.open_window(
        WindowOptions {
            window_bounds: Some(WindowBounds::Windowed(Bounds::new(origin, size(px(WIDTH), px(HEIGHT))))),
            titlebar: None,
            focus: false,
            show: true,
            kind: WindowKind::PopUp,
            is_movable: true,
            is_resizable: false,
            is_minimizable: false,
            window_background: WindowBackgroundAppearance::Transparent,
            app_id: Some("ai.ironpet.desktop".into()),
            ..Default::default()
        },
        move |window, cx| {
            crate::pet_frame::strip_frame(window);
            cx.new(|cx| {
                ui::redraw_on_appearance_change(window, cx);
                PanelView { model }
            })
        },
    );
    let slot = slot.clone();
    cx.spawn(async move |_| {
        *slot.borrow_mut() = match task.await {
            Ok(handle) => Slot::Open(handle),
            Err(_) => Slot::Closed,
        };
    })
    .detach();
}
