//! Connecting to a server: the work Settings and the Connect window both do, and the small window an app with no pairing opens.

use std::cell::RefCell;
use std::rc::Rc;
use std::time::Duration;

use gpui::{div, prelude::*, px, rgb, size, App, Bounds, Context, Entity, SharedString, Window, WindowBounds, WindowHandle, WindowOptions};
use ironpet_shell_core::pairing::{Pairing, PairingStore};
use ironpet_shell_core::server::{start, switch_server, this_device_name, Start};

use crate::state::AppState;
use crate::text_input::{InputEvent, TextInput};
use crate::ui::{self, button, framed, muted};

/// What the person does on the other computer.
pub const CONNECT_HELP: &str = "On the other computer, open ironpet Settings, Devices, and copy the pairing link. Paste it here. That computer then shows an Allow request. This app keeps its current server until the new one accepts it.";

/// What the status line says while the server shows its Allow request.
pub const WAITING: &str = "Waiting for the server. Press Allow on that computer.";

/// Pairs with the server of `link` off the main thread. On success the app state moves to the new server. `done` gets the new pairing,
/// or the reason the old pairing stays.
pub fn connect<V: 'static>(
    state: &Entity<AppState>,
    link: String,
    cx: &mut Context<V>,
    done: impl FnOnce(&mut V, Result<Pairing, String>, &mut Context<V>) + 'static,
) {
    let path = PairingStore::default_path();
    let task = cx.background_spawn(async move {
        let Some(path) = path else {
            return Err("Cannot find the folder for the pairing file.".to_string());
        };
        let store = PairingStore::system(path);
        // The old pairing holds the token of this computer's own server, if that is the server it names.
        let old = store.load().ok().flatten();
        let new_base = ironpet_shell_core::pairing::PairingLink::parse(link.trim()).map(|l| l.base_url).unwrap_or_default();
        let local = ironpet_shell_core::local_server::local();
        let switched = switch_server(&link, &this_device_name(), &store, Duration::from_secs(1), || {}, || {
            ironpet_shell_core::device_tools::service::global().close();
            ironpet_shell_core::screen_history::service::global().close();
            // A switch to another computer asks this computer's server to quit and does not start it again.
            local.stop_for_switch(old.as_ref(), &new_base);
        })
        .map_err(|e| e.to_string())?;
        // A switch back to this computer starts its server again.
        if switched.pairing.is_same_computer() {
            let _ = local.resume_after_switch();
            crate::server_boot::supervise();
            // The front was stopped for the switch: apply it again with the server's answer.
            crate::phone::after_start(&switched.pairing);
        }
        Ok(switched.pairing)
    });
    let state = state.clone();
    cx.spawn(async move |this, cx| {
        let result = task.await;
        // The new pairing is already saved, so the app state moves even when the window that asked has closed.
        if let Ok(pairing) = &result {
            // A switch is the person's choice of where IronPet runs.
            ironpet_shell_core::desktop_settings::SettingsStore::remember_server_choice(pairing.is_same_computer());
            let _ = state.update(cx, |state, cx| state.use_server(pairing, cx));
        }
        let _ = this.update(cx, |this, cx| done(this, result, cx));
    })
    .detach();
}

/// The name of a server as a person reads it.
pub fn server_label(pairing: &Pairing) -> String {
    ironpet_shell_core::server::server_label(pairing)
}

/// What runs once when the connection worked.
type Connected = Box<dyn FnOnce(&mut App)>;

/// The small window of an app that has no pairing: one field for the link and a Connect button.
pub struct ConnectView {
    state: Entity<AppState>,
    link: Entity<TextInput>,
    busy: bool,
    note: Option<(bool, String)>,
    /// Runs once, with the window, when the connection worked.
    on_connected: Option<Connected>,
    /// Set when a pairing is stored but the store that holds its token is locked or refused access. The window then shows this line
    /// and a Try again button instead of the link field.
    token_notice: Option<String>,
}

impl ConnectView {
    pub fn new(state: Entity<AppState>, on_connected: Connected, cx: &mut Context<Self>) -> Self {
        let link = cx.new(|cx| TextInput::new("ironpet://pair?\u{2026}", cx));
        cx.subscribe(&link, |this, _, _: &InputEvent, cx| this.submit(cx)).detach();
        cx.observe(&link, |_, _, cx| cx.notify()).detach();
        Self { state, link, busy: false, note: None, on_connected: Some(on_connected), token_notice: None }
    }

    /// The window of a start that found a pairing but could not read its token. It does not ask for a link.
    pub fn token_locked(state: Entity<AppState>, notice: String, on_connected: Connected, cx: &mut Context<Self>) -> Self {
        let mut view = Self::new(state, on_connected, cx);
        view.token_notice = Some(notice);
        view
    }

