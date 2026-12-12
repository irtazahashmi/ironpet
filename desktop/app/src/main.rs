//! ironpet desktop shell. It shows a tray icon, the pet window and the chat window, and talks to the host only through the API in
//! `docs/protocol.md`. Run it once with `--pair <link>` (or `IRONPET_PAIR_LINK`); later starts use the stored pairing.

mod backend;
mod chat_view;
mod pet_view;
mod state;

use std::cell::RefCell;
use std::rc::Rc;
use std::time::Duration;

use gpui::{
    px, size, App, AppContext as _, Bounds, QuitMode, TitlebarOptions, WindowBackgroundAppearance, WindowBounds, WindowHandle,
    WindowKind, WindowOptions,
};
use ironpet_shell_core::menu::{tray_menu, MenuAction, MenuEntry};
use ironpet_shell_core::pairing::{self, Pairing, PairingLink, PairingStore, Reconnect};

use crate::chat_view::ChatView;
use crate::pet_view::{PetView, PET_HEIGHT, PET_WIDTH};
use crate::state::AppState;

fn main() {
    let Some(pairing) = connect_or_pair() else { std::process::exit(2) };
    let backend = backend::start(pairing);
    let commands_for_state = backend.commands.clone();
    let updates = backend.updates;

    gpui_platform::application().with_quit_mode(QuitMode::Explicit).run(move |cx: &mut App| {
        let state = cx.new(|_| AppState::new(commands_for_state));
        let windows = Rc::new(RefCell::new(Windows::default()));
        open_pet(cx, &state, &windows);

        #[cfg(any(windows, target_os = "macos"))]
        let mut tray = tray::Tray::new(true);

        let poll_state = state.clone();
        let poll_windows = windows.clone();
        cx.spawn(async move |cx| loop {
            cx.background_executor().timer(Duration::from_millis(40)).await;
            cx.update(|cx| {
                while let Ok(update) = updates.try_recv() {
                    poll_state.update(cx, |state, cx| state.apply(update, cx));
                }
                #[cfg(any(windows, target_os = "macos"))]
                while let Some(action) = tray.poll() {
                    run_action(action, cx, &poll_state, &poll_windows, &mut tray);
                }
                #[cfg(not(any(windows, target_os = "macos")))]
                let _ = &poll_windows;
            });
        })
        .detach();
    });
}

#[derive(Default)]
struct Windows {
    pet: Option<WindowHandle<PetView>>,
    chat: Option<WindowHandle<ChatView>>,
}

