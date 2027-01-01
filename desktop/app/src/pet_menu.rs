//! The menu of a right-click on the pet, as the Mac's `PetController.makeMenu()`. The items come from `ironpet_shell_core::pet_menu`.
//! The pet window is only as big as the pet, so the menu is its own transparent window next to the click, like the card of
//! `pet_bubble.rs`. One window draws the same menu on macOS, Windows and Linux, and the "Actions" submenu opens beside it. A click
//! outside, Esc, another app taking the focus or a second right-click on the pet closes it.

use std::cell::RefCell;
use std::rc::Rc;

use gpui::{
    div, prelude::*, px, rgb, size, App, Bounds, Context, Entity, FocusHandle, Focusable, IntoElement, Pixels, Point, Render,
    Window, WindowBackgroundAppearance, WindowBounds, WindowKind, WindowOptions,
};
use ironpet_shell_core::desktop_settings::DesktopSettings;
use ironpet_shell_core::hotkey::{display_text, KeyNames};
use ironpet_shell_core::menu::MenuAction;
use ironpet_shell_core::notify::Target;
use ironpet_shell_core::login_item::{LoginService, SystemLogin};
use ironpet_shell_core::pet_menu::{pet_menu, CaptureAction, HostFlags, PetMenuAction, PetMenuEntry, PetMenuFeatures};
use ironpet_shell_core::shortcuts::Shortcut;

use crate::state::AppState;
use crate::ui;
use crate::windows::{open_target, Windows};

const MENU_WIDTH: f32 = 330.0;
const SUBMENU_WIDTH: f32 = 190.0;
const ITEM_HEIGHT: f32 = 26.0;
const SEPARATOR_HEIGHT: f32 = 9.0;
const PAD: f32 = 5.0;
/// Room around the cards for the shadow.
const MARGIN: f32 = 6.0;

/// What the menu shows now: the pet's name, the shortcuts as this system writes them, and which features this app has.
pub fn features_of(state: &AppState) -> PetMenuFeatures {
    let settings = state.setup.as_ref().map(|s| s.settings.load()).unwrap_or_default();
    let keys = |shortcut: Shortcut| shortcut_text(shortcut, &settings);
    let name = state.pet.as_ref().map(|p| p.name.clone()).filter(|n| !n.is_empty()).unwrap_or_else(|| state.chrome.pet_name.clone());
    PetMenuFeatures {
        pet_name: name,
        chat_shortcut: keys(Shortcut::OpenChat),
        window_shortcut: keys(Shortcut::CaptureWindow),
        region_shortcut: keys(Shortcut::CaptureRegion),
        can_ask_about_screen: cfg!(target_os = "macos") && Shortcut::CaptureWindow.offered(),
        agents_tracked: state.chrome.nav_flags().1,
        meeting_recording: crate::meeting_panel::recording(),
        meetings_enabled: state.menu_host.meetings_on,
        // This app always has the Screen page, so the submenu follows the host's capture switch alone.
        capture: state.menu_host.capture(),
        earlier_requests: state.desktop_agent.earlier_requests(),
        share_mcp_sign_ins: state.menu_host.share_mcp_sign_ins,
        launch_at_login: login_enabled(),
        pet_shown: state.pet_shown,
        system_notifications_on: !state.system_notifications_off.load(std::sync::atomic::Ordering::Relaxed),
        version_label: ironpet_shell_core::bundled_server::version_label(),
        copy_version_shortcut: keys(Shortcut::CopyVersion),
        can_check_for_updates: crate::updates::can_check_now(),
    }
}

/// Whether ironpet starts at login on this computer. A test or a preview does not read the real entry.
fn login_enabled() -> bool {
    !cfg!(any(test, feature = "previews")) && SystemLogin.is_enabled()
}

/// A shortcut as the Settings page writes it, or none while it is off. The same function writes both.
fn shortcut_text(shortcut: Shortcut, settings: &DesktopSettings) -> Option<String> {
    let text = shortcut.text(settings);
    (!text.trim().is_empty()).then(|| display_text(&text, KeyNames::current()))
}

