//! ironpet desktop shell. It shows a tray icon, the pet window and one main window, and talks to the host only through the API in
//! `docs/protocol.md`. Start it with `--pair <link>` (or `IRONPET_PAIR_LINK`) to connect to the server of that link, also when a
//! pairing is saved; a start without a link uses the stored pairing.

mod actions_view;
mod app_icons;
mod app_menu;
mod assets;
mod backdrop;
mod automations_view;
mod browse_view;
mod backend;
mod connect;
mod chat_view;
mod dashboards_view;
mod node_view;
mod dictator;
#[cfg(feature = "e2e-hooks")]
mod e2e;
#[cfg(any(windows, target_os = "macos", target_os = "linux"))]
mod host_view;
mod hotkey;
mod paste;
#[cfg(any(target_os = "linux", test))]
mod sni;
mod tray_look;
mod shortcut_status;
mod signal;
mod wake;
mod whisper;
mod pill;
mod global_esc;
#[cfg(any(target_os = "macos", windows))]
mod reply_overlay;
#[cfg(windows)]
mod reply_windows;
#[cfg(target_os = "macos")]
mod screen_ask;
mod main_window;
mod notifications_view;
mod notifier;
mod onboarding_view;
mod pet_frame;
mod pet_view;
mod phone;
#[cfg(feature = "previews")]
mod previews;
mod calendar;
mod desktop_agent;
mod desktop_control;
mod screen_capture;
mod screen_history;
mod screen_view;
mod selectable_text;
mod server_boot;
mod server_choice_view;
mod settings_view;
mod state;
mod tasks_view;
mod terminal_view;
mod timeline_view;
mod text_input;
mod ui;
mod updates;
// The recording pieces of Windows and Linux (#1305).
#[cfg_attr(target_os = "macos", allow(dead_code))]
mod call_offer_view;
#[cfg_attr(target_os = "macos", allow(dead_code))]
mod pet_bubble;
mod pet_menu;
#[cfg(any(windows, target_os = "linux"))]
mod call_offers;
#[cfg(not(target_os = "macos"))]
mod call_reader;
#[cfg(not(target_os = "macos"))]
mod call_watch;
#[cfg(windows)]
mod loopback_windows;
mod meeting_audio;
#[cfg(not(target_os = "macos"))]
mod capture_facts;
mod meeting_client;
#[cfg(not(target_os = "macos"))]
mod meeting_devices;
mod meeting_panel;
#[cfg(target_os = "macos")]
mod meeting_tap;
#[cfg(feature = "e2e-hooks")]
mod e2e_audio;
mod speaker_prompt;
mod transcripts_view;
mod voice_io;
mod waiting_view;
mod windows;

use std::cell::RefCell;
use std::rc::Rc;
use std::sync::Arc;
use std::time::Duration;

use gpui::{App, AppContext as _, QuitMode};
use ironpet_shell_core::client::Client;
use ironpet_shell_core::desktop_settings::SettingsStore;
use ironpet_shell_core::menu::{tray_menu, MenuAction, MenuEntry};
use ironpet_shell_core::nav::PetChoice;
use ironpet_shell_core::notify::Target;
use ironpet_shell_core::pairing::{Pairing, PairingStore};
use ironpet_shell_core::server::{self, Start, StartLink};

use crate::state::{AppState, Setup};
use crate::windows::{open_target, open_target_for, sync_pet, Windows};

/// How long the main loop sleeps when nothing rings it. Every source of work rings, so this is only a safety net.
const IDLE_TIMEOUT: Duration = Duration::from_secs(2);

