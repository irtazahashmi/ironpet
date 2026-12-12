//! Opening the pet and chat windows.

use std::cell::RefCell;
use std::rc::Rc;

use gpui::{
    px, size, App, AppContext as _, Bounds, TitlebarOptions, WindowBackgroundAppearance,
    WindowBounds, WindowHandle, WindowKind, WindowOptions,
};

use ironpet_shell_core::notify::Target;

use crate::automations_view::AutomationsView;
use crate::chat_view::ChatView;
use crate::pet_view::{PetView, PET_HEIGHT, PET_WIDTH};
use crate::state::AppState;
use crate::tasks_view::TasksView;

#[derive(Default)]
pub struct Windows {
    pub pet: Option<WindowHandle<PetView>>,
    pub chat: Option<WindowHandle<ChatView>>,
    pub tasks: Option<WindowHandle<TasksView>>,
    pub automations: Option<WindowHandle<AutomationsView>>,
}

/// Opens a window, or raises and focuses it when it is already open. Used by the tray, the hotkey and notification clicks.
pub fn open_target(
    cx: &mut App,
    state: &gpui::Entity<AppState>,
    windows: &Rc<RefCell<Windows>>,
    target: Target,
) {
    match target {
        Target::Chat => open_chat(cx, state, windows),
        Target::Tasks => open_tasks(cx, state, windows),
        Target::Automations => open_automations(cx, state, windows),
    }
}

/// Raises a window that is open. False when there is none, or the person closed it.
fn raise<V: 'static>(cx: &mut App, handle: Option<WindowHandle<V>>) -> bool {
    handle.is_some_and(|h| {
        h.update(cx, |_, window, _| window.activate_window())
            .is_ok()
    })
}

fn window_options(title: &'static str, width: f32, height: f32, cx: &mut App) -> WindowOptions {
    WindowOptions {
        window_bounds: Some(WindowBounds::Windowed(Bounds::centered(
            None,
            size(px(width), px(height)),
            cx,
        ))),
        titlebar: Some(TitlebarOptions {
            title: Some(title.into()),
            ..Default::default()
        }),
        app_id: Some("ai.ironpet.desktop".into()),
        ..Default::default()
    }
}

pub fn open_tasks(cx: &mut App, state: &gpui::Entity<AppState>, windows: &Rc<RefCell<Windows>>) {
    let open = windows.borrow().tasks;
    if raise(cx, open) {
        return;
    }
    let state = state.clone();
    let options = window_options("ironpet tasks", 420.0, 520.0, cx);
    let task = cx.open_window(options, move |window, cx| {
        cx.new(|cx| TasksView::new(state, window, cx))
    });
    let windows = windows.clone();
    cx.spawn(async move |_| {
        if let Ok(handle) = task.await {
            windows.borrow_mut().tasks = Some(handle);
        }
    })
    .detach();
}

pub fn open_automations(
    cx: &mut App,
    state: &gpui::Entity<AppState>,
    windows: &Rc<RefCell<Windows>>,
) {
    let open = windows.borrow().automations;
    if raise(cx, open) {
        return;
    }
    let state = state.clone();
    let options = window_options("ironpet automations", 460.0, 520.0, cx);
    let task = cx.open_window(options, move |window, cx| {
        cx.new(|cx| AutomationsView::new(state, window, cx))
    });
    let windows = windows.clone();
    cx.spawn(async move |_| {
        if let Ok(handle) = task.await {
            windows.borrow_mut().automations = Some(handle);
        }
    })
    .detach();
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

pub fn open_chat(cx: &mut App, state: &gpui::Entity<AppState>, windows: &Rc<RefCell<Windows>>) {
    let open = windows.borrow().chat;
    if raise(cx, open) {
        return;
    }
    let state = state.clone();
    let options = window_options("ironpet", 440.0, 600.0, cx);
    let task = cx.open_window(options, move |window, cx| {
        cx.new(|cx| ChatView::new(state, window, cx))
    });
    let windows = windows.clone();
    cx.spawn(async move |_| {
        if let Ok(handle) = task.await {
            windows.borrow_mut().chat = Some(handle);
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
    fn clicking_the_pet_opens_the_chat_once(cx: &mut TestAppContext) {
        let (commands, _unused) = channel();
        let state = cx.new(|_| AppState::new(commands));
        let windows = Rc::new(RefCell::new(Windows::default()));

        cx.update(|cx| open_pet(cx, &state, &windows));
        cx.run_until_parked();
        let pet = windows.borrow().pet.expect("the pet window opened");
        assert!(windows.borrow().chat.is_none());

        let mut pet_cx = VisualTestContext::from_window(pet.into(), cx);
        pet_cx.run_until_parked();
        pet_cx.simulate_click(point(px(40.0), px(40.0)), Modifiers::none());
        pet_cx.run_until_parked();
        assert!(
            windows.borrow().chat.is_some(),
            "a click on the pet opens the chat window"
        );
        assert_eq!(cx.update(|cx| cx.windows().len()), 2);

        // A second click raises the open chat and does not open another.
        pet_cx.simulate_click(point(px(40.0), px(40.0)), Modifiers::none());
        pet_cx.run_until_parked();
        assert_eq!(cx.update(|cx| cx.windows().len()), 2);
    }

    #[gpui::test]
    fn each_target_opens_one_window_and_a_second_request_raises_it(cx: &mut TestAppContext) {
        let (commands, _unused) = channel();
        let state = cx.new(|_| AppState::new(commands));
        let windows = Rc::new(RefCell::new(Windows::default()));

        for (target, expected) in [
            (Target::Chat, 1),
            (Target::Tasks, 2),
            (Target::Automations, 3),
        ] {
            cx.update(|cx| open_target(cx, &state, &windows, target));
            cx.run_until_parked();
            assert_eq!(cx.update(|cx| cx.windows().len()), expected, "{target:?}");
            // The same request again, as a second hotkey press or a second click does.
            cx.update(|cx| open_target(cx, &state, &windows, target));
            cx.run_until_parked();
            assert_eq!(
                cx.update(|cx| cx.windows().len()),
                expected,
                "{target:?} again"
            );
        }
        let windows = windows.borrow();
        assert!(windows.chat.is_some() && windows.tasks.is_some() && windows.automations.is_some());
    }
}
