//! The first start of a new install: "Where IronPet runs". Built from the first-run parts (the pet's bubble, cards, radios, badges) and
//! laid out like the steps. The decisions and the texts are in `ironpet_shell_core::first_start`. The window browses the network for
//! `_ironpet._tcp` while it is open and drops the browse when it closes.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use gpui::{
    div, prelude::*, px, rgb, size, svg, AnyElement, App, Bounds, Context, Entity, SharedString, Window, WindowBounds, WindowOptions,
};
use ironpet_shell_core::ask_pairing::{ask_and_save, AskError};
use ironpet_shell_core::desktop_settings::SettingsStore;
use ironpet_shell_core::discovery::{Browser, MdnsBrowser};
use ironpet_shell_core::first_start::{self, Action, Choice, ChoiceModel, Search, Stage};
use ironpet_shell_core::pairing::{Pairing, PairingStore};
use ironpet_shell_core::server::this_device_name;

use crate::onboarding_view::parts::{self, badge, bubble, card, dim_text, grey_button, indent, link, neutral_field, note, pet_row, radio, NoteIcon, Tone, COLUMN};
use crate::state::AppState;
use crate::text_input::TextInput;
use crate::ui;

pub const BUBBLE: &str = "Where should IronPet run? The computer that runs it keeps your chats, agents and automations. Your other devices connect to it.";
pub const CONNECT_DETAIL: &str = "Use IronPet that already runs on another computer.";
pub const LOCAL_DETAIL: &str = "This computer keeps your chats and runs your agents. Other devices can connect to it later.";
pub const SEARCHING: &str = "Looking for IronPet on your network...";
pub const NONE_FOUND: &str = "No IronPet server found on this network. Its remote access must be on in Settings, Devices.";
pub const LINK_HELP: &str = "On a computer connected to your server, open IronPet Settings, Devices, and copy the pairing link. Paste it here.";

type Ready = Box<dyn FnOnce(&mut App)>;

pub struct ServerChoiceView {
    state: Entity<AppState>,
    model: ChoiceModel,
    browser: Option<Box<dyn Browser>>,
    opened: Instant,
    link: Entity<TextInput>,
    digits: Arc<Mutex<Option<String>>>,
    cancel: Arc<AtomicBool>,
    on_ready: Option<Ready>,
}

/// Saves where IronPet runs, from the pairing the person ended up with.
fn remember_choice(pairing: &Pairing) {
    SettingsStore::remember_server_choice(pairing.is_same_computer());
}

impl ServerChoiceView {
    pub fn new(state: Entity<AppState>, on_ready: Ready, cx: &mut Context<Self>) -> Self {
        let browser: Option<Box<dyn Browser>> = match MdnsBrowser::start() {
            Ok(browser) => Some(Box::new(browser)),
            Err(e) => {
                eprintln!("ironpet: cannot browse the network: {e}");
                None
            }
        };
        let mut view = Self::with_model(state, ChoiceModel::new(), Some(on_ready), cx);
        view.browser = browser;
        // The browse is read four times a second, for as long as the window lives.
        cx.spawn(async move |this, cx| loop {
            cx.background_executor().timer(Duration::from_millis(250)).await;
            if this.update(cx, |this, cx| this.tick(cx)).is_err() {
                break;
            }
        })
        .detach();
        view
    }

    /// A view with a given model and no browse, for the previews.
    pub fn with_model(state: Entity<AppState>, model: ChoiceModel, on_ready: Option<Ready>, cx: &mut Context<Self>) -> Self {
        let link = cx.new(|cx| TextInput::new("ironpet://pair?\u{2026}", cx));
        cx.observe(&link, |_, _, cx| cx.notify()).detach();
        Self { state, model, browser: None, opened: Instant::now(), link, digits: Arc::default(), cancel: Arc::default(), on_ready }
    }

    fn tick(&mut self, cx: &mut Context<Self>) {
        let before = (self.model.found().len(), self.model.search());
        if let Some(browser) = self.browser.as_mut() {
            self.model.apply(browser.poll());
        }
        self.model.set_elapsed(self.opened.elapsed());
        let mut changed = before != (self.model.found().len(), self.model.search());
        if let Some(digits) = self.digits.lock().unwrap_or_else(|e| e.into_inner()).take() {
            self.model.digits(digits);
            changed = true;
        }
        if changed {
            cx.notify();
        }
    }