fn main() {
    // `ironpet --version` prints what the build records, for the package checks: `<version>` or `<version>+<build>`.
    if std::env::args().nth(1).as_deref() == Some("--version") {
        println!("{}", ironpet_shell_core::bundled_server::version_line());
        return;
    }
    #[cfg(feature = "previews")]
    if let Some(dir) = std::env::args()
        .skip_while(|a| a != "--render-previews")
        .nth(1)
    {
        return previews::run(std::path::PathBuf::from(dir));
    }
    if let Some(link) = std::env::args().skip_while(|a| a != "--phone-link").nth(1) {
        std::process::exit(phone::print_phone_link(&link));
    }
    #[cfg(feature = "e2e-hooks")]
    {
        e2e::require_throwaway_keychain();
        e2e::watch_start();
    }
    // Windows: an update that was cut off is finished or undone, and the old files of a finished one are deleted, before the server boots.
    updates::recover_at_start();
    // On macOS the files of an older build move from the shared `IronPet` folder to the app's own, before anything reads them.
    ironpet_shell_core::config_move::move_for_this_account();
    // A link given at start wins over the saved pairing. It is used before the bundled server starts, see `use_start_link`.
    let start_link = use_start_link_arg();
    // The server that comes with the app starts first, when the pairing allows it. A first start gives the link to pair with.
    // A new install asks where IronPet runs before any server starts. An existing install boots as before.
    let ask_where = ironpet_shell_core::first_start::ask_at_start(!matches!(start_link, StartLink::NoLink));
    let found = if ask_where { server_boot::Found::none() } else { server_boot::boot() };
    let (found_screen, found_backup) = (found.screen.clone(), found.backup.clone());
    let mut found_pending = found.pending;
    // With no pairing the app opens its Connect window instead of exiting. The backend then waits for a pairing.
    let (pairing, token_notice, link_note) = connect_or_pair(found.link.clone(), &start_link);
    // Phones reach the host through this while the app runs. The app owns it, so quitting the app closes the LAN port.
    let settings_at_start = SettingsStore::new(SettingsStore::default_path().unwrap_or_else(|| "desktop-settings.json".into())).load();
    if let Some(pairing) = &pairing {
        phone::remember_host(&pairing.base_url);
    }
    phone::apply(settings_at_start.remote_enabled);
    // A click on a notification arrives on another thread. The loop below opens the window it names.
    let (clicks_tx, clicks_rx) = signal::wake_channel();
    let setup = Setup {
        // A client for nothing, until the Connect window gives the app a pairing.
        client: Arc::new(match &pairing {
            Some(pairing) => Client::for_pairing(pairing),
            None => Client::new(backend::UNPAIRED_ADDRESS, None),
        }),
        settings: Arc::new(SettingsStore::new(
            SettingsStore::default_path().unwrap_or_else(|| "desktop-settings.json".into()),
        )),
        host_name: pairing.as_ref().map(connect::server_label).unwrap_or_default(),
    };
    let paired = pairing.is_some();
    ironpet_shell_core::device_tools::service::global().set_notifier(notifier::tool_notifier(clicks_tx.clone()));
    ironpet_shell_core::device_tools::service::global().set_screen_source(screen_capture::system_source());
    if let Some(source) = desktop_control::system_source() {
        ironpet_shell_core::device_tools::service::global().set_desktop_source(source);
    }
    screen_history::install();
    if let Some(source) = calendar::system_source() {
        ironpet_shell_core::device_tools::service::global().set_calendar_source(source);
    }
    #[cfg(any(windows, target_os = "linux"))]
    let call_offer_notifier = notifier::tool_notifier(clicks_tx.clone());
    let update_notifier = notifier::system_notifier(clicks_tx.clone());
    // "Show system notifications" gates the bubbles and approvals the backend announces. The update notices and the `notify` tool do not
    // go through it. The Settings switch changes the flag, and the gate reads it when each announcement arrives.
    let notifications_off = Arc::new(std::sync::atomic::AtomicBool::new(settings_at_start.system_notifications_off));
    let backend = backend::start(pairing, notifier::gated(notifier::system_notifier(clicks_tx), notifications_off.clone()));
    let commands_for_state = backend.commands.clone();
    let press_commands = backend.commands.clone();
    let updates = backend.updates;

    gpui_platform::application()
        .with_assets(assets::Assets)
        .with_quit_mode(QuitMode::Explicit)
        .run(move |cx: &mut App| {
            text_input::bind_keys(cx);
            chat_view::bind_keys(cx);
            // Sparkle on macOS, the daily release check elsewhere. Before the menu, which offers Check for Updates only when it runs.
            updates::start(update_notifier);
            app_menu::install(cx);
            let first_run = !setup.settings.load().onboarding_done;
            let saved_hotkey = setup.settings.load().hotkey;
            let state = cx.new(|_| {
                let mut state = AppState::new(commands_for_state);
                let saved = setup.settings.load();
                state.theme = saved.theme;
                // The first frame paints the background the last run kept, not the default.
                state.chrome = ironpet_shell_core::background::Chrome::from_saved(&saved);
                ui::set_theme_choice(saved.theme);
                state.load_window_settings(&saved);
                state.system_notifications_off = notifications_off;
                state.setup = Some(setup);
                state.unpaired = !paired;
                state
            });
            let windows = Rc::new(RefCell::new(Windows::default()));
            // The pet and the loop below wait for the app to open: before a pairing only the Connect window shows.
            let app_open = Rc::new(std::cell::Cell::new(false));
            let open_app = {
                let (state, windows, app_open) = (state.clone(), windows.clone(), app_open.clone());
                move |cx: &mut App| {
                    app_open.set(true);
                    // A pet the person hid stays hidden after a restart.
                    sync_pet(cx, &state, &windows);
                    if first_run {
                        // The first start leads the person through choosing an agent and a pet.
                        open_target(cx, &state, &windows, Target::Chat);
                    }
                }
            };
            // The start of the server takes its time: the app opens as soon as the waiting window gets the server's answer.
            let pending = found_pending.take();
            let is_pending = pending.is_some();
            match (&found_screen, pending) {
                (_, Some(pending)) if paired => {
                    open_app(cx);
                    server_boot::open_pending(cx, &state, pending, |_| {});
                }
                (_, Some(pending)) => server_boot::open_pending(cx, &state, pending, open_app),
                // A window about the server comes first. With a pairing the app opens as well and shows that it cannot reach the server.
                (Some(screen), None) if paired => {
                    open_app(cx);
                    server_boot::open_screen(cx, &state, screen, |_| {});
                }
                (Some(screen), None) => server_boot::open_screen(cx, &state, screen, open_app),
                (None, None) if paired => open_app(cx),
                // The question comes first. The server of the app starts only when the person chooses it.
                (None, None) if ask_where => server_choice_view::open(cx, &state, open_app),
                (None, None) => {
                    connect::open_connect_window(cx, &state, token_notice.clone(), link_note.clone(), open_app);
                }
            }
            if let Some(path) = &found_backup {
                server_boot::open_backup_notice(cx, &state, path);
            }
            if let StartLink::Refused { reason, kept: Some(kept) } = &start_link {
                server_boot::open_link_notice(cx, &state, reason, kept);
            }
            // While the start is pending the waiting window starts the supervisor, after the start ended.
            if found_screen.is_none() && !is_pending && !ask_where {
                server_boot::supervise();
            }

            #[cfg(any(windows, target_os = "macos", target_os = "linux"))]
            let mut tray = tray::Tray::new(state.read(cx).pet_shown);
            #[cfg(any(windows, target_os = "macos", target_os = "linux"))]
            let mut tray_pet_shown = state.read(cx).pet_shown;
            #[cfg(any(windows, target_os = "macos", target_os = "linux"))]
            let mut hotkey = hotkey::GlobalHotkey::register(
                hotkey::setting().or(saved_hotkey).as_deref(),
                &poll_settings_of(&state),
            );
            #[cfg(any(windows, target_os = "macos", target_os = "linux"))]
            let mut shortcuts_paused = false;
            #[cfg(any(windows, target_os = "macos", target_os = "linux"))]
            let dictator = dictator::make(&state, cx);
            #[cfg(any(windows, target_os = "macos", target_os = "linux"))]
            let desktop_agent = {
                let (state, windows) = (state.clone(), windows.clone());
                desktop_agent::make(&state.clone(), windows.clone(), Rc::new(move |cx| open_target(cx, &state, &windows, ironpet_shell_core::notify::Target::DesktopAgent)), cx)
            };
            let mut wake_controller = wake::Controller::new();
            wake_controller.start(
                poll_settings_of(&state).wake_word,
                &state.read(cx).pet.as_ref().map(|p| p.name.clone()).unwrap_or_default(),
            );
            #[cfg(any(windows, target_os = "macos", target_os = "linux"))]
            let pill_window = Rc::new(RefCell::new(pill::Slot::default()));
            #[cfg(any(target_os = "macos", windows))]
            let reply_window = Rc::new(RefCell::new(reply_overlay::Slot::default()));
            #[cfg(any(target_os = "macos", windows))]
            let reply_shown = Rc::new(RefCell::new(ironpet_shell_core::reply_draft::Overlay::Hidden));

            #[cfg(any(windows, target_os = "macos", target_os = "linux"))]
            meeting_panel::start(cx, &state);
            #[cfg(any(windows, target_os = "linux"))]
            pet_bubble::start(cx, &state, windows.clone());
            #[cfg(any(windows, target_os = "linux"))]
            call_offers::start(cx, &state, windows.clone(), call_offer_notifier.clone());

            #[cfg(feature = "e2e-hooks")]
            e2e::start(cx, state.clone(), windows.clone());

            let poll_state = state.clone();
            let poll_windows = windows.clone();
            // The loop sleeps until a thread rings (`signal`), a state or the dictation bar changes, or the timeout passes. Only a listener
            // that holds the microphone needs the short timeout, to pump its audio.
            let mut bell = signal::install();
            cx.observe(&state, |_, _| signal::ring()).detach();
            #[cfg(any(windows, target_os = "macos", target_os = "linux"))]
            cx.observe(&dictator, |_, _| signal::ring()).detach();
            cx.spawn(async move |cx| loop {
                let timeout = if wake_controller.needs_ticks() { Duration::from_millis(40) } else { IDLE_TIMEOUT };
                {
                    use futures::StreamExt;
                    let rung = bell.next();
                    let timer = cx.background_executor().timer(timeout);
                    futures::pin_mut!(rung);
                    futures::future::select(rung, timer).await;
                }
                cx.update(|cx| {
                    server_boot::poll_events(cx, &poll_state);
                    updates::tick(cx, &poll_state, &poll_windows);
                    while let Ok(update) = updates.try_recv() {
                        poll_state.update(cx, |state, cx| state.apply(update, cx));
                    }
                    while let Ok(click) = clicks_rx.try_recv() {
                        // A button of a notification sends its press and opens nothing.
                        if let Some(press) = click.press {
                            let _ = press_commands.send(backend::Command::Press(press));
                            continue;
                        }
                        if click.notification.is_some() {
                            poll_state.update(cx, |s, _| s.pending_notification = click.notification);
                        }
                        // A toast for a chat opens that pet's chat. The first pet when the toast names none.
                        let pet = if click.target == Target::Chat { PetChoice::Of(click.agent) } else { PetChoice::Keep };
                        open_target_for(cx, &poll_state, &poll_windows, click.target, pet);
                    }
                    #[cfg(any(windows, target_os = "macos", target_os = "linux"))]
                    {
                        // While a field of the Keyboard shortcuts page records keys, the global shortcuts are released, so a key pressed
                        // for the new combination does not run what it is bound to now. They come back when recording ends.
                        let recording = poll_state.read(cx).shortcut_recording;
                        let shortcuts = !recording && poll_state.update(cx, |s, _| std::mem::take(&mut s.shortcuts_changed));
                        if recording != shortcuts_paused {
                            shortcuts_paused = recording;
                            if recording {
                                drop(hotkey.take());
                            } else if !shortcuts {
                                let settings = poll_settings_of(&poll_state);
                                hotkey = hotkey::GlobalHotkey::register(None, &settings);
                            }
                        }
                        if shortcuts {
                            // The old registrations are released first, so a small change of the same combination is not refused.
                            drop(hotkey.take());
                            let settings = poll_settings_of(&poll_state);
                            hotkey = hotkey::GlobalHotkey::register(None, &settings);
                        }
                    }
                    #[cfg(any(windows, target_os = "macos", target_os = "linux"))]
                    for pressed in hotkey.as_ref().map(|h| h.poll()).unwrap_or_default() {
                        match pressed {
                            hotkey::Pressed::Chat => open_target(
                                cx,
                                &poll_state,
                                &poll_windows,
                                ironpet_shell_core::notify::Target::Chat,
                            ),
                            hotkey::Pressed::Voice(press) if press.shortcut == ironpet_shell_core::shortcuts::Shortcut::Meeting => {
                                // Start or stop stops the recording meeting. It reads the host off the main thread.
                                if press.down {
                                    if let Some(setup) = poll_state.read(cx).setup.clone() {
                                        std::thread::spawn(move || {
                                            if let ironpet_shell_core::meeting_page::Pressed::Failed(e) = ironpet_shell_core::meeting_page::press(&*setup.client) {
                                                eprintln!("ironpet: Start or stop: {e}");
                                            }
                                        });
                                    }
                                }
                            }
                            #[cfg(windows)]
                            hotkey::Pressed::Voice(press) if press.shortcut == ironpet_shell_core::shortcuts::Shortcut::ReplyDraft => {
                                // The app reads the field in front, has the server draft, and writes the reply. A second press cancels.
                                if press.down {
                                    if let Some(setup) = poll_state.read(cx).setup.clone() {
                                        reply_windows::press(setup.client.clone());
                                    }
                                }
                            }
                            #[cfg(target_os = "macos")]
                            hotkey::Pressed::Voice(press) if press.shortcut == ironpet_shell_core::shortcuts::Shortcut::ReplyDraft => {
                                // The Mac server reads the field in front, drafts and writes the reply. The app draws the overlay.
                                if press.down {
                                    if let Some(setup) = poll_state.read(cx).setup.clone() {
                                        reply_overlay::press(setup.client.clone());
                                    }
                                }
                            }
                            hotkey::Pressed::Voice(press) if press.shortcut == ironpet_shell_core::shortcuts::Shortcut::CopyVersion => {
                                if press.down {
                                    copy_version(cx);
                                }
                            }
                            #[cfg(target_os = "macos")]
                            hotkey::Pressed::Voice(press)
                                if matches!(
                                    press.shortcut,
                                    ironpet_shell_core::shortcuts::Shortcut::CaptureWindow | ironpet_shell_core::shortcuts::Shortcut::CaptureRegion
                                ) =>
                            {
                                if press.down {
                                    screen_ask::press(cx, &poll_state, &poll_windows, press.shortcut == ironpet_shell_core::shortcuts::Shortcut::CaptureRegion);
                                }
                            }
                            hotkey::Pressed::Voice(press) if press.shortcut == ironpet_shell_core::shortcuts::Shortcut::DesktopAgent => {
                                desktop_agent.update(cx, |a, cx| a.press(press, cx));
                            }
                            hotkey::Pressed::Voice(press) if press.shortcut == ironpet_shell_core::shortcuts::Shortcut::Dictation => {
                                dictator.update(cx, |d, cx| d.press(press, cx));
                            }
                            hotkey::Pressed::Voice(press) => {
                                // The voice note and the spoken message belong to the chat window. A press opens it, and its view
                                // takes the press from the state.
                                if press.down {
                                    open_target(cx, &poll_state, &poll_windows, ironpet_shell_core::notify::Target::Chat);
                                }
                                poll_state.update(cx, |s, cx| {
                                    s.voice_presses.push(press);
                                    cx.notify();
                                });
                            }
                        }
                    }
                    {
                        let name = poll_state.read(cx).pet.as_ref().map(|p| p.name.clone()).unwrap_or_default();
                        wake_controller.set_pet_name(&name);
                        wake_controller.set_desktop_name(poll_state.read(cx).desktop_agent.wake_name());
                        if let Some(text) = wake::take_desktop_wake() {
                            #[cfg(any(windows, target_os = "macos", target_os = "linux"))]
                            desktop_agent.update(cx, |a, cx| a.wake(&text, cx));
                        }
                        wake_controller.tick();
                        if wake::wake_pending() {
                            // The phrase was heard: the chat opens and starts the spoken conversation.
                            open_target(cx, &poll_state, &poll_windows, ironpet_shell_core::notify::Target::Chat);
                            poll_state.update(cx, |_, cx| cx.notify());
                        }
                    }
                    #[cfg(any(target_os = "macos", windows))]
                    reply_overlay::sync(cx, &reply_window, &reply_shown);
                    #[cfg(any(windows, target_os = "macos", target_os = "linux"))]
                    {
                        // The dictation bar is open while there is something to show, and it never takes the focus.
                        let show = pill::current(dictator.read(cx)) != pill::Bar::Hidden;
                        let current = std::mem::take(&mut *pill_window.borrow_mut());
                        match (show, current) {
                            (true, pill::Slot::Closed) => pill::open(cx, &dictator, &pill_window),
                            (false, pill::Slot::Open(handle)) => {
                                let _ = handle.update(cx, |_, window, _| window.remove_window());
                            }
                            (_, other) => *pill_window.borrow_mut() = other,
                        }
                    }
                    #[cfg(any(windows, target_os = "macos", target_os = "linux"))]
                    tray.set_waiting(poll_state.read(cx).waiting.count());
                    {
                        let state = poll_state.read(cx);
                        let look = tray_look::state_of(state, meeting_panel::recording());
                        tray.set_look(&look, state.sheet.as_deref());
                    }
                    #[cfg(any(windows, target_os = "macos", target_os = "linux"))]
                    while let Some(action) = tray.poll() {
                        run_action(action, cx, &poll_state, &poll_windows);
                    }
                    // The pet window and the tray entry follow "Show pet on screen", whichever side changed it.
                    if app_open.get() {
                        sync_pet(cx, &poll_state, &poll_windows);
                    }
                    #[cfg(any(windows, target_os = "macos", target_os = "linux"))]
                    {
                        let shown = poll_state.read(cx).pet_shown;
                        if shown != tray_pet_shown {
                            tray_pet_shown = shown;
                            tray.set_pet_visible(shown);
                        }
                    }
                });
            })
            .detach();
        });
    // `run` returns when the app quits. The server and the phone front keep running: only "Quit and stop the server" stops them.
    // The tool channel closes, and every command the server's agents started on this computer stops with the app.
    // A recording on this computer ends here: its last chunks are written and the next start of the app sends them.
    meeting_client::quit();
    ironpet_shell_core::device_tools::service::global().shutdown();
}