fn height_of(entries: &[PetMenuEntry]) -> f32 {
    2.0 * PAD
        + entries
            .iter()
            .map(|e| if matches!(e, PetMenuEntry::Separator) { SEPARATOR_HEIGHT } else { ITEM_HEIGHT })
            .sum::<f32>()
}

/// The window's height: the menu, or further down where the Actions submenu ends, which starts at the height of its own row.
fn window_height(entries: &[PetMenuEntry]) -> f32 {
    let mut top = PAD;
    let mut lowest = height_of(entries);
    for entry in entries {
        if let PetMenuEntry::Submenu { items, .. } = entry {
            lowest = lowest.max(top + height_of(items) - PAD);
        }
        top += if matches!(entry, PetMenuEntry::Separator) { SEPARATOR_HEIGHT } else { ITEM_HEIGHT };
    }
    lowest + 2.0 * MARGIN
}

/// Where the window goes: its top left corner at the click, moved left or up as far as the screen needs.
fn place(click: Point<Pixels>, display: Bounds<Pixels>, width: f32, height: f32) -> Bounds<Pixels> {
    let (w, h) = (px(width), px(height));
    let x = click.x.min(display.right() - w).max(display.left());
    let y = click.y.min(display.bottom() - h).max(display.top());
    Bounds::new(gpui::point(x, y), size(w, h))
}

pub struct PetMenuView {
    state: Entity<AppState>,
    windows: Rc<RefCell<Windows>>,
    entries: Vec<PetMenuEntry>,
    /// The entry of the submenu that is open, Actions, Screen capture or Integrations.
    sub_open: Option<usize>,
    focus: FocusHandle,
    was_active: bool,
}

impl Focusable for PetMenuView {
    fn focus_handle(&self, _: &App) -> FocusHandle {
        self.focus.clone()
    }
}

impl PetMenuView {
    fn close(&mut self, window: &mut Window) {
        self.windows.borrow_mut().pet_menu = None;
        window.remove_window();
    }

    fn pick(&mut self, action: PetMenuAction, window: &mut Window, cx: &mut Context<Self>) {
        let (state, windows) = (self.state.clone(), self.windows.clone());
        self.close(window);
        // The menu window closes first, so what the item opens is not under it.
        cx.defer(move |cx| run(action, cx, &state, &windows));
    }

