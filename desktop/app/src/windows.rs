//! Opening the pet and chat windows.

use std::cell::RefCell;
use std::rc::Rc;

use gpui::{
    px, size, App, AppContext as _, Bounds, TitlebarOptions, WindowBackgroundAppearance,
    WindowBounds, WindowHandle, WindowKind, WindowOptions,
};

use crate::chat_view::ChatView;
use crate::pet_view::{PetView, PET_HEIGHT, PET_WIDTH};
use crate::state::AppState;

#[derive(Default)]
pub struct Windows {
    pub pet: Option<WindowHandle<PetView>>,
    pub chat: Option<WindowHandle<ChatView>>,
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
    if let Some(chat) = windows.borrow().chat {
        if chat
            .update(cx, |_, window, _| window.activate_window())
            .is_ok()
        {
            return;
        }
    }
    let bounds = Bounds::centered(None, size(px(440.0), px(600.0)), cx);
    let state = state.clone();
    let task = cx.open_window(
        WindowOptions {
            window_bounds: Some(WindowBounds::Windowed(bounds)),
            titlebar: Some(TitlebarOptions {
                title: Some("ironpet".into()),
                ..Default::default()
            }),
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
}