#[cfg(any(windows, target_os = "macos", target_os = "linux"))]
fn run_action(
    action: MenuAction,
    cx: &mut App,
    state: &gpui::Entity<AppState>,
    windows: &Rc<RefCell<Windows>>,
) {
    match action {
        // The same value the Settings switch shows. The loop then opens or closes the pet window and relabels the entry.
        MenuAction::TogglePet => state.update(cx, |state, cx| {
            let shown = !state.pet_shown;
            state.set_pet_shown(shown, cx);
        }),
        MenuAction::CopyVersion => copy_version(cx),
        MenuAction::CheckForUpdates => updates::check_now(),
        MenuAction::Quit => cx.quit(),
        MenuAction::QuitAndStop => server_boot::quit_and_stop(cx),
        window => {
            if let Some(target) = window.target() {
                open_target(cx, state, windows, target);
            }
        }
    }
}

/// The link the app was started with: `--pair <link>` or `IRONPET_PAIR_LINK`.
fn start_link_arg() -> Option<String> {
    let args: Vec<String> = std::env::args().collect();
    args.iter().position(|a| a == "--pair").and_then(|i| args.get(i + 1).cloned()).or_else(|| std::env::var("IRONPET_PAIR_LINK").ok())
}

/// Uses the link the app was started with, if any, and replaces a saved pairing with it once its server allows this app. This runs
/// before the bundled server starts. A refused link is reported on stderr and the saved pairing stays.
fn use_start_link_arg() -> StartLink {
    let Some(link) = start_link_arg().filter(|l| !l.trim().is_empty()) else {
        return StartLink::NoLink;
    };
    let Some(path) = PairingStore::default_path() else {
        return StartLink::Refused { reason: "Cannot find the folder for the pairing file.".into(), kept: None };
    };
    let store = PairingStore::system(path);
    // The old pairing holds the token of this computer's own server, if that is the server it names.
    let old = store.load().ok().flatten();
    let new_base = ironpet_shell_core::pairing::PairingLink::parse(link.trim()).map(|l| l.base_url).unwrap_or_default();
    let local = ironpet_shell_core::local_server::local();
    let result = server::use_start_link(
        &store,
        Some(&link),
        &server::this_device_name(),
        Duration::from_secs(1),
        || {
            eprintln!("ironpet: waiting for you to allow this device on the host");
            #[cfg(feature = "e2e-hooks")]
            e2e::set_phase("waiting for the host to allow this device");
        },
        || {
            ironpet_shell_core::device_tools::service::global().close();
            ironpet_shell_core::screen_history::service::global().close();
            // A switch to another computer asks this computer's server to quit and does not start it again.
            local.stop_for_switch(old.as_ref(), &new_base);
        },
    );
    if let StartLink::Refused { reason, .. } = &result {
        eprintln!("ironpet: {reason}");
        // A script has nothing to run on without the pairing it was given a link for.
        #[cfg(feature = "e2e-hooks")]
        if std::env::var_os("IRONPET_E2E_SCRIPT").is_some() {
            e2e::pairing_refused(reason);
        }
    }
    #[cfg(feature = "e2e-hooks")]
    e2e::set_phase("paired, starting the app");
    result
}

