//! Opening the pet window and the main window.

use std::cell::RefCell;
use std::rc::Rc;

use gpui::{
    px, size, App, AppContext as _, Bounds, TitlebarOptions, WindowBackgroundAppearance,
    WindowBounds, WindowHandle, WindowKind, WindowOptions,
};
use ironpet_shell_core::nav::{Nav, PetChoice};
use ironpet_shell_core::notify::Target;

use crate::main_window::MainView;
use crate::pet_view::{PetView, PET_HEIGHT, PET_WIDTH};
use crate::state::AppState;

#[derive(Default)]
pub struct Windows {
    pub pet: Option<WindowHandle<PetView>>,
    pub main: Option<WindowHandle<MainView>>,
}

/// Opens the main window on the item the target names, or raises it and switches it when it is open. Used by the tray, the hotkey,
/// notification clicks and the pet.
pub fn open_target(
    cx: &mut App,
    state: &gpui::Entity<AppState>,
    windows: &Rc<RefCell<Windows>>,
    target: Target,
) {
    open_target_for(cx, state, windows, target, PetChoice::Keep);
}

/// Like `open_target`, and a notification's pet choice picks the chat that Chat shows.
pub fn open_target_for(
    cx: &mut App,
    state: &gpui::Entity<AppState>,
    windows: &Rc<RefCell<Windows>>,
    target: Target,
    pet: PetChoice,
) {
    let open = windows.borrow().main;
    if let Some(handle) = open {
        let shown = handle
            .update(cx, |view, window, cx| {
                view.open_for(target, &pet, window, cx);
                window.activate_window();
            })
            .is_ok();
        if shown {
            return;
        }
    }
    let state = state.clone();
    let options = main_window_options(cx);
    let task = cx.open_window(options, move |window, cx| {
        let nav = match state.read(cx).setup.clone() {
            Some(setup) => Nav::load(setup.settings),
            None => Nav::in_memory(false, false),
        };
        cx.new(|cx| {
            let mut view = MainView::new(state, nav, window, cx);
            view.open_for(target, &pet, window, cx);
            view
        })
    });
    let windows = windows.clone();
    cx.spawn(async move |_| {
        if let Ok(handle) = task.await {
            windows.borrow_mut().main = Some(handle);
        }
    })
    .detach();
}

fn main_window_options(cx: &mut App) -> WindowOptions {
    WindowOptions {
        window_bounds: Some(WindowBounds::Windowed(Bounds::centered(
            None,
            size(px(960.0), px(680.0)),
            cx,
        ))),
        titlebar: Some(TitlebarOptions {
            title: Some("ironpet".into()),
            ..Default::default()
        }),
        window_min_size: Some(size(px(560.0), px(400.0))),
        app_id: Some("ai.ironpet.desktop".into()),
        ..Default::default()
    }
}

pub fn open_pet(cx: &mut App, state: &gpui::Entity<AppState>, windows: &Rc<RefCell<Windows>>) {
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
            window_bounds: Some(WindowBounds::Windowed(Bounds::new(
                origin,
                size(width, height),
            ))),
            titlebar: None,
            focus: false,
            show: true,
            kind: WindowKind::PopUp,
            // The pet's own mouse handlers move the window. Without this, AppKit's titlebar region takes the clicks.
            app_owns_titlebar_drag: true,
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
                PetView::new(
                    state,
                    move |_, cx| open_target(cx, &click_state, &click_windows, Target::Chat),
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

#[cfg(test)]
mod tests {
    use std::sync::mpsc::channel;

    use gpui::{point, Modifiers, TestAppContext, VisualTestContext};

    use super::*;

    #[gpui::test]
    fn clicking_the_pet_opens_the_main_window_once(cx: &mut TestAppContext) {
        let (commands, _unused) = channel();
        let state = cx.new(|_| AppState::new(commands));
        let windows = Rc::new(RefCell::new(Windows::default()));

        cx.update(|cx| open_pet(cx, &state, &windows));
        cx.run_until_parked();
        let pet = windows.borrow().pet.expect("the pet window opened");
        assert!(windows.borrow().main.is_none());

        let mut pet_cx = VisualTestContext::from_window(pet.into(), cx);
        pet_cx.run_until_parked();
        pet_cx.simulate_click(point(px(40.0), px(40.0)), Modifiers::none());
        pet_cx.run_until_parked();
        assert!(
            windows.borrow().main.is_some(),
            "a click on the pet opens the main window"
        );
        assert_eq!(cx.update(|cx| cx.windows().len()), 2);

        // A second click raises the open window and does not open another.
        pet_cx.simulate_click(point(px(40.0), px(40.0)), Modifiers::none());
        pet_cx.run_until_parked();
        assert_eq!(cx.update(|cx| cx.windows().len()), 2);
    }

    #[gpui::test]
    fn every_target_uses_the_one_main_window_and_picks_its_item(cx: &mut TestAppContext) {
        use ironpet_shell_core::nav::NavItem;
        let (commands, _unused) = channel();
        let state = cx.new(|_| AppState::new(commands));
        let windows = Rc::new(RefCell::new(Windows::default()));

        for (target, item) in [
            (Target::Chat, NavItem::Chat),
            (Target::Tasks, NavItem::Tasks),
            (Target::Automations, NavItem::Automations),
            (Target::Notifications, NavItem::Notifications),
            (Target::Integrations, NavItem::Settings),
            (Target::Tasks, NavItem::Tasks),
        ] {
            cx.update(|cx| open_target(cx, &state, &windows, target));
            cx.run_until_parked();
            assert_eq!(cx.update(|cx| cx.windows().len()), 1, "{target:?}");
            let handle = windows.borrow().main.expect("the main window is open");
            let shown = cx.update(|cx| {
                handle
                    .read_with(cx, |view, _| view.nav().selected())
                    .unwrap()
            });
            assert_eq!(shown, item, "{target:?}");
        }
    }
}
