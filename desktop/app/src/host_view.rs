//! The host call the views share. A view that keeps the app state implements `HostView` and calls `on_host` to run a request
//! against the host's client off the UI thread.

use gpui::{AppContext as _, Context, Entity};
use ironpet_shell_core::client::Client;

use crate::state::AppState;

pub(crate) trait HostView: Sized + 'static {
    fn app_state(&self) -> &Entity<AppState>;

    /// Runs a call against the host off the UI thread. A view without a host does nothing.
    fn on_host<T: Send + 'static>(
        &mut self,
        cx: &mut Context<Self>,
        work: impl FnOnce(&Client) -> T + Send + 'static,
        done: impl FnOnce(&mut Self, T, &mut Context<Self>) + 'static,
    ) {
        let Some(setup) = self.app_state().read(cx).setup.clone() else {
            return;
        };
        let task = cx.background_spawn(async move { work(&setup.client) });
        cx.spawn(async move |this, cx| {
            let value = task.await;
            let _ = this.update(cx, |this, cx| {
                done(this, value, cx);
                cx.notify();
            });
        })
        .detach();
    }
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;
    use std::rc::Rc;
    use std::sync::mpsc::channel;

    use gpui::{div, prelude::*, Context, Entity, TestAppContext, Window};

    use super::HostView;
    use crate::state::AppState;

    struct Probe {
        state: Entity<AppState>,
    }

    impl HostView for Probe {
        fn app_state(&self) -> &Entity<AppState> {
            &self.state
        }
    }

    impl Render for Probe {
        fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
            div()
        }
    }

    #[gpui::test]
    fn a_view_without_a_host_runs_neither_the_work_nor_the_done_callback(cx: &mut TestAppContext) {
        let (tx, _rx) = channel();
        let state = cx.new(|_| AppState::new(tx));
        assert!(cx.read(|cx| state.read(cx).setup.is_none()));
        let (view, vcx) = cx.add_window_view(|_, _| Probe { state: state.clone() });
        let worked = Arc::new(AtomicBool::new(false));
        let done = Rc::new(Cell::new(false));
        view.update(vcx, |this, cx| {
            let worked = worked.clone();
            let done = done.clone();
            this.on_host(
                cx,
                move |_| worked.store(true, Ordering::SeqCst),
                move |_, _, _| done.set(true),
            );
        });
        vcx.run_until_parked();
        assert!(!worked.load(Ordering::SeqCst));
        assert!(!done.get());
    }

    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::Arc;
}