    fn run(&mut self, action: Action, window: &mut Window, cx: &mut Context<Self>) {
        match action {
            Action::Nothing => {}
            Action::StartLocal => self.start_local(window, cx),
            Action::Ask(server) => self.ask(server, window, cx),
            Action::UseLink(text) => self.use_link(text, window, cx),
        }
        cx.notify();
    }

    fn start_local(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        // Saved first, so a start that fails does not ask again. The next start boots the server as it does for any install.
        SettingsStore::remember_server_choice(true);
        self.browser = None;
        let Some(ready) = self.on_ready.take() else { return };
        let (state, handle) = (self.state.clone(), window.window_handle());
        let release: Ready = Box::new(move |cx| {
            let _ = handle.update(cx, |_, window, _| window.remove_window());
        });
        cx.defer(move |cx| crate::server_boot::start_local_after_choice(cx, &state, release, ready));
    }

    fn ask(&mut self, server: ironpet_shell_core::discovery::FoundServer, window: &mut Window, cx: &mut Context<Self>) {
        self.cancel = Arc::new(AtomicBool::new(false));
        self.digits = Arc::default();
        let (cancel, digits) = (self.cancel.clone(), self.digits.clone());
        let stale = self.cancel.clone();
        let path = PairingStore::default_path();
        let task = cx.background_spawn(async move {
            let Some(path) = path else { return Err(AskError::Unreachable("Cannot find the folder for the pairing file.".into())) };
            let store = PairingStore::system(path);
            let mut on_code = |code: String| *digits.lock().unwrap_or_else(|e| e.into_inner()) = Some(code);
            ask_and_save(&server, &this_device_name(), &store, &mut on_code, Duration::from_secs(1), &|| cancel.load(Ordering::SeqCst))
        });
        cx.spawn_in(window, async move |this, cx| {
            let result = task.await;
            let _ = this.update_in(cx, |this, window, cx| {
                // An ask the person cancelled has nothing to report. A newer ask may already be waiting.
                if stale.load(Ordering::SeqCst) {
                    return;
                }
                match result {
                    Ok(pairing) => this.paired(pairing, window, cx),
                    Err(reason) => this.model.ask_failed(reason),
                }
                cx.notify();
            });
        })
        .detach();
    }

    fn use_link(&mut self, text: String, window: &mut Window, cx: &mut Context<Self>) {
        let path = PairingStore::default_path();
        let task = cx.background_spawn(async move {
            let path = path.ok_or_else(|| "Cannot find the folder for the pairing file.".to_string())?;
            first_start::use_link(&text, &this_device_name(), &PairingStore::system(path))
        });
        cx.spawn_in(window, async move |this, cx| {
            let result = task.await;
            let _ = this.update_in(cx, |this, window, cx| {
                match result {
                    Ok(pairing) => this.paired(pairing, window, cx),
                    Err(note) => this.model.link_failed(note),
                }
                cx.notify();
            });
        })
        .detach();
    }

    /// The pairing is saved: the app uses that server, the browse stops, and the app opens.
    fn paired(&mut self, pairing: Pairing, window: &mut Window, cx: &mut Context<Self>) {
        remember_choice(&pairing);
        let state = self.state.clone();
        state.update(cx, |state, cx| state.use_server(&pairing, cx));
        if pairing.is_same_computer() {
            crate::server_boot::supervise();
        }
        self.browser = None;
        if let Some(ready) = self.on_ready.take() {
            cx.defer(move |cx| ready(cx));
        }
        window.remove_window();
    }

    fn header(&self) -> impl IntoElement {
        let p = ui::palette();
        div().flex_none().h(px(ui::HEADER_HEIGHT)).w_full().when(cfg!(target_os = "macos"), |d| d.px(px(78.0))).flex().justify_center().child(
            div()
                .relative()
                .h_full()
                .w_full()
                .max_w(px(COLUMN + 44.0))
                .child(
                    div()
                        .absolute()
                        .left_0()
                        .right_0()
                        .top(px(15.0))
                        .flex()
                        .justify_center()
                        .text_size(ui::tpx(12.0))
                        .text_color(rgb(p.muted))
                        .child("Where IronPet runs"),
                )
                .child(
                    div()
                        .absolute()
                        .left_0()
                        .top(px(13.0))
                        .flex()
                        .items_center()
                        .gap(px(7.0))
                        .text_size(ui::tpx(14.0))
                        .font_weight(gpui::FontWeight::SEMIBOLD)
                        .child(svg().path("icons/paw.svg").size(px(15.0)).text_color(rgb(p.text)))
                        .child("IronPet"),
                ),
        )
    }

