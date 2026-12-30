//! The reply draft overlay: on a Mac the server drafts and writes the reply and this draws what it reports, and on Windows the app's own flow
//! (`reply_windows`) sets the state. This draws it. While the agent works, a
//! coloured border sits on the field the server read, or a small mark by the pointer when its frame is unknown. When nothing was written, a
//! short line says why, just below the field. The window takes no focus and no mouse clicks, so the app being written to is untouched.
//! The rules of placement and of when to stop asking are in `ironpet_shell_core::reply_draft`.

use std::cell::RefCell;
use std::rc::Rc;
#[cfg(target_os = "macos")]
use std::sync::Arc;
use std::sync::Mutex;
#[cfg(target_os = "macos")]
use std::time::Duration;
use std::time::Instant;

use gpui::{
    div, px, rgb, size, App, AppContext as _, Bounds, Context, IntoElement, ParentElement as _, Render, Styled as _, Window,
    WindowBackgroundAppearance, WindowBounds, WindowHandle, WindowKind, WindowOptions,
};
#[cfg(target_os = "macos")]
use ironpet_shell_core::client::Client;
#[cfg(target_os = "macos")]
use ironpet_shell_core::reply_draft::Watch;
use ironpet_shell_core::reply_draft::{self, Overlay, Rect, Status};

/// What the server last said.
static STATUS: Mutex<Option<Status>> = Mutex::new(None);

/// The press whose thread owns `STATUS`. A thread of an older press stops and leaves the state alone.
static LATEST: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

fn status() -> std::sync::MutexGuard<'static, Option<Status>> {
    STATUS.lock().unwrap_or_else(|e| e.into_inner())
}

/// The overlay to draw now.
pub fn current() -> Overlay {
    status().as_ref().map(reply_draft::overlay).unwrap_or(Overlay::Hidden)
}

/// Sets what the overlay shows, from the Windows flow. A newer state replaces an older one, and `None` hides the overlay.
#[cfg(windows)]
pub fn show(next: Option<Status>) -> u64 {
    use std::sync::atomic::Ordering::SeqCst;
    let mine = LATEST.fetch_add(1, SeqCst) + 1;
    *status() = next;
    crate::signal::ring();
    mine
}

/// Hides the overlay if nothing newer was shown since `mine`.
#[cfg(windows)]
pub fn hide_if_latest(mine: u64) {
    use std::sync::atomic::Ordering::SeqCst;
    if LATEST.load(SeqCst) == mine {
        *status() = None;
        crate::signal::ring();
    }
}

/// The shortcut went down. The server starts a draft, or cancels the one that runs. A thread then asks for the state until the draft is done,
/// and rings the loop on every change so the window follows.
#[cfg(target_os = "macos")]
pub fn press(client: Arc<Client>) {
    use std::sync::atomic::Ordering::SeqCst;
    let mine = LATEST.fetch_add(1, SeqCst) + 1;
    std::thread::spawn(move || {
        let current = || LATEST.load(SeqCst) == mine;
        let first = match client.reply_draft_press() {
            Ok(status) => status,
            Err(e) => {
                eprintln!("ironpet: reply draft: {e}");
                // A server that cannot fill another app's field (503) or refuses the app (403) says so in a line by the pointer.
                *status() = Some(Status { state: "message".into(), message: Some(e.to_string()), anchor: None, seq: 0 });
                crate::signal::ring();
                std::thread::sleep(Duration::from_secs(6));
                if current() {
                    *status() = None;
                    crate::signal::ring();
                }
                return;
            }
        };
        let mut watch = Watch::new();
        // The key of the `listening.cancelReplyDraft` row, Esc unless the settings say otherwise.
        let cancel_key = client
            .settings()
            .map(|s| ironpet_shell_core::watched_key::from_settings(&s, ironpet_shell_core::watched_key::REPLY_DRAFT_ID))
            .unwrap_or_default();
        // An Esc held when the shortcut went down does not cancel the draft.
        let mut esc = ironpet_shell_core::spoken::KeyEdge::new(crate::global_esc::down(&cancel_key));
        let mut latest = first;
        loop {
            if !current() {
                return;
            }
            let again = watch.answer(&latest);
            *status() = Some(latest);
            crate::signal::ring();
            if !again {
                break;
            }
            // The state is asked every 250 ms. Esc is looked at every 50 ms, so a tap is not missed. The key still reaches the app in
            // front, as with the Mac's global key monitor.
            let mut escaped = false;
            for _ in 0..5 {
                std::thread::sleep(Duration::from_millis(50));
                if esc.rose(crate::global_esc::down(&cancel_key)) {
                    escaped = true;
                }
            }
            if escaped {
                if let Ok(next) = client.reply_draft_cancel() {
                    latest = next;
                    continue;
                }
            }
            match client.reply_draft() {
                Ok(next) => latest = next,
                Err(_) => break,
            }
        }
        if current() {
            *status() = None;
            crate::signal::ring();
        }
    });
}

/// The width of the border, in points.
const BORDER: f32 = 2.0;

/// The colours of the border, as the Mac's gradient: blue, purple, pink, orange.
const COLORS: [u32; 4] = [0x0a84ff, 0xbf5af2, 0xff375f, 0xff9f0a];

fn border_color(started: Instant) -> u32 {
    let turns = started.elapsed().as_secs_f32() * 1.2;
    COLORS[(turns as usize) % COLORS.len()]
}

pub struct OverlayView {
    overlay: Overlay,
    started: Instant,
}

