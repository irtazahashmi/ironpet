//! The windows and the glue around the server the app starts: the start-up, "Close the old app first", the macOS take-over, the
//! notices and "Quit and stop the server". The decisions are in `ironpet_shell_core::bundled_server` and `local_server`.

use std::sync::Mutex;
use std::time::Duration;

use gpui::{div, prelude::*, px, rgb, size, App, Bounds, Context, Entity, SharedString, Window, WindowBounds, WindowOptions};
use ironpet_shell_core::bundled_server::{self as bs, Screen};
use ironpet_shell_core::client::Client;
use ironpet_shell_core::desktop_settings::SettingsStore;
use ironpet_shell_core::local_server::{local, with_patience, Boot, Event, Patient, Pending};
use ironpet_shell_core::pairing::{Pairing, PairingStore};
use ironpet_shell_core::server::{self, Start};
use ironpet_shell_core::server_screens::{Content, ScreenModel, Step};

use crate::state::AppState;
use crate::ui::{self, button, muted};

/// How long the app waits for the server at its start before it opens the window that says the server is still starting.
pub const PATIENCE: Duration = Duration::from_secs(2);

/// What the start-up of the app found, for `main`.
pub struct Found {
    /// The loopback pairing link of a first start.
    pub link: Option<String>,
    /// A window to show before anything else.
    pub screen: Option<Screen>,
    /// The folder of a backup the server made on this start.
    pub backup: Option<String>,
    /// The start has not finished after `PATIENCE`. It goes on in the background, and the waiting window takes its result.
    pub pending: Option<Pending<Boot>>,
}

impl Found {
    /// A start that started nothing: the first-start question comes first.
    pub fn none() -> Self {
        Found { link: None, screen: None, backup: None, pending: None }
    }
}

/// The start after the person chose "Run IronPet on this computer" on the first-start screen. It runs what `boot` runs: a fast start
/// pairs with the link the server printed and `on_ready` opens the app, and a slow or failed start hands over to the same windows as
/// any start. `release` closes the first-start window right before the app or one of those windows opens.
pub fn start_local_after_choice(cx: &mut App, state: &Entity<AppState>, release: Box<dyn FnOnce(&mut App)>, on_ready: Box<dyn FnOnce(&mut App)>) {
    enum Next {
        Settled(Settled),
        Pending(Pending<Boot>),
    }
    let task = cx.background_executor().spawn(async move {
        match with_patience(PATIENCE, || local().boot(false)) {
            Patient::Done(boot) => Next::Settled(settle(boot, false)),
            Patient::Pending(pending) => Next::Pending(pending),
        }
    });
    let state = state.clone();
    cx.spawn(async move |cx| {
        let next = task.await;
        let _ = cx.update(|cx| {
            release(cx);
            match next {
                Next::Settled(Ok((pairing, backup, _))) => {
                    state.update(cx, |s, cx| s.use_server(&pairing, cx));
                    supervise();
                    if let Some(path) = backup {
                        open_backup_notice(cx, &state, &path);
                    }
                    on_ready(cx);
                }
                Next::Settled(Err(screen)) => open_screen(cx, &state, &screen, on_ready),
                Next::Pending(pending) => open_pending(cx, &state, pending, on_ready),
            }
        });
    })
    .detach();
}

/// Starts or finds the server when the pairing allows it. Waits at most `PATIENCE` for it.
pub fn boot() -> Found {
    boot_with_patience(PATIENCE)
}

pub fn boot_with_patience(patience: Duration) -> Found {
    match with_patience(patience, || local().boot(false)) {
        Patient::Done(Boot::NotLocal) => Found { link: None, screen: None, backup: None, pending: None },
        Patient::Done(Boot::Running { link, backup }) => Found { link, screen: None, backup, pending: None },
        Patient::Done(Boot::Screen(screen)) => Found { link: None, screen: Some(screen), backup: None, pending: None },
        Patient::Pending(pending) => Found { link: None, screen: None, backup: None, pending: Some(pending) },
    }
}

static EVENTS: Mutex<Vec<Event>> = Mutex::new(Vec::new());

/// Starts the supervisor, which starts a crashed server again while the app runs.
pub fn supervise() {
    local().supervise(|event| EVENTS.lock().unwrap_or_else(|e| e.into_inner()).push(event));
}

/// Opens a window for each thing the supervisor reported since the last call.
pub fn poll_events(cx: &mut App, state: &Entity<AppState>) {
    let events = std::mem::take(&mut *EVENTS.lock().unwrap_or_else(|e| e.into_inner()));
    for event in events {
        match event {
            Event::Screen(screen) => open_screen(cx, state, &screen, |_| {}),
            Event::GaveUp { log } => open_model(cx, state, ScreenModel::gave_up(&log), |_| {}),
            Event::Front(status) => crate::phone::set_status(status),
        }
    }
}