    fn row(&self, ix: usize, entry: &PetMenuEntry, in_submenu: bool, cx: &mut Context<Self>) -> gpui::AnyElement {
        let p = ui::palette();
        match entry {
            PetMenuEntry::Separator => div().h(px(SEPARATOR_HEIGHT)).flex().items_center().child(div().w_full().h(px(1.0)).bg(ui::divider())).into_any_element(),
            PetMenuEntry::Info(text) => div()
                .h(px(ITEM_HEIGHT))
                .px_3()
                .flex()
                .items_center()
                .text_size(ui::tpx(12.0))
                .text_color(rgb(p.muted))
                .child(text.clone())
                .into_any_element(),
            PetMenuEntry::Submenu { label, .. } => {
                let selector = label.clone();
                let open = self.sub_open == Some(ix);
                div()
                    .id(("pet-menu-item", ix))
                    .debug_selector(move || format!("pet-menu-{selector}"))
                    .h(px(ITEM_HEIGHT))
                    .px_3()
                    .flex()
                    .items_center()
                    .justify_between()
                    .rounded(px(5.0))
                    .text_size(ui::tpx(12.0))
                    .text_color(rgb(p.text))
                    .when(open, |d| d.bg(ui::field_hover_fill()))
                    .hover(|d| d.bg(ui::field_hover_fill()))
                    .child(label.clone())
                    .child(gpui::svg().path("icons/chevron-right.svg").size(px(10.0)).text_color(rgb(p.muted)))
                    .on_hover(cx.listener(move |this, hovered: &bool, _, cx| {
                        if *hovered && this.sub_open != Some(ix) {
                            this.sub_open = Some(ix);
                            cx.notify();
                        }
                    }))
                    .on_click(cx.listener(move |this, _, _, cx| {
                        this.sub_open = Some(ix);
                        cx.notify();
                    }))
                    .into_any_element()
            }
            PetMenuEntry::Item { action, label, shortcut, checked } => {
                let action = action.clone();
                let selector = label.clone();
                div()
                    .id(("pet-menu-item", ix))
                    .debug_selector(move || format!("pet-menu-{selector}"))
                    .h(px(ITEM_HEIGHT))
                    .px_3()
                    .flex()
                    .items_center()
                    .justify_between()
                    .gap_3()
                    .rounded(px(5.0))
                    .text_size(ui::tpx(12.0))
                    .text_color(rgb(p.text))
                    .cursor_pointer()
                    .hover(|d| d.bg(ui::field_hover_fill()))
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap_1p5()
                            .child(div().w(px(10.0)).child(if *checked == Some(true) { "\u{2713}" } else { "" }))
                            .child(label.clone()),
                    )
                    .child(div().text_color(rgb(p.muted)).children(shortcut.clone()))
                    .on_hover(cx.listener(move |this, hovered: &bool, _, cx| {
                        // Another row of the menu closes the open submenu. A row of the submenu itself does not.
                        if *hovered && !in_submenu && this.sub_open.is_some() {
                            this.sub_open = None;
                            cx.notify();
                        }
                    }))
                    .on_click(cx.listener(move |this, _, window, cx| this.pick(action.clone(), window, cx)))
                    .into_any_element()
            }
        }
    }

    fn card(&self, rows: Vec<gpui::AnyElement>, width: f32) -> gpui::Div {
        div()
            .w(px(width))
            .p(px(PAD))
            .flex()
            .flex_col()
            .rounded(px(10.0))
            .bg(ui::popover_bg())
            .border_1()
            .border_color(ui::popover_edge())
            .shadow(ui::bubble_shadow())
            .children(rows)
    }
}

impl Render for PetMenuView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        ui::set_text_scale(1.0);
        // Another app taking the focus closes the menu, as it does a native one. A window that was never active has nothing to lose.
        let active = window.is_window_active();
        if self.was_active && !active {
            self.close(window);
        }
        self.was_active = self.was_active || active;
        let entries = self.entries.clone();
        let rows: Vec<_> = entries.iter().enumerate().map(|(ix, e)| self.row(ix, e, false, cx)).collect();
        // The open submenu hangs beside its own row.
        let mut sub_top = PAD;
        let mut sub_rows = None;
        for (ix, entry) in entries.iter().enumerate() {
            if let PetMenuEntry::Submenu { items, .. } = entry {
                if self.sub_open == Some(ix) {
                    let rows: Vec<_> = items.iter().enumerate().map(|(j, e)| self.row(100 + j, e, true, cx)).collect();
                    sub_rows = Some((sub_top, rows));
                }
            }
            sub_top += if matches!(entry, PetMenuEntry::Separator) { SEPARATOR_HEIGHT } else { ITEM_HEIGHT };
        }
        let mut root = div()
            .id("pet-menu")
            .track_focus(&self.focus)
            .size_full()
            .p(px(MARGIN))
            .flex()
            .items_start()
            .on_key_down(cx.listener(|this, event: &gpui::KeyDownEvent, window, _| {
                if event.keystroke.key == "escape" {
                    this.close(window);
                }
            }))
            .on_mouse_down_out(cx.listener(|this, _, window, _| this.close(window)))
            .child(self.card(rows, MENU_WIDTH));
        if let Some((offset, rows)) = sub_rows {
            root = root.child(div().mt(px(offset - PAD)).ml(px(2.0)).child(self.card(rows, SUBMENU_WIDTH)));
        }
        root
    }
}