    /// A card with a radio, a title, a line under it and what the caller adds below.
    fn option_card(&self, id: &'static str, title: &'static str, detail: &'static str, on: bool, suggested: bool) -> gpui::Stateful<gpui::Div> {
        div()
            .id(id)
            .w_full()
            .flex()
            .flex_col()
            .gap(px(8.0))
            .px(px(14.0))
            .py(px(11.0))
            .rounded(px(12.0))
            .border_2()
            .border_color(if on { rgb(0x0a7aff) } else { gpui::rgba(0) })
            .bg(if on { parts::selected_bg() } else { parts::card_bg() })
            .cursor_pointer()
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(10.0))
                    .child(radio(on))
                    .child(
                        div()
                            .flex_1()
                            .min_w(px(0.0))
                            .flex()
                            .flex_col()
                            .gap(px(2.0))
                            .child(
                                div()
                                    .flex()
                                    .items_center()
                                    .gap(px(8.0))
                                    .child(div().text_size(ui::tpx(14.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(title))
                                    .when(suggested, |d| d.child(badge("Suggested", Tone::Info))),
                            )
                            .child(div().text_size(ui::tpx(12.5)).text_color(dim_text()).whitespace_normal().child(detail)),
                    ),
            )
    }

    fn choose(&mut self, window: &mut Window, cx: &mut Context<Self>) -> (gpui::Div, Vec<AnyElement>) {
        let sprite = None;
        let choice = self.model.choice();
        let suggestion = self.model.suggestion();
        let selected = self.model.selected_server().map(|s| s.key.clone());
        let mut connect = self
            .option_card("card-connect", "Connect to my server", CONNECT_DETAIL, choice == Choice::Connect, suggestion == Choice::Connect)
            .on_click(cx.listener(|this, _, _, cx| {
                this.model.pick_connect();
                cx.notify();
            }));
        let mut rows = div().w_full().pl(px(24.0)).flex().flex_col().gap(px(6.0));
        for (ix, server) in self.model.found().iter().enumerate() {
            let key = server.key.clone();
            let on = choice == Choice::Connect && selected.as_deref() == Some(server.key.as_str());
            rows = rows.child(
                div()
                    .id(("server", ix))
                    .flex()
                    .items_center()
                    .gap(px(8.0))
                    .px(px(10.0))
                    .py(px(6.0))
                    .rounded(px(8.0))
                    .bg(if on { parts::faint(0x1a) } else { gpui::rgba(0) })
                    .cursor_pointer()
                    .child(radio(on))
                    .child(div().text_size(ui::tpx(13.0)).font_weight(gpui::FontWeight::MEDIUM).child(SharedString::from(server.name.clone())))
                    .child(div().text_size(ui::tpx(12.0)).text_color(dim_text()).child(SharedString::from(server.address().to_string())))
                    .on_click(cx.listener(move |this, _, _, cx| {
                        this.model.pick_server(&key);
                        cx.stop_propagation();
                        cx.notify();
                    })),
            );
        }
        match self.model.search() {
            Search::Searching => rows = rows.child(note(NoteIcon::Wait, SEARCHING)),
            Search::NoneFound => rows = rows.child(note(NoteIcon::Info, NONE_FOUND)),
            Search::Found => {}
        }
        rows = rows.child(div().flex().child(link("use-link", "Use a pairing link").on_click(cx.listener(|this, _, _, cx| {
            this.model.open_link();
            cx.stop_propagation();
            cx.notify();
        }))));
        connect = connect.child(rows);
        let local = self
            .option_card("card-local", "Run IronPet on this computer", LOCAL_DETAIL, choice == Choice::Local, suggestion == Choice::Local)
            .on_click(cx.listener(|this, _, _, cx| {
                this.model.pick_local();
                cx.notify();
            }));
        let _ = window;
        let chat = div()
            .w_full()
            .flex()
            .flex_col()
            .gap(px(10.0))
            .child(pet_row(&sprite, true, bubble(BUBBLE)))
            .child(indent(div().flex().flex_col().gap(px(10.0)).child(connect).child(local)));
        let can = self.model.can_continue();
        let button = grey_button("continue", "Continue", can);
        let button = if can {
            button.on_click(cx.listener(|this, _, window, cx| {
                let action = this.model.continue_pressed();
                this.run(action, window, cx);
            }))
        } else {
            button
        };
        (chat, vec![button.into_any_element()])
    }