/// "Quit and stop the server": the server and the front stop, then the app quits.
pub fn quit_and_stop(cx: &mut App) {
    stop_local_server();
    cx.quit();
}

/// The server half of "Quit and stop the server": the local server and the phone front stop, and the supervisor does not start them again.
pub fn stop_local_server() {
    local().quit_and_stop();
}

/// After an update that could not be installed: the local server starts again and the supervisor watches it, as before the update.
#[cfg(windows)]
pub fn resume_local_server() {
    let _ = local().resume_after_switch();
    let remote = SettingsStore::new(SettingsStore::default_path().unwrap_or_else(|| "desktop-settings.json".into())).load().remote_enabled;
    let _ = local().apply_front(remote);
}

/// "A backup of your data is in <path>." Shown once, on the start that made the backup.
pub fn open_backup_notice(cx: &mut App, state: &Entity<AppState>, path: &str) {
    open_model(cx, state, ScreenModel::backup_made(path), |_| {});
}

/// "<reason> ironpet is still connected to <kept>." Shown when a link given at start did not work and a saved pairing stays.
pub fn open_link_notice(cx: &mut App, state: &Entity<AppState>, reason: &str, kept: &str) {
    open_model(cx, state, ScreenModel::start_link_refused(reason, kept), |_| {});
}

/// The window for `screen`. `on_ready` runs when the server answers and the app is paired.
pub fn open_screen(cx: &mut App, state: &Entity<AppState>, screen: &Screen, on_ready: impl FnOnce(&mut App) + 'static) {
    open_model(cx, state, ScreenModel::for_screen(screen), on_ready);
}

/// The window that says the server is still starting. It takes the result of the start that `boot` left pending, pairs and opens the
/// app through `on_ready`, or shows the window for what the start found.
pub fn open_pending(cx: &mut App, state: &Entity<AppState>, pending: Pending<Boot>, on_ready: impl FnOnce(&mut App) + 'static) {
    let model = ScreenModel::starting(local().log_path().as_deref());
    open_model_with(cx, state, model, Some(pending), on_ready);
}

/// What a finished start gives the window: the pairing, the backup it made and the Keychain prompts to expect.
type Settled = Result<(Pairing, Option<String>, u64), Screen>;

fn settle(boot: Boot, take_over: bool) -> Settled {
    match boot {
        Boot::Running { link, backup } => pair_with(link)
            .map(|pairing| {
                let prompts = if take_over { bs::expected_key_prompts(&Client::for_pairing(&pairing)).unwrap_or(0) } else { 0 };
                (pairing, backup, prompts)
            })
            .map_err(|e| Screen::StartFailed { log: local().log_path().unwrap_or_default(), detail: e }),
        Boot::Screen(screen) => Err(screen),
        Boot::NotLocal => Err(Screen::StartFailed { log: Default::default(), detail: "This app has no server program next to it.".into() }),
    }
}

fn pair_with(link: Option<String>) -> Result<Pairing, String> {
    let path = PairingStore::default_path().ok_or("Cannot find the folder for the pairing file.")?;
    match server::start(&PairingStore::system(path), link.as_deref(), &server::this_device_name(), Duration::from_secs(1), || {}) {
        Start::Paired(pairing) => Ok(pairing),
        Start::NeedsLink { note } => Err(note.unwrap_or_else(|| "The server did not accept this app.".into())),
        Start::TokenUnavailable { message } => Err(message),
    }
}

fn settings() -> SettingsStore {
    SettingsStore::new(SettingsStore::default_path().unwrap_or_else(|| "desktop-settings.json".into()))
}

type Ready = Box<dyn FnOnce(&mut App)>;

pub struct ScreenView {
    state: Entity<AppState>,
    model: ScreenModel,
    on_ready: Option<Ready>,
    /// The pairing the take-over made, for the last step.
    pairing: Option<Pairing>,
    takeover: bs::Takeover,
    /// A start that `main` left running when it opened this window.
    pending: Option<Pending<Boot>>,
}

impl ScreenView {
    pub fn new(state: Entity<AppState>, model: ScreenModel, on_ready: Ready) -> Self {
        Self { state, model, on_ready: Some(on_ready), pairing: None, takeover: bs::Takeover::new(), pending: None }
    }

    /// Waits for the start in the background, then runs the same steps as a press of Try again.
    fn await_pending(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(pending) = self.pending.take() else { return };
        self.model.busy = true;
        let task = cx.background_spawn(async move {
            let boot = pending.wait().unwrap_or_else(|| {
                Boot::Screen(Screen::StartFailed { log: local().log_path().unwrap_or_default(), detail: "The server start stopped without a result.".into() })
            });
            settle(boot, false)
        });
        self.finish_start(task, false, window, cx);
    }