fn open_pet(cx: &mut App, state: &gpui::Entity<AppState>, windows: &Rc<RefCell<Windows>>) {
    let display = cx.primary_display().map(|d| d.bounds());
    let (width, height) = (px(PET_WIDTH), px(PET_HEIGHT));
    // The bottom-right corner of the screen, above the task bar.
    let origin = display
        .map(|b| gpui::point(b.right() - width - px(48.0), b.bottom() - height - px(96.0)))
        .unwrap_or_else(|| gpui::point(px(100.0), px(100.0)));
    let state = state.clone();
    let click_state = state.clone();
    let click_windows = windows.clone();
    let handle = cx.open_window(
        WindowOptions {
            window_bounds: Some(WindowBounds::Windowed(Bounds::new(origin, size(width, height)))),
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
        move |_, cx| {
            cx.new(|cx| {
                PetView::new(
                    state,
                    move |_, cx| open_chat(cx, &click_state, &click_windows),
                    cx,
                )
            })
        },
    );
    let windows = windows.clone();
    cx.spawn(async move |_| {
        if let Ok(handle) = handle.await {
            windows.borrow_mut().pet = Some(handle);
        }
    })
    .detach();
}

fn open_chat(cx: &mut App, state: &gpui::Entity<AppState>, windows: &Rc<RefCell<Windows>>) {
    if let Some(chat) = windows.borrow().chat {
        if chat.update(cx, |_, window, _| window.activate_window()).is_ok() {
            return;
        }
    }
    let bounds = Bounds::centered(None, size(px(440.0), px(600.0)), cx);
    let state = state.clone();
    let task = cx.open_window(
        WindowOptions {
            window_bounds: Some(WindowBounds::Windowed(bounds)),
            titlebar: Some(TitlebarOptions { title: Some("ironpet".into()), ..Default::default() }),
            app_id: Some("ai.ironpet.desktop".into()),
            ..Default::default()
        },
        move |window, cx| cx.new(|cx| ChatView::new(state, window, cx)),
    );
    let windows = windows.clone();
    cx.spawn(async move |_| {
        if let Ok(handle) = task.await {
            windows.borrow_mut().chat = Some(handle);
        }
    })
    .detach();
}

#[cfg(any(windows, target_os = "macos"))]
fn run_action(action: MenuAction, cx: &mut App, state: &gpui::Entity<AppState>, windows: &Rc<RefCell<Windows>>, tray: &mut tray::Tray) {
    match action {
        MenuAction::Chat => open_chat(cx, state, windows),
        MenuAction::TogglePet => {
            let pet = windows.borrow_mut().pet.take();
            match pet {
                Some(handle) => {
                    let _ = handle.update(cx, |_, window, _| window.remove_window());
                    tray.set_pet_visible(false);
                }
                None => {
                    open_pet(cx, state, windows);
                    tray.set_pet_visible(true);
                }
            }
        }
        MenuAction::Quit => cx.quit(),
    }
}

/// The stored pairing when it works, or a new pairing from `--pair <link>` / `IRONPET_PAIR_LINK`.
fn connect_or_pair() -> Option<Pairing> {
    let Some(path) = PairingStore::default_path() else {
        eprintln!("ironpet: cannot find the folder for the pairing file");
        return None;
    };
    let store = PairingStore::new(path);
    match pairing::reconnect(&store) {
        Reconnect::Connected(p) => return Some(p),
        // The host may still be starting. The windows show "cannot reach the host" until it answers.
        Reconnect::Unreachable(e) => {
            eprintln!("ironpet: {e}");
            return store.load();
        }
        Reconnect::NeedsPairing => {}
    }
    let args: Vec<String> = std::env::args().collect();
    let link = args
        .iter()
        .position(|a| a == "--pair")
        .and_then(|i| args.get(i + 1).cloned())
        .or_else(|| std::env::var("IRONPET_PAIR_LINK").ok());
    let Some(link) = link else {
        eprintln!("ironpet: not paired. Start it once with --pair <ironpet://pair?...> or set IRONPET_PAIR_LINK.");
        return None;
    };
    let link = match PairingLink::parse(&link) {
        Ok(link) => link,
        Err(e) => {
            eprintln!("ironpet: bad pairing link: {e:?}");
            return None;
        }
    };
    let name = std::env::var("COMPUTERNAME").or_else(|_| std::env::var("HOSTNAME")).unwrap_or_else(|_| "Desktop".to_string());
    match pairing::pair(&link, &name, &store, Duration::from_secs(1), || {
        eprintln!("ironpet: waiting for you to allow this device on the host");
    }) {
        Ok(p) => Some(p),
        Err(e) => {
            eprintln!("ironpet: {e}");
            None
        }
    }
}

#[cfg(any(windows, target_os = "macos"))]
mod tray {
    use super::*;
    use tray_icon::menu::{Menu, MenuEvent, MenuId, MenuItem, PredefinedMenuItem};
    use tray_icon::{Icon, TrayIcon, TrayIconBuilder};

    pub struct Tray {
        _icon: TrayIcon,
        items: Vec<(MenuId, MenuAction)>,
        toggle: MenuItem,
    }

    impl Tray {
        pub fn new(pet_visible: bool) -> Self {
            let menu = Menu::new();
            let mut items = Vec::new();
            let mut toggle = None;
            for entry in tray_menu(pet_visible) {
                match entry {
                    MenuEntry::Item { action, label } => {
                        let item = MenuItem::new(label, true, None);
                        let _ = menu.append(&item);
                        items.push((item.id().clone(), action));
                        if action == MenuAction::TogglePet {
                            toggle = Some(item);
                        }
                    }
                    MenuEntry::Separator => {
                        let _ = menu.append(&PredefinedMenuItem::separator());
                    }
                }
            }
            let icon = TrayIconBuilder::new()
                .with_menu(Box::new(menu))
                .with_tooltip("ironpet")
                .with_icon(icon())
                .build()
                .expect("cannot create the tray icon");
            Self { _icon: icon, items, toggle: toggle.expect("the menu has a pet toggle") }
        }

        pub fn poll(&mut self) -> Option<MenuAction> {
            let event = MenuEvent::receiver().try_recv().ok()?;
            self.items.iter().find(|(id, _)| *id == event.id).map(|(_, action)| *action)
        }

        pub fn set_pet_visible(&mut self, visible: bool) {
            let label = tray_menu(visible).into_iter().find_map(|e| match e {
                MenuEntry::Item { action: MenuAction::TogglePet, label } => Some(label),
                _ => None,
            });
            if let Some(label) = label {
                self.toggle.set_text(label);
            }
        }
    }

    /// A 32x32 filled circle in the app's blue. The pet's own sprite is on the host, and the tray icon must exist before it loads.
    fn icon() -> Icon {
        let size = 32u32;
        let mut rgba = Vec::with_capacity((size * size * 4) as usize);
        for y in 0..size {
            for x in 0..size {
                let (dx, dy) = (x as f32 - 15.5, y as f32 - 15.5);
                let inside = dx.hypot(dy) <= 14.0;
                rgba.extend(if inside { [0x7a, 0xa2, 0xf7, 0xff] } else { [0, 0, 0, 0] });
            }
        }
        Icon::from_rgba(rgba, size, size).expect("valid icon")
    }
}