    fn failure_buttons(&self, cx: &mut Context<Self>) -> gpui::Div {
        div()
            .flex()
            .items_center()
            .gap(px(8.0))
            .child(grey_button("try-again", "Try again", true).on_click(cx.listener(|this, _, window, cx| {
                let action = this.model.try_again();
                this.run(action, window, cx);
            })))
            .child(grey_button("failed-link", "Use a pairing link", true).on_click(cx.listener(|this, _, _, cx| {
                this.model.open_link();
                cx.notify();
            })))
            .child(grey_button("failed-local", "Run IronPet on this computer", true).on_click(cx.listener(|this, _, window, cx| {
                let action = this.model.run_here();
                this.run(action, window, cx);
            })))
    }
}

impl Drop for ServerChoiceView {
    /// A window that closes while a request waits ends the wait, so a token that arrives later is revoked and not kept.
    fn drop(&mut self) {
        self.cancel.store(true, Ordering::SeqCst);
    }
}

impl Render for ServerChoiceView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let system_is_light = matches!(window.appearance(), gpui::WindowAppearance::Light | gpui::WindowAppearance::VibrantLight);
        ui::set_mode(self.state.read(cx).theme.resolve(system_is_light));
        ui::set_text_scale(1.0);
        let p = ui::palette();
        let sprite = None;
        let (chat, footer): (gpui::Div, Vec<AnyElement>) = match self.model.stage().clone() {
            Stage::Choose => self.choose(window, cx),
            Stage::Waiting { server, digits } => {
                let text = first_start::waiting_text(&server.name, digits.as_deref());
                let cancel = grey_button("cancel", "Cancel", true).on_click(cx.listener(|this, _, _, cx| {
                    this.cancel.store(true, Ordering::SeqCst);
                    this.model.cancel();
                    cx.notify();
                }));
                (div().w_full().flex().flex_col().gap(px(10.0)).child(pet_row(&sprite, true, bubble(text))), vec![cancel.into_any_element()])
            }
            Stage::Failed { server, reason } => {
                let text = first_start::failure_text(&server.name, &reason);
                let chat = div()
                    .w_full()
                    .flex()
                    .flex_col()
                    .gap(px(10.0))
                    .child(pet_row(&sprite, true, bubble(text)))
                    .child(indent(self.failure_buttons(cx)));
                (chat, Vec::new())
            }
            Stage::Link { busy, note: line } => {
                let connect = grey_button("link-connect", if busy { "Connecting\u{2026}" } else { "Connect" }, !busy);
                let connect = if busy {
                    connect
                } else {
                    connect.on_click(cx.listener(|this, _, window, cx| {
                        let text = this.link.read(cx).text().to_string();
                        let action = this.model.submit_link(&text);
                        this.run(action, window, cx);
                    }))
                };
                let back = grey_button("link-back", "Back", !busy).on_click(cx.listener(|this, _, _, cx| {
                    this.model.back();
                    cx.notify();
                }));
                let mut body = div().w_full().flex().flex_col().gap(px(10.0)).child(pet_row(&sprite, true, bubble(LINK_HELP))).child(indent(
                    card().p(px(12.0)).flex().items_center().gap(px(8.0)).child(neutral_field(self.link.clone())).child(connect),
                ));
                if let Some(line) = line {
                    body = body.child(indent(div().text_size(ui::tpx(12.0)).text_color(rgb(p.bad)).whitespace_normal().child(SharedString::from(line))));
                }
                body = body.child(indent(div().flex().child(link("link-local", "Run IronPet on this computer").on_click(cx.listener(|this, _, window, cx| {
                    let action = this.model.run_here();
                    this.run(action, window, cx);
                })))));
                (body, vec![back.into_any_element()])
            }
            Stage::StartingLocal => (
                div().w_full().child(pet_row(&sprite, true, bubble("Starting IronPet on this computer\u{2026}"))),
                Vec::new(),
            ),
        };
        let mut right = div().flex().items_center().gap(px(8.0));
        for button in footer {
            right = right.child(button);
        }
        div()
            .id("server-choice")
            .size_full()
            .flex()
            .flex_col()
            .bg(parts::window_bg())
            .text_color(rgb(p.text))
            .child(self.header())
            .child(
                div().id("server-choice-body").flex_1().min_h(px(0.0)).overflow_y_scroll().child(
                    div().w_full().flex().flex_col().items_center().child(div().w_full().max_w(px(COLUMN)).pt(px(24.0)).pb(px(24.0)).child(chat)),
                ),
            )
            .child(
                div()
                    .flex_none()
                    .h(px(65.0))
                    .px(px(20.0))
                    .flex()
                    .items_center()
                    .justify_end()
                    .border_t_1()
                    .border_color(ui::divider())
                    .child(right),
            )
    }
}