/// Puts the version text ("IronPet 0.1.15, build 42") on the clipboard.
fn copy_version(cx: &mut App) {
    cx.write_to_clipboard(gpui::ClipboardItem::new_string(ironpet_shell_core::bundled_server::copy_version_text()));
}

/// The pairing to start with, and the notes the Connect window shows. A saved pairing comes first, which includes one the start link
/// just saved. Only with none does the app pair with the link the bundled server gave on its first start, and a start link that was
/// refused with nothing saved blocks that, so the app does not quietly pair with the local server. With no pairing the app opens its
/// Connect window. With a pairing whose token its store cannot give, the window says so and offers Try again. That is not the same as
/// no pairing. The last value says why a start link did not work.
fn connect_or_pair(started_link: Option<String>, start_link: &StartLink) -> (Option<Pairing>, Option<String>, Option<String>) {
    let Some(path) = PairingStore::default_path() else {
        eprintln!("ironpet: cannot find the folder for the pairing file");
        return (None, None, None);
    };
    let store = PairingStore::system(path);
    let (link, link_note) = match start_link {
        StartLink::Refused { reason, kept: None } => (None, Some(reason.clone())),
        _ => (started_link, None),
    };
    match server::start(&store, link.as_deref(), &server::this_device_name(), Duration::from_secs(1), || {
        eprintln!("ironpet: waiting for you to allow this device on the host");
    }) {
        // A pairing saved before pairing ids existed gets its id now. The switch "Commands and files" is keyed to it.
        Start::Paired(p) if p.pairing_id.is_none() => (store.ensure_pairing_id().or(Some(p)), None, None),
        Start::Paired(p) => (Some(p), None, None),
        Start::NeedsLink { note } => {
            if let Some(note) = &note {
                eprintln!("ironpet: {note}");
            }
            (None, None, link_note.or(note))
        }
        Start::TokenUnavailable { message } => {
            eprintln!("ironpet: {message}");
            (None, Some(message), None)
        }
    }
}