/// Opens the menu at `click`, a point of the screen, or closes it when it is open. The Mac's menu does the same on a second right-click.
/// The host is asked first which switches are on and whether capture is paused, so the menu shows what is true now. A host that does not
/// answer leaves the last values.
pub fn toggle(cx: &mut App, state: &Entity<AppState>, windows: &Rc<RefCell<Windows>>, click: Point<Pixels>) {
    let open = windows.borrow_mut().pet_menu.take();
    if let Some(handle) = open {
        let _ = handle.update(cx, |_, window, _| window.remove_window());
        return;
    }
    if windows.borrow().pet_menu_opening {
        return;
    }
    let Some(setup) = state.read(cx).setup.clone() else {
        open_now(cx, state, windows, click);
        return;
    };
    windows.borrow_mut().pet_menu_opening = true;
    let last_paused = state.read(cx).menu_host.capture_paused;
    let (state, windows) = (state.clone(), windows.clone());
    cx.spawn(async move |cx| {
        let client = setup.client.clone();
        let flags = cx.background_spawn(async move { read_flags(&client, last_paused) }).await;
        cx.update(|cx| {
            windows.borrow_mut().pet_menu_opening = false;
            if let Some(flags) = flags {
                state.update(cx, |state, _| state.menu_host = flags);
            }
            open_now(cx, &state, &windows, click);
        });
    })
    .detach();
}

/// The switches the menu depends on, read from the host. None when the host's settings cannot be read.
fn read_flags(client: &ironpet_shell_core::client::Client, last_paused: bool) -> Option<HostFlags> {
    let settings = client.settings().ok()?;
    let mut flags = HostFlags::from_settings(&settings, last_paused);
    if flags.capture_on {
        flags.capture_paused = client.screen_status().map(|status| status.paused).unwrap_or(last_paused);
    }
    Some(flags)
}

fn open_now(cx: &mut App, state: &Entity<AppState>, windows: &Rc<RefCell<Windows>>, click: Point<Pixels>) {
    let Some(display) = cx.primary_display().map(|d| d.bounds()) else { return };
    let entries = pet_menu(&features_of(state.read(cx)));
    let height = window_height(&entries);
    let width = MENU_WIDTH + SUBMENU_WIDTH + 2.0 * MARGIN + 2.0;
    let (state, shared) = (state.clone(), windows.clone());
    let handle = cx.open_window(
        WindowOptions {
            window_bounds: Some(WindowBounds::Windowed(place(click, display, width, height))),
            titlebar: None,
            focus: true,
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
            let view = cx.new(|cx| PetMenuView { state, windows: shared, entries, sub_open: None, focus: cx.focus_handle(), was_active: false });
            let focus = view.read(cx).focus.clone();
            window.focus(&focus, cx);
            view
        },
    );
    let windows = windows.clone();
    cx.spawn(async move |_| {
        if let Ok(handle) = handle.await {
            windows.borrow_mut().pet_menu = Some(handle);
        }
    })
    .detach();
}

/// What a picked item can do. The live one acts on the app. A test uses one that only records the calls.
trait Sink {
    fn open(&mut self, target: Target);
    fn ask(&mut self, region: bool);
    fn trick(&mut self, name: &'static str);
    /// Stops the recording meeting, or starts one when none records.
    fn meeting(&mut self);
    /// Starts the recording of a meeting in the room.
    fn room_meeting(&mut self);
    fn capture(&mut self, action: CaptureAction);
    fn new_desktop_conversation(&mut self);
    fn toggle_share_mcp_sign_ins(&mut self);
    fn toggle_launch_at_login(&mut self);
    fn tray(&mut self, action: MenuAction);
    fn toggle_system_notifications(&mut self);
}

/// Sends the item to the one thing that does it.
fn dispatch(action: PetMenuAction, sink: &mut impl Sink) {
    match action {
        PetMenuAction::Open(target) => sink.open(target),
        PetMenuAction::Ask { region } => sink.ask(region),
        PetMenuAction::Trick(name) => sink.trick(name),
        PetMenuAction::Meeting => sink.meeting(),
        PetMenuAction::RoomMeeting => sink.room_meeting(),
        PetMenuAction::Capture(action) => sink.capture(action),
        PetMenuAction::NewDesktopConversation => sink.new_desktop_conversation(),
        PetMenuAction::ShareMcpSignIns => sink.toggle_share_mcp_sign_ins(),
        PetMenuAction::LaunchAtLogin => sink.toggle_launch_at_login(),
        PetMenuAction::Tray(action) => sink.tray(action),
        PetMenuAction::SystemNotifications => sink.toggle_system_notifications(),
    }
}

/// Turns "Launch at login" on or off, the call onboarding and Settings make.
fn flip_login(service: &dyn LoginService) -> Result<(), String> {
    service.set_enabled(!service.is_enabled())
}

struct Live<'a> {
    cx: &'a mut App,
    state: &'a Entity<AppState>,
    windows: &'a Rc<RefCell<Windows>>,
}