/// Opens the window. `on_ready` runs once the app has a server and the window has closed.
pub fn open(cx: &mut App, state: &Entity<AppState>, on_ready: impl FnOnce(&mut App) + 'static) {
    cx.activate(true);
    let state = state.clone();
    let options = WindowOptions {
        // As large as the main window at its first run, where the steps follow.
        window_bounds: Some(WindowBounds::Windowed(Bounds::centered(None, size(px(960.0), px(680.0)), cx))),
        titlebar: Some(gpui::TitlebarOptions { title: Some("ironpet".into()), ..Default::default() }),
        window_min_size: Some(size(px(560.0), px(400.0))),
        app_id: Some("ai.ironpet.desktop".into()),
        ..Default::default()
    };
    let ready = std::cell::RefCell::new(Some(Box::new(on_ready) as Ready));
    let handle = cx.open_window(options, move |_, cx| {
        let ready = ready.borrow_mut().take().expect("the window is built once");
        cx.new(|cx| ServerChoiceView::new(state, ready, cx))
    });
    cx.spawn(async move |_| {
        match handle.await {
            Ok(_handle) => {
                #[cfg(feature = "e2e-hooks")]
                CURRENT.with(|slot| *slot.borrow_mut() = Some(gpui::AnyWindowHandle::from(_handle)));
            }
            Err(e) => eprintln!("ironpet: cannot open the first-start window: {e}"),
        }
    })
    .detach();
}

#[cfg(feature = "e2e-hooks")]
thread_local! {
    static CURRENT: std::cell::RefCell<Option<gpui::AnyWindowHandle>> = const { std::cell::RefCell::new(None) };
}

/// The open window, for a snapshot of it.
#[cfg(feature = "e2e-hooks")]
pub fn current() -> Option<gpui::AnyWindowHandle> {
    CURRENT.with(|slot| *slot.borrow())
}

#[cfg(feature = "e2e-hooks")]
impl ServerChoiceView {
    /// `choose-local`: picks the local card and presses Continue, as two clicks do.
    pub fn e2e_choose_local(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.model.pick_local();
        let action = self.model.continue_pressed();
        self.run(action, window, cx);
    }
}

/// `choice-link <link>` of a script: opens the link field, types the link and presses Connect.
#[cfg(feature = "e2e-hooks")]
pub fn e2e_use_link(cx: &mut App, link: &str) {
    if let Some(handle) = current() {
        let _ = handle.update(cx, |view, window, cx| {
            if let Ok(view) = view.downcast::<ServerChoiceView>() {
                view.update(cx, |this, cx| {
                    this.model.open_link();
                    let action = this.model.submit_link(link);
                    this.run(action, window, cx);
                });
            }
        });
    }
}

/// `choose-local` of a script, on the open window.
#[cfg(feature = "e2e-hooks")]
pub fn e2e_choose_local(cx: &mut App) {
    if let Some(handle) = current() {
        let _ = handle.update(cx, |view, window, cx| {
            if let Ok(view) = view.downcast::<ServerChoiceView>() {
                view.update(cx, |this, cx| this.e2e_choose_local(window, cx));
            }
        });
    }
}