#[cfg(any(windows, target_os = "macos"))]
mod tray {
    use super::*;
    use tray_icon::menu::{Menu, MenuEvent, MenuId, MenuItem, PredefinedMenuItem};
    use tray_icon::{Icon, TrayIcon, TrayIconBuilder};

    static CLICKS: std::sync::Mutex<Vec<MenuEvent>> = std::sync::Mutex::new(Vec::new());

    pub struct Tray {
        icon: TrayIcon,
        look: Option<(ironpet_shell_core::menu_bar::MenuBarState, u64)>,
        items: Vec<(MenuId, MenuAction)>,
        toggle: MenuItem,
        waiting: MenuItem,
        waiting_count: usize,
    }

    impl Tray {
        pub fn new(pet_visible: bool) -> Self {
            // A click is queued and the main loop is woken, so the loop does not look for clicks on a timer.
            MenuEvent::set_event_handler(Some(std::sync::Arc::new(|event: MenuEvent| {
                CLICKS.lock().unwrap_or_else(|e| e.into_inner()).push(event);
                crate::signal::ring();
            })));
            let menu = Menu::new();
            let mut items = Vec::new();
            let mut toggle = None;
            let mut waiting = None;
            for entry in tray_menu(pet_visible) {
                match entry {
                    MenuEntry::Item { action, label } => {
                        let item = MenuItem::new(label, true, None);
                        let _ = menu.append(&item);
                        items.push((item.id().clone(), action));
                        if action == MenuAction::TogglePet {
                            toggle = Some(item);
                        } else if action == MenuAction::Waiting {
                            waiting = Some(item);
                        }
                    }
                    MenuEntry::Info(text) => {
                        let _ = menu.append(&MenuItem::new(text, false, None));
                    }
                    MenuEntry::Separator => {
                        let _ = menu.append(&PredefinedMenuItem::separator());
                    }
                }
            }
            let icon = TrayIconBuilder::new()
                .with_menu(Box::new(menu))
                .with_tooltip("ironpet")
                .with_icon(icon_of(&crate::tray_look::image(None, &Default::default())))
                .build()
                .expect("cannot create the tray icon");
            #[cfg(target_os = "macos")]
            icon.set_icon_as_template(true);
            Self {
                icon,
                look: None,
                items,
                toggle: toggle.expect("the menu has a pet toggle"),
                waiting: waiting.expect("the menu has a waiting entry"),
                waiting_count: 0,
            }
        }