impl OverlayView {
    pub fn new(overlay: Overlay) -> Self {
        Self { overlay, started: Instant::now() }
    }
}

impl Render for OverlayView {
    fn render(&mut self, window: &mut Window, _cx: &mut Context<Self>) -> impl IntoElement {
        match &self.overlay {
            Overlay::Working { anchor } => {
                window.request_animation_frame();
                let color = rgb(border_color(self.started));
                if anchor.is_some() {
                    div().size_full().rounded(px(8.0)).border_2().border_color(color)
                } else {
                    div().size_full().p(px(4.0)).child(div().size_full().rounded_full().border_3().border_color(color).bg(rgb(0x262628)))
                }
            }
            Overlay::Message { text, .. } => div()
                .size_full()
                .px(px(10.0))
                .py(px(7.0))
                .rounded(px(8.0))
                .bg(rgb(0x262628))
                .border_1()
                .border_color(rgb(0x3a3a3c))
                .text_size(px(12.0))
                .text_color(rgb(0xf2f2f7))
                .child(text.clone()),
            Overlay::Hidden => div(),
        }
    }
}

/// Where the overlay window stands. Opening is asynchronous, so a second open waits for the first.
#[derive(Default)]
pub enum Slot {
    #[default]
    Closed,
    Opening,
    Open(WindowHandle<OverlayView>),
}

/// Where the mouse is, from the top left of the primary screen, in points.
#[cfg(windows)]
fn pointer() -> (f32, f32) {
    use windows_sys::Win32::Foundation::POINT;
    use windows_sys::Win32::UI::HiDpi::GetDpiForSystem;
    use windows_sys::Win32::UI::WindowsAndMessaging::GetCursorPos;
    let mut at = POINT { x: 0, y: 0 };
    // SAFETY: `at` is valid for the call. The system DPI is the primary screen's, which is where the points start.
    let (ok, dpi) = unsafe { (GetCursorPos(&mut at), GetDpiForSystem()) };
    let scale = if dpi == 0 { 1.0 } else { dpi as f32 / 96.0 };
    if ok == 0 { (0.0, 0.0) } else { (at.x as f32 / scale, at.y as f32 / scale) }
}

/// Where the mouse is, from the top left of the primary screen.
#[cfg(target_os = "macos")]
fn pointer() -> (f32, f32) {
    use core_graphics::event::CGEvent;
    use core_graphics::event_source::{CGEventSource, CGEventSourceStateID};
    CGEventSource::new(CGEventSourceStateID::HIDSystemState)
        .ok()
        .and_then(|source| CGEvent::new(source).ok())
        .map(|event| {
            let at = event.location();
            (at.x as f32, at.y as f32)
        })
        .unwrap_or((0.0, 0.0))
}

/// The size of the line for `text`: about 7 points a character up to 300 wide, 16 points a line.
fn message_size(text: &str) -> (f32, f32) {
    let width = (text.chars().count() as f32 * 7.0 + 20.0).min(300.0);
    let lines = ((text.chars().count() as f32 * 7.0) / 280.0).ceil().max(1.0);
    (width, lines * 16.0 + 14.0)
}

/// Brings the window in line with `current()`. Called on every turn of the loop.
pub fn sync(cx: &mut App, slot: &Rc<RefCell<Slot>>, shown: &Rc<RefCell<Overlay>>) {
    let wanted = current();
    if *shown.borrow() == wanted {
        return;
    }
    // A change of what is shown replaces the window. One that is still opening is left to finish first.
    let open = std::mem::take(&mut *slot.borrow_mut());
    match open {
        Slot::Opening => {
            *slot.borrow_mut() = Slot::Opening;
            return;
        }
        Slot::Open(handle) => {
            let _ = handle.update(cx, |_, window, _| window.remove_window());
        }
        Slot::Closed => {}
    }
    *shown.borrow_mut() = wanted.clone();
    if wanted == Overlay::Hidden {
        return;
    }
    let Some(display) = cx.primary_display().map(|d| d.bounds()) else { return };
    let screen = Rect {
        x: f32::from(display.origin.x),
        y: f32::from(display.origin.y),
        width: f32::from(display.size.width),
        height: f32::from(display.size.height),
    };
    let pointer = pointer();
    let frame = match &wanted {
        Overlay::Working { anchor } => reply_draft::progress_frame(*anchor, pointer),
        Overlay::Message { text, anchor } => {
            let size = message_size(text);
            let origin = reply_draft::message_origin(size, *anchor, pointer, screen);
            Rect { x: origin.0, y: origin.1, width: size.0, height: size.1 }
        }
        Overlay::Hidden => return,
    };
    *slot.borrow_mut() = Slot::Opening;
    // The border's width in points. A message and the mark by the pointer are whole windows.
    #[cfg(windows)]
    let ring = matches!(&wanted, Overlay::Working { anchor: Some(_) }).then_some(BORDER);
    let overlay = wanted;
    let task = cx.open_window(
        WindowOptions {
            window_bounds: Some(WindowBounds::Windowed(Bounds::new(gpui::point(px(frame.x), px(frame.y)), size(px(frame.width), px(frame.height))))),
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
            #[cfg(target_os = "macos")]
            crate::pet_frame::click_through(window);
            // Windows: the window never takes the focus, and a border lets clicks through its hollow middle.
            #[cfg(windows)]
            crate::pet_frame::no_activate_ring(window, ring);
            cx.new(|_| OverlayView::new(overlay))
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