impl Live<'_> {
    /// Runs `work` against the host off the main thread, then hands its answer to `done` on the main thread.
    fn on_host<T: Send + 'static>(
        &mut self,
        work: impl FnOnce(&ironpet_shell_core::client::Client) -> T + Send + 'static,
        done: impl FnOnce(&mut App, &Entity<AppState>, &Rc<RefCell<Windows>>, T) + 'static,
    ) {
        let Some(setup) = self.state.read(self.cx).setup.clone() else { return };
        let (state, windows) = (self.state.clone(), self.windows.clone());
        self.cx
            .spawn(async move |cx| {
                let client = setup.client.clone();
                let answer = cx.background_spawn(async move { work(&client) }).await;
                cx.update(|cx| done(cx, &state, &windows, answer));
            })
            .detach();
    }

    /// Settings shows Meetings and presses Start, the press of the Start buttons there: consent, a refusal or the choose card follow.
    fn start_meeting(&mut self, app: Option<&'static str>) {
        self.state.update(self.cx, |state, _| state.pending_meeting_start = Some(app));
        open_target(self.cx, self.state, self.windows, Target::Meetings);
    }
}

impl Sink for Live<'_> {
    fn open(&mut self, target: Target) {
        open_target(self.cx, self.state, self.windows, target);
    }

    #[cfg(target_os = "macos")]
    fn ask(&mut self, region: bool) {
        crate::screen_ask::press(self.cx, self.state, self.windows, region);
    }

    #[cfg(not(target_os = "macos"))]
    fn ask(&mut self, _region: bool) {}

    /// The host plays it on the pet, through the call the Actions screen makes. Off the main thread, as the call waits for the host.
    fn trick(&mut self, name: &'static str) {
        if let Some(setup) = self.state.read(self.cx).setup.clone() {
            std::thread::spawn(move || {
                if let Err(e) = setup.client.perform_trick(name) {
                    eprintln!("ironpet: {name}: {}", ironpet_shell_core::tricks::error_text(&e));
                }
            });
        }
    }

    fn meeting(&mut self) {
        use ironpet_shell_core::meeting_page::{press_from_menu, MenuPress};
        self.on_host(
            |client| press_from_menu(client),
            |cx, state, windows, pressed| match pressed {
                MenuPress::Start => Live { cx, state, windows }.start_meeting(None),
                MenuPress::Failed(e) => eprintln!("ironpet: meeting transcript: {e}"),
                MenuPress::Stopped | MenuPress::Off => {}
            },
        );
    }

    fn room_meeting(&mut self) {
        self.start_meeting(Some(ironpet_shell_core::meeting_live::ROOM_APP));
    }

    fn capture(&mut self, action: CaptureAction) {
        match action {
            CaptureAction::ShowCaptures => self.open(Target::Screen),
            CaptureAction::ScreenSettings => self.open(Target::ScreenSettings),
            // The calls Settings, Screen makes. The status the host answers is what the menu shows next.
            CaptureAction::Pause(pause) => self.on_host(move |client| client.screen_pause(pause), remember_status),
            CaptureAction::Resume => self.on_host(|client| client.screen_resume(), remember_status),
        }
    }

    fn new_desktop_conversation(&mut self) {
        self.on_host(
            |client| client.desktop_agent_new_conversation(),
            |_, _, _, result| {
                if let Err(e) = result {
                    eprintln!("ironpet: new desktop conversation: {e}");
                }
            },
        );
    }

    fn toggle_share_mcp_sign_ins(&mut self) {
        let on = !self.state.read(self.cx).menu_host.share_mcp_sign_ins;
        self.on_host(
            move |client| client.patch_settings(&serde_json::json!({ "integrations": { "shareMCPSignIns": on } })),
            |cx, state, _, result| match result {
                Ok(settings) => state.update(cx, |state, _| {
                    state.menu_host = HostFlags::from_settings(&settings, state.menu_host.capture_paused);
                }),
                Err(e) => eprintln!("ironpet: share MCP sign-ins: {e}"),
            },
        );
    }

    fn toggle_launch_at_login(&mut self) {
        if let Err(e) = flip_login(&SystemLogin) {
            eprintln!("ironpet: launch at login: {e}");
        }
    }

    fn tray(&mut self, action: MenuAction) {
        crate::run_action(action, self.cx, self.state, self.windows);
    }

    fn toggle_system_notifications(&mut self) {
        self.state.update(self.cx, |state, cx| {
            let off = state.system_notifications_off.load(std::sync::atomic::Ordering::Relaxed);
            state.set_system_notifications(off, cx);
        });
    }
}