        pub fn poll(&mut self) -> Option<MenuAction> {
            let event = {
                let mut clicks = CLICKS.lock().unwrap_or_else(|e| e.into_inner());
                if clicks.is_empty() {
                    return None;
                }
                clicks.remove(0)
            };
            self.items
                .iter()
                .find(|(id, _)| *id == event.id)
                .map(|(_, action)| *action)
        }

        /// Shows how many things wait for the person in the entry that opens them.
        pub fn set_waiting(&mut self, count: usize) {
            if count != self.waiting_count {
                self.waiting_count = count;
                self.waiting.set_text(ironpet_shell_core::waiting::tray_label(count));
            }
        }

        /// Draws the pet in the tray as the Mac does: the icon, the count beside it (macOS) and the tooltip. Nothing changes while the
        /// state and the sprite are the same as the last call.
        pub fn set_look(&mut self, state: &ironpet_shell_core::menu_bar::MenuBarState, sheet: Option<&crate::backend::Sheet>) {
            let key = crate::tray_look::key(state, sheet);
            if self.look.as_ref() == Some(&key) {
                return;
            }
            let _ = self.icon.set_icon(Some(icon_of(&crate::tray_look::image(sheet, state))));
            #[cfg(target_os = "macos")]
            {
                self.icon.set_icon_as_template(true);
                let badge = state.badge_text();
                self.icon.set_title(if badge.is_empty() { None } else { Some(badge) });
            }
            let _ = self.icon.set_tooltip(Some(state.accessibility_label()));
            self.look = Some(key);
        }