    /// Reads the stored pairing again, after the person unlocked the store.
    fn retry(&mut self, cx: &mut Context<Self>) {
        if self.busy {
            return;
        }
        self.busy = true;
        let path = PairingStore::default_path();
        let task = cx.background_spawn(async move {
            let Some(path) = path else {
                return Start::NeedsLink { note: Some("Cannot find the folder for the pairing file.".into()) };
            };
            start(&PairingStore::system(path), None, &this_device_name(), Duration::from_secs(1), || {})
        });
        let state = self.state.clone();
        cx.spawn(async move |this, cx| {
            let started = task.await;
            if let Start::Paired(pairing) = &started {
                let _ = state.update(cx, |state, cx| state.use_server(pairing, cx));
                let pairing = pairing.clone();
                cx.background_executor().spawn(async move { crate::phone::after_start(&pairing) }).detach();
            }
            let _ = this.update(cx, |this, cx| {
                this.busy = false;
                match started {
                    Start::Paired(_) => {
                        this.token_notice = None;
                        if let Some(done) = this.on_connected.take() {
                            cx.defer(move |cx| done(cx));
                        }
                    }
                    Start::TokenUnavailable { message } => this.token_notice = Some(message),
                    // The file is gone or the server refused the token while the store was locked: the person pairs again.
                    Start::NeedsLink { note } => {
                        this.token_notice = None;
                        this.note = note.map(|n| (false, n));
                    }
                }
                cx.notify();
            });
        })
        .detach();
    }

    fn submit(&mut self, cx: &mut Context<Self>) {
        let link = self.link.read(cx).text().trim().to_string();
        if self.busy || link.is_empty() {
            return;
        }
        self.busy = true;
        self.note = Some((true, WAITING.into()));
        cx.notify();
        let state = self.state.clone();
        connect(&state, link, cx, |this, result, cx| {
            this.busy = false;
            match result {
                Ok(_) => {
                    this.note = None;
                    if let Some(done) = this.on_connected.take() {
                        // The window closes itself after the app has been told, so the callback runs outside this update.
                        cx.defer(move |cx| done(cx));
                    }
                }
                Err(e) => this.note = Some((false, e)),
            }
            cx.notify();
        });
    }
}

impl Render for ConnectView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        // No main window exists yet, so this window picks the palette from the saved theme, as the main window does.
        let system_is_light = matches!(window.appearance(), gpui::WindowAppearance::Light | gpui::WindowAppearance::VibrantLight);
        ui::set_mode(self.state.read(cx).theme.resolve(system_is_light));
        // The Text size is the main window's. The buttons and switches this window shares with it draw at Medium.
        ui::set_text_scale(1.0);
        let p = ui::palette();
        let busy = self.busy;
        if let Some(notice) = self.token_notice.clone() {
            return div()
                .size_full()
                .bg(rgb(p.content_bg))
                .text_color(rgb(p.text))
                .p_5()
                .flex()
                .flex_col()
                .gap_3()
                .child(div().text_size(px(15.0)).font_weight(gpui::FontWeight::SEMIBOLD).child("ironpet cannot read its pairing token"))
                .child(muted(notice))
                .child(div().flex().child(
                    button("connect-retry", if busy { "Trying\u{2026}" } else { "Try again" }, p.text).on_click(cx.listener(|this, _, _, cx| this.retry(cx))),
                ));
        }
        let mut column = div()
            .size_full()
            .bg(rgb(p.content_bg))
            .text_color(rgb(p.text))
            .p_5()
            .flex()
            .flex_col()
            .gap_3()
            .child(div().text_size(px(15.0)).font_weight(gpui::FontWeight::SEMIBOLD).child("Connect to a server"))
            .child(muted(CONNECT_HELP))
            .child(
                div().flex().items_center().gap_2().child(framed(self.link.clone())).child(
                    button("connect-go", if busy { "Waiting\u{2026}" } else { "Connect" }, p.text)
                        .on_click(cx.listener(|this, _, _, cx| this.submit(cx))),
                ),
            );
        if let Some((ok, text)) = self.note.clone() {
            column = column.child(div().text_size(px(11.0)).text_color(rgb(if ok { p.good } else { p.warn })).child(SharedString::from(text)));
        }
        column
    }
}

/// Opens the Connect window. `on_connected` runs when a connection worked, and the window closes.
pub fn open_connect_window(cx: &mut App, state: &Entity<AppState>, token_notice: Option<String>, link_note: Option<String>, on_connected: impl FnOnce(&mut App) + 'static) -> Rc<RefCell<Option<WindowHandle<ConnectView>>>> {
    cx.activate(true);
    let slot: Rc<RefCell<Option<WindowHandle<ConnectView>>>> = Rc::new(RefCell::new(None));
    let closer = slot.clone();
    let state = state.clone();
    let options = WindowOptions {
        window_bounds: Some(WindowBounds::Windowed(Bounds::centered(None, size(px(520.0), px(260.0)), cx))),
        titlebar: Some(gpui::TitlebarOptions { title: Some("ironpet".into()), ..Default::default() }),
        is_resizable: false,
        app_id: Some("ai.ironpet.desktop".into()),
        ..Default::default()
    };
    let done: Connected = Box::new(move |cx| {
        if let Some(handle) = closer.borrow_mut().take() {
            let _ = handle.update(cx, |_, window, _| window.remove_window());
        }
        on_connected(cx);
    });
    let done = Rc::new(RefCell::new(Some(done)));
    let handle = cx.open_window(options, move |_, cx| {
        let done = done.borrow_mut().take().expect("the window is built once");
        cx.new(|cx| match token_notice.clone() {
            Some(notice) => ConnectView::token_locked(state, notice, done, cx),
            None => {
                let mut view = ConnectView::new(state, done, cx);
                // Why the link the app was started with did not work.
                view.note = link_note.clone().map(|n| (false, n));
                view
            }
        })
    });
    let filled = slot.clone();
    cx.spawn(async move |_| match handle.await {
        Ok(handle) => *filled.borrow_mut() = Some(handle),
        Err(e) => eprintln!("ironpet: cannot open the Connect window: {e}"),
    })
    .detach();
    slot
}