    /// For the previews: a window that does nothing.
    #[cfg(feature = "previews")]
    pub fn preview(state: Entity<AppState>, model: ScreenModel) -> Self {
        Self::new(state, model, Box::new(|_| {}))
    }

    fn finish(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(done) = self.on_ready.take() {
            cx.defer(move |cx| done(cx));
        }
        window.remove_window();
    }

    fn press(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.model.busy {
            return;
        }
        match self.model.step.clone() {
            Step::Notice => window.remove_window(),
            Step::CloseOldApp => self.start(false, window, cx),
            Step::Intro => {
                let answer = self.model.stop_login_item;
                settings().update(|s| s.stop_old_login_item = Some(answer));
                self.takeover.confirm(answer);
                self.model.step = Step::Starting;
                self.start(true, window, cx);
            }
            Step::Keys { .. } => self.import(cx),
            Step::Done => self.finish(window, cx),
            Step::Starting | Step::Waiting | Step::Importing => {}
        }
    }

    /// Starts the server off the main thread. `take_over` goes on to the keys step, the other kind ends the window.
    fn start(&mut self, take_over: bool, window: &mut Window, cx: &mut Context<Self>) {
        self.model.busy = true;
        cx.notify();
        let task = cx.background_spawn(async move { settle(local().boot(true), take_over) });
        self.finish_start(task, take_over, window, cx);
    }

    /// The steps after a start settled: use the pairing, start the supervisor, show the backup notice and close, or show the window
    /// for the screen it found.
    fn finish_start(&mut self, task: gpui::Task<Settled>, take_over: bool, window: &mut Window, cx: &mut Context<Self>) {
        let state = self.state.clone();
        cx.spawn_in(window, async move |this, cx| {
            let result = task.await;
            if let Ok((pairing, _, _)) = &result {
                let _ = state.update(cx, |s, cx| s.use_server(pairing, cx));
                let pairing = pairing.clone();
                cx.background_executor().spawn(async move { crate::phone::after_start(&pairing) }).detach();
            }
            let _ = this.update_in(cx, |this, window, cx| {
                this.model.busy = false;
                match result {
                    Ok((pairing, backup, prompts)) if take_over => {
                        this.pairing = Some(pairing);
                        let _ = this.takeover.started(Ok(backup.clone()));
                        this.model.backup = backup;
                        this.model.step = Step::Keys { prompts };
                        crate::server_boot::supervise();
                    }
                    Ok((_, backup, _)) => {
                        crate::server_boot::supervise();
                        if let Some(path) = backup {
                            let state = this.state.clone();
                            cx.defer(move |cx| open_backup_notice(cx, &state, &path));
                        }
                        this.finish(window, cx);
                        return;
                    }
                    Err(screen) => {
                        let _ = this.takeover.started(Err(screen.clone()));
                        let keep = this.on_ready.take();
                        this.model = ScreenModel::for_screen(&screen);
                        this.on_ready = keep;
                    }
                }
                cx.notify();
            });
        })
        .detach();
    }

    /// `IRONPET_E2E_TAKEOVER=1` (an `e2e-hooks` build only): presses the take-over screen's button for each step, with the answer
    /// "do not stop the old login item", so no old app is ever uninstalled. `scripts/switch_check.py` uses it, because nobody is there
    /// to click. It goes through `press`, the method a click calls.
    #[cfg(feature = "e2e-hooks")]
    fn e2e_press(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if std::env::var_os("IRONPET_E2E_TAKEOVER").is_none_or(|v| v.is_empty()) || self.model.busy {
            return;
        }
        if matches!(self.model.step, Step::Intro | Step::Keys { .. } | Step::Done) {
            self.model.stop_login_item = false;
            let handle = window.window_handle();
            cx.defer(move |cx| {
                let _ = handle.update(cx, |view, window, cx| {
                    if let Ok(view) = view.downcast::<ScreenView>() {
                        view.update(cx, |this, cx| {
                            if !this.model.busy {
                                this.press(window, cx);
                            }
                        });
                    }
                });
            });
        }
    }