        pub fn set_pet_visible(&mut self, visible: bool) {
            let label = tray_menu(visible).into_iter().find_map(|e| match e {
                MenuEntry::Item {
                    action: MenuAction::TogglePet,
                    label,
                } => Some(label),
                _ => None,
            });
            if let Some(label) = label {
                self.toggle.set_text(label);
            }
        }
    }

    fn icon_of(image: &ironpet_shell_core::menu_bar::TrayImage) -> Icon {
        Icon::from_rgba(image.rgba.clone(), image.size, image.size).expect("valid icon")
    }
}

#[cfg(target_os = "linux")]
mod tray {
    pub use crate::sni::Tray;
}

/// The desktop app's own settings, read again from the file the Settings screen writes.
fn poll_settings_of(state: &gpui::Entity<state::AppState>) -> ironpet_shell_core::desktop_settings::DesktopSettings {
    // `read` needs an app context, and the callers hold one only through the entity, so the file is read directly.
    let _ = state;
    SettingsStore::new(SettingsStore::default_path().unwrap_or_else(|| "desktop-settings.json".into())).load()
}

#[cfg(all(test, any(windows, target_os = "macos", target_os = "linux")))]
mod tests {
    use super::*;
    use crate::state::Setup;
    use gpui::TestAppContext;