/// The status a pause or a resume answered becomes what the menu shows the next time it opens.
fn remember_status(
    cx: &mut App,
    state: &Entity<AppState>,
    _: &Rc<RefCell<Windows>>,
    result: Result<ironpet_shell_core::screen::Status, ironpet_shell_core::client::ClientError>,
) {
    match result {
        Ok(status) => state.update(cx, |state, _| state.menu_host.capture_paused = status.paused),
        Err(e) => eprintln!("ironpet: screen capture: {e}"),
    }
}

/// Does what the picked item says.
fn run(action: PetMenuAction, cx: &mut App, state: &Entity<AppState>, windows: &Rc<RefCell<Windows>>) {
    dispatch(action, &mut Live { cx, state, windows });
}

/// Previews only: the window size of the menu with its submenu open.
#[cfg(feature = "previews")]
pub fn preview_size(state: &Entity<AppState>, cx: &App) -> (f32, f32) {
    let entries = pet_menu(&features_of(state.read(cx)));
    (MENU_WIDTH + SUBMENU_WIDTH + 2.0 * MARGIN + 2.0, window_height(&entries))
}

/// Previews only: a host with meetings and screen capture on and a desktop agent that remembers two requests, so every item shows.
#[cfg(feature = "previews")]
pub fn preview_facts(state: &mut AppState) {
    state.menu_host = HostFlags { meetings_on: true, capture_on: true, capture_paused: false, share_mcp_sign_ins: false };
    state.desktop_agent.apply(serde_json::from_str(r#"{"mode":"idle","earlierRequests":2}"#).expect("a view"));
}

/// Previews only: the menu with the submenu whose label starts with `open` showing.
#[cfg(feature = "previews")]
pub fn preview(state: &Entity<AppState>, open: &str, cx: &mut App) -> Entity<PetMenuView> {
    let entries = pet_menu(&features_of(state.read(cx)));
    let windows = Rc::new(RefCell::new(Windows::default()));
    let state = state.clone();
    let sub_open = entries.iter().position(|e| matches!(e, PetMenuEntry::Submenu { label, .. } if label.starts_with(open)));
    cx.new(|cx| PetMenuView { state, windows, entries, sub_open, focus: cx.focus_handle(), was_active: false })
}

#[cfg(test)]
mod tests {
    use super::*;
    use ironpet_shell_core::screen::Pause;

    #[test]
    fn the_window_is_tall_enough_for_the_submenu_and_wide_enough_for_both_cards() {
        let entries = pet_menu(&PetMenuFeatures { pet_name: "Ghost".into(), can_ask_about_screen: true, agents_tracked: true, ..Default::default() });
        let submenu = entries.iter().find_map(|e| if let PetMenuEntry::Submenu { items, .. } = e { Some(items) } else { None }).unwrap();
        // Actions is the fifth row here, so its submenu ends below the last row of the menu.
        assert!(window_height(&entries) >= PAD + 4.0 * ITEM_HEIGHT + height_of(submenu) - PAD);
        assert!(window_height(&entries) >= height_of(&entries) + 2.0 * MARGIN);
    }

    /// Records what a pick asks for.
    #[derive(Default)]
    struct Calls(Vec<String>);

    impl Sink for Calls {
        fn open(&mut self, target: Target) {
            self.0.push(format!("open {target:?}"));
        }
        fn ask(&mut self, region: bool) {
            self.0.push(format!("ask region={region}"));
        }
        fn trick(&mut self, name: &'static str) {
            self.0.push(format!("trick {name}"));
        }
        fn meeting(&mut self) {
            self.0.push("meeting".into());
        }
        fn room_meeting(&mut self) {
            self.0.push("room meeting".into());
        }
        fn capture(&mut self, action: CaptureAction) {
            self.0.push(format!("capture {action:?}"));
        }
        fn new_desktop_conversation(&mut self) {
            self.0.push("new desktop conversation".into());
        }
        fn toggle_share_mcp_sign_ins(&mut self) {
            self.0.push("share mcp sign-ins".into());
        }
        fn toggle_launch_at_login(&mut self) {
            self.0.push("launch at login".into());
        }
        fn tray(&mut self, action: MenuAction) {
            self.0.push(format!("tray {action:?}"));
        }
        fn toggle_system_notifications(&mut self) {
            self.0.push("notifications".into());
        }
    }

    fn actions_of(entries: &[PetMenuEntry], out: &mut Vec<PetMenuAction>) {
        for entry in entries {
            match entry {
                PetMenuEntry::Item { action, .. } => out.push(action.clone()),
                PetMenuEntry::Submenu { items, .. } => actions_of(items, out),
                _ => {}
            }
        }
    }

    #[test]
    fn picking_a_trick_chat_or_quit_asks_for_exactly_that() {
        let entries = pet_menu(&PetMenuFeatures { pet_name: "Ghost".into(), can_ask_about_screen: true, agents_tracked: true, ..Default::default() });
        let mut actions = Vec::new();
        actions_of(&entries, &mut actions);
        let pick = |wanted: &PetMenuAction| {
            assert!(actions.contains(wanted), "the menu offers {wanted:?}");
            let mut calls = Calls::default();
            dispatch(wanted.clone(), &mut calls);
            calls.0
        };
        assert_eq!(pick(&PetMenuAction::Trick("Wave")), ["trick Wave"], "a trick goes to the host under its own name");
        assert_eq!(pick(&PetMenuAction::Open(Target::Chat)), ["open Chat"]);
        assert_eq!(pick(&PetMenuAction::Tray(MenuAction::Quit)), ["tray Quit"]);
        assert_eq!(pick(&PetMenuAction::Ask { region: true }), ["ask region=true"]);
        // Every trick the Actions screen has is in the submenu, so each one is a pick of its own.
        let tricks = actions.iter().filter(|a| matches!(a, PetMenuAction::Trick(_))).count();
        assert_eq!(tricks, ironpet_shell_core::tricks::TRICKS.len());
    }

    /// A menu with every optional item on.
    fn full_menu() -> Vec<PetMenuEntry> {
        pet_menu(&PetMenuFeatures {
            pet_name: "Ghost".into(),
            can_ask_about_screen: true,
            agents_tracked: true,
            meetings_enabled: true,
            capture: Some(false),
            earlier_requests: Some(2),
            ..Default::default()
        })
    }

    #[test]
    fn every_new_item_is_dispatched_to_its_own_call() {
        let mut actions = Vec::new();
        actions_of(&full_menu(), &mut actions);
        let mut paused = Vec::new();
        actions_of(&pet_menu(&PetMenuFeatures { capture: Some(true), ..Default::default() }), &mut paused);
        actions.extend(paused);
        let pick = |wanted: PetMenuAction| {
            assert!(actions.contains(&wanted), "the menu offers {wanted:?}");
            let mut calls = Calls::default();
            dispatch(wanted, &mut calls);
            calls.0
        };
        // S5: with no meeting recording the row still goes to the meeting call, which starts one (see `press_from_menu`).
        assert_eq!(pick(PetMenuAction::Meeting), ["meeting"]);
        assert_eq!(pick(PetMenuAction::RoomMeeting), ["room meeting"]);
        assert_eq!(pick(PetMenuAction::Capture(CaptureAction::Pause(Pause::Minutes(15)))), ["capture Pause(Minutes(15))"]);
        assert_eq!(pick(PetMenuAction::Capture(CaptureAction::Pause(Pause::Minutes(60)))), ["capture Pause(Minutes(60))"]);
        assert_eq!(pick(PetMenuAction::Capture(CaptureAction::Pause(Pause::UntilTomorrow))), ["capture Pause(UntilTomorrow)"]);
        assert_eq!(pick(PetMenuAction::Capture(CaptureAction::Resume)), ["capture Resume"]);
        assert_eq!(pick(PetMenuAction::Capture(CaptureAction::ShowCaptures)), ["capture ShowCaptures"]);
        assert_eq!(pick(PetMenuAction::Capture(CaptureAction::ScreenSettings)), ["capture ScreenSettings"]);
        assert_eq!(pick(PetMenuAction::NewDesktopConversation), ["new desktop conversation"]);
        assert_eq!(pick(PetMenuAction::ShareMcpSignIns), ["share mcp sign-ins"]);
        assert_eq!(pick(PetMenuAction::LaunchAtLogin), ["launch at login"]);
    }

    /// A login service that remembers what it was set to.
    struct FakeLogin(std::cell::Cell<bool>);

    impl LoginService for FakeLogin {
        fn is_enabled(&self) -> bool {
            self.0.get()
        }
        fn set_enabled(&self, on: bool) -> Result<(), String> {
            self.0.set(on);
            Ok(())
        }
    }

    #[test]
    fn launch_at_login_sets_the_opposite_of_what_is_on() {
        let login = FakeLogin(std::cell::Cell::new(false));
        flip_login(&login).unwrap();
        assert!(login.is_enabled(), "off becomes on");
        flip_login(&login).unwrap();
        assert!(!login.is_enabled(), "and on becomes off");
    }

    #[test]
    fn the_window_is_tall_enough_for_every_submenu_beside_its_own_row() {
        let entries = full_menu();
        let mut top = PAD;
        let mut submenus = 0;
        for entry in &entries {
            if let PetMenuEntry::Submenu { label, items } = entry {
                submenus += 1;
                assert!(window_height(&entries) >= top + height_of(items) - PAD + 2.0 * MARGIN, "{label} fits beside its row");
            }
            top += if matches!(entry, PetMenuEntry::Separator) { SEPARATOR_HEIGHT } else { ITEM_HEIGHT };
        }
        assert_eq!(submenus, 3, "Actions, Screen capture and Integrations");
    }

    #[test]
    fn the_window_stays_on_the_screen() {
        let display = Bounds::new(gpui::point(px(0.0), px(0.0)), size(px(1000.0), px(800.0)));
        let corner = place(gpui::point(px(990.0), px(790.0)), display, 466.0, 400.0);
        assert_eq!((corner.right(), corner.bottom()), (px(1000.0), px(800.0)));
        let inside = place(gpui::point(px(100.0), px(100.0)), display, 466.0, 400.0);
        assert_eq!(inside.origin, gpui::point(px(100.0), px(100.0)), "it opens at the click when it fits");
    }
}