    /// The import of the old app's keys, then the old app's `--uninstall` once when the person asked for it.
    fn import(&mut self, cx: &mut Context<Self>) {
        let Some(pairing) = self.pairing.clone() else { return };
        self.model.step = Step::Importing;
        self.model.busy = true;
        cx.notify();
        let mut takeover = self.takeover.clone();
        let task = cx.background_spawn(async move {
            // The state machine runs the import and then the old app's `--uninstall` once, and only after a started server (its backup
            // succeeded) and the person's confirmation.
            let import = || {
                let mut lines = Vec::new();
                match bs::import_keys(&Client::for_pairing(&pairing)) {
                    Ok(result) => {
                        lines.push(format!("{} saved keys are now in ironpet.", result.imported.len()));
                        if !result.refused.is_empty() {
                            lines.push(format!("{} were refused and stay in the old app. Enter them again.", result.refused.len()));
                        }
                    }
                    Err(e) => lines.push(format!("Saved keys could not be imported: {e}")),
                }
                lines
            };
            let store = settings();
            let mut ran = store.load().old_app_uninstall_ran;
            let exe = bs::old_app_executable(std::path::Path::new(bs::OLD_APP_EXECUTABLE), bs::launch_services_executable());
            let lines = takeover.finish(import, exe.as_deref(), &bs::SystemUninstall, &mut ran);
            store.update(|s| s.old_app_uninstall_ran = ran);
            lines
        });
        cx.spawn(async move |this, cx| {
            let lines = task.await;
            let _ = this.update(cx, |this, cx| {
                this.model.busy = false;
                this.model.lines = lines;
                this.model.step = Step::Done;
                cx.notify();
            });
        })
        .detach();
    }
}

impl Render for ScreenView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let system_is_light = matches!(window.appearance(), gpui::WindowAppearance::Light | gpui::WindowAppearance::VibrantLight);
        ui::set_mode(self.state.read(cx).theme.resolve(system_is_light));
        // The Text size is the main window's. The buttons and switches this window shares with it draw at Medium.
        ui::set_text_scale(1.0);
        #[cfg(feature = "e2e-hooks")]
        self.e2e_press(window, cx);
        let p = ui::palette();
        let Content { title, paragraphs, lines, question, button: label, busy } = self.model.content();
        let mut column = div()
            .size_full()
            .bg(rgb(p.content_bg))
            .text_color(rgb(p.text))
            .p_5()
            .flex()
            .flex_col()
            .gap_3()
            .child(div().text_size(px(15.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(SharedString::from(title)));
        for paragraph in paragraphs {
            column = column.child(div().text_size(px(12.0)).child(SharedString::from(paragraph)));
        }
        if let Some((label, detail, on)) = question {
            column = column.child(
                div()
                    .flex()
                    .flex_col()
                    .gap_1()
                    .child(
                        div().flex().items_center().gap_2().child(
                            ui::switch("takeover-login", on, true).on_click(cx.listener(|this, _, _, cx| {
                                this.model.stop_login_item = !this.model.stop_login_item;
                                cx.notify();
                            })),
                        ).child(div().text_size(px(12.0)).child(SharedString::from(label))),
                    )
                    .child(muted(detail)),
            );
        }
        for line in lines {
            column = column.child(div().text_size(px(11.0)).text_color(rgb(p.muted)).child(SharedString::from(line)));
        }
        if let Some(label) = label {
            column = column.child(div().flex().child(
                button("server-screen-button", label, p.text).opacity(if busy { 0.5 } else { 1.0 }).on_click(cx.listener(|this, _, window, cx| this.press(window, cx))),
            ));
        }
        column
    }
}

fn open_model(cx: &mut App, state: &Entity<AppState>, model: ScreenModel, on_ready: impl FnOnce(&mut App) + 'static) {
    open_model_with(cx, state, model, None, on_ready);
}

fn open_model_with(cx: &mut App, state: &Entity<AppState>, model: ScreenModel, pending: Option<Pending<Boot>>, on_ready: impl FnOnce(&mut App) + 'static) {
    cx.activate(true);
    let state = state.clone();
    let height = if matches!(model.step, Step::Intro) { 420.0 } else { 280.0 };
    let options = WindowOptions {
        window_bounds: Some(WindowBounds::Windowed(Bounds::centered(None, size(px(520.0), px(height)), cx))),
        titlebar: Some(gpui::TitlebarOptions { title: Some("ironpet".into()), ..Default::default() }),
        is_resizable: false,
        app_id: Some("ai.ironpet.desktop".into()),
        ..Default::default()
    };
    let slot = std::cell::RefCell::new(Some((model, Box::new(on_ready) as Ready, pending)));
    let handle = cx.open_window(options, move |window, cx| {
        let (model, ready, pending) = slot.borrow_mut().take().expect("the window is built once");
        let view = cx.new(|_| {
            let mut view = ScreenView::new(state, model, ready);
            view.pending = pending;
            view
        });
        if view.read(cx).pending.is_some() {
            view.update(cx, |this, cx| this.await_pending(window, cx));
        }
        view
    });
    cx.spawn(async move |_| {
        if let Err(e) = handle.await {
            eprintln!("ironpet: cannot open the server window: {e}");
        }
    })
    .detach();
}
