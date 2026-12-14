//! The dictation bar: a small dark capsule near the bottom of the screen while the Dictation shortcut records, as on the Mac. It
//! shows the pet's colour as a dot, a row of dots that follow the loudness of the microphone, and a close button that drops the
//! recording. While the host transcribes it says so. It takes no focus, so the app the text goes to keeps the cursor.

use gpui::{
    div, px, rgb, size, App, AppContext as _, Bounds, Context, Entity, InteractiveElement as _, IntoElement, ParentElement as _, Render,
    StatefulInteractiveElement as _, Styled as _, Window, WindowBackgroundAppearance, WindowBounds, WindowHandle, WindowKind, WindowOptions,
};

use crate::dictator::Dictator;
use crate::ui;

pub const WIDTH: f32 = 230.0;
pub const HEIGHT: f32 = 44.0;
/// The dots of the dictation bar: the Mac's lighter blue.
const DOT: u32 = 0x0a9cff;
/// How many dots the bar draws.
pub const DOTS: usize = 12;

/// What the bar shows.
#[derive(Debug, Clone, PartialEq)]
pub enum Bar {
    Hidden,
    /// Dictation is recording, with the loudness of the last moments, newest last.
    Listening(Vec<f32>),
    Transcribing,
    /// A refusal or a note, such as "The text is on the clipboard".
    Note(String),
    /// The spoken conversation: a title, and under it what was heard or what the pet is doing.
    Pill { title: String, subtitle: Option<String>, listening: bool },
}

/// What the chat window tells the pill about the spoken conversation.
struct Conversation {
    bar: Bar,
    cancel: bool,
}

static CONVERSATION: std::sync::Mutex<Conversation> = std::sync::Mutex::new(Conversation { bar: Bar::Hidden, cancel: false });

fn conversation() -> std::sync::MutexGuard<'static, Conversation> {
    CONVERSATION.lock().unwrap_or_else(|e| e.into_inner())
}

pub fn set_conversation_bar(bar: Bar) {
    conversation().bar = bar;
}

pub fn conversation_bar() -> Bar {
    conversation().bar.clone()
}

/// The close button of the pill was pressed since the last call.
pub fn take_cancel() -> bool {
    std::mem::take(&mut conversation().cancel)
}

/// What to draw now: the dictation's bar, else the conversation's pill.
pub fn current(dictator: &Dictator) -> Bar {
    match dictator.bar() {
        Bar::Hidden => conversation_bar(),
        other => other,
    }
}

pub struct PillView {
    dictator: Entity<Dictator>,
}

impl PillView {
    pub fn new(dictator: Entity<Dictator>) -> Self {
        Self { dictator }
    }
}

/// The capsule for one state of the bar. The previews draw it without a window.
pub fn capsule(bar: &Bar, accent: u32, on_close: impl Fn(&mut Window, &mut App) + 'static) -> gpui::Div {
    let close = div()
        .id("pill-close")
        .flex_none()
        .size(px(26.0))
        .flex()
        .items_center()
        .justify_center()
        .rounded_full()
        .bg(rgb(0x3a3a3c))
        .cursor_pointer()
        .child(gpui::svg().path("icons/x.svg").size(px(11.0)).text_color(rgb(0xe5e5e7)))
        .on_click(move |_, window, cx| on_close(window, cx));
    let body = match bar {
        Bar::Listening(levels) => {
            let mut dots = div().flex_1().flex().items_center().justify_between().px_2();
            for i in 0..DOTS {
                let level = levels.get(i).copied().unwrap_or(0.0).clamp(0.0, 1.0);
                let side = 3.0 + 4.0 * level;
                dots = dots.child(div().size(px(side)).rounded_full().bg(rgb(DOT)));
            }
            div().flex_1().flex().items_center().gap_2().child(div().flex_none().size(px(10.0)).rounded_full().bg(rgb(DOT))).child(dots)
        }
        Bar::Transcribing => div().flex_1().flex().items_center().text_size(px(12.0)).text_color(rgb(0xe5e5e7)).child("Transcribing..."),
        Bar::Note(text) => div().flex_1().min_w(px(0.0)).flex().items_center().text_size(px(11.0)).text_color(rgb(0xe5e5e7)).child(text.clone()),
        Bar::Pill { title, subtitle, listening } => {
            let lead = if *listening {
                div().flex_none().child(gpui::svg().path("icons/microphone.svg").size(px(14.0)).text_color(rgb(0xff453a)))
            } else {
                div().flex_none().text_size(px(14.0)).text_color(rgb(accent)).child("\u{2026}")
            };
            let mut text = div().flex_1().min_w(px(0.0)).flex().flex_col().child(
                div().text_size(px(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).text_color(rgb(0xf2f2f7)).child(title.clone()),
            );
            if let Some(subtitle) = subtitle {
                text = text.child(div().text_size(px(11.0)).text_color(rgb(0x98989d)).overflow_hidden().text_ellipsis().child(subtitle.clone()));
            }
            div().flex_1().min_w(px(0.0)).flex().items_center().gap_2().child(lead).child(text)
        }
        Bar::Hidden => div().flex_1(),
    };
    let height = if matches!(bar, Bar::Pill { subtitle: Some(_), .. }) { 44.0 } else { 36.0 };
    div()
        .w_full()
        .h(px(height))
        .flex()
        .items_center()
        .gap_2()
        .pl_4()
        .pr_2()
        .rounded_full()
        .bg(rgb(0x262628))
        .border_1()
        .border_color(rgb(0x3a3a3c))
        .child(body)
        .child(close)
}

impl Render for PillView {
    fn render(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let bar = current(self.dictator.read(cx));
        let dictator = self.dictator.clone();
        div().size_full().flex().items_center().child(capsule(&bar, ui::palette().accent, move |_, cx| {
            conversation().cancel = true;
            dictator.update(cx, |d, cx| d.cancel(cx));
        }))
    }
}

/// Where the bar's window stands: opening is asynchronous, so a second open must wait for the first.
#[derive(Default)]
pub enum Slot {
    #[default]
    Closed,
    Opening,
    Open(WindowHandle<PillView>),
}

/// Opens the bar at the bottom centre of the main screen. It takes no focus. The slot holds the window once it exists.
pub fn open(cx: &mut App, dictator: &Entity<Dictator>, slot: &std::rc::Rc<std::cell::RefCell<Slot>>) {
    let Some(display) = cx.primary_display().map(|d| d.bounds()) else { return };
    *slot.borrow_mut() = Slot::Opening;
    let origin = gpui::point(display.center().x - px(WIDTH) / 2.0, display.bottom() - px(HEIGHT) - px(96.0));
    let dictator = dictator.clone();
    let task = cx.open_window(
        WindowOptions {
            window_bounds: Some(WindowBounds::Windowed(Bounds::new(origin, size(px(WIDTH), px(HEIGHT))))),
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
            cx.new(|cx| {
                cx.observe(&dictator, |_, _, cx| cx.notify()).detach();
                PillView::new(dictator)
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