    #[test]
    fn the_server_boots_exactly_when_the_first_start_question_is_not_asked() {
        let source = include_str!("main.rs");
        let code = &source[..source.find("#[cfg(all(test").expect("the test module")];
        assert_eq!(code.matches("server_boot::boot()").count(), 1, "one call of boot");
        assert!(code.contains("if ask_where { server_boot::Found::none() } else { server_boot::boot() }"));
    }

    #[gpui::test]
    fn hide_pet_in_the_tray_flips_the_value_the_settings_switch_reads_and_saves_it(cx: &mut TestAppContext) {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(SettingsStore::new(dir.path().join("s.json")));
        let (commands, _unused) = std::sync::mpsc::channel();
        let state = cx.new(|_| {
            let mut state = AppState::new(commands);
            state.setup = Some(Setup { client: Arc::new(Client::new("http://127.0.0.1:9", None)), settings: store.clone(), host_name: String::new() });
            state
        });
        let windows = Rc::new(RefCell::new(Windows::default()));
        assert!(state.read_with(cx, |s, _| s.pet_shown));

        cx.update(|cx| run_action(MenuAction::TogglePet, cx, &state, &windows));
        assert!(!state.read_with(cx, |s, _| s.pet_shown), "Hide pet turns the switch off");
        assert!(store.load().pet_hidden, "and saves it");

        cx.update(|cx| run_action(MenuAction::TogglePet, cx, &state, &windows));
        assert!(state.read_with(cx, |s, _| s.pet_shown), "Show pet turns it back on");
        assert!(!store.load().pet_hidden);
    }
}
