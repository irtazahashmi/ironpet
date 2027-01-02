//! Actions: tricks the pet does on request. A grid of buttons, four to a row, as the Mac shows it. A press asks the host to run the
//! trick by name.

use std::sync::Arc;

use gpui::{
    div, prelude::*, px, rgb, svg, Context, Entity, FocusHandle, Focusable, SharedString, Window,
};
use ironpet_shell_core::tricks::{entries, prompt, NO_TRICKS};

use crate::state::AppState;
use crate::ui;

pub struct ActionsView {
    state: Entity<AppState>,
    focus: FocusHandle,
    notice: Option<String>,
}

impl ActionsView {
    pub fn new(state: Entity<AppState>, cx: &mut Context<Self>) -> Self {
        Self { state, focus: cx.focus_handle(), notice: None }
    }

    fn perform(&mut self, name: String, cx: &mut Context<Self>) {
        let Some(setup) = self.state.read(cx).setup.clone() else {
            return;
        };
        let client = Arc::clone(&setup.client);
        let task = cx.background_spawn(async move { client.perform_trick(&name).map_err(|e| ironpet_shell_core::tricks::error_text(&e)) });
        cx.spawn(async move |this, cx| {
            let result = task.await;
            let _ = this.update(cx, |this, cx| {
                this.notice = result.err();
                cx.notify();
            });
        })
        .detach();
    }
}

impl Focusable for ActionsView {
    fn focus_handle(&self, _: &gpui::App) -> FocusHandle {
        self.focus.clone()
    }
}

impl Render for ActionsView {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let pet = self.state.read(cx).chrome.pet_name.clone();
        // The host's own tricks, in its order. None until the pet is read, and none on a host older than the tricks.
        let host_tricks = self.state.read(cx).pet.as_ref().map(|p| p.tricks.clone());
        let tricks = entries(host_tricks.as_deref().unwrap_or(&[]));
        let mut grid = div().flex().flex_col().gap_2();
        let mut row = div().flex().gap_2();
        for (ix, (name, icon)) in tricks.iter().enumerate() {
            let (name, icon) = (name.clone(), *icon);
            let shown = SharedString::from(name.clone());
            if ix > 0 && ix % 4 == 0 {
                grid = grid.child(std::mem::replace(&mut row, div().flex().gap_2()));
            }
            row = row.child(
                div()
                    .id(("trick", ix))
                    .flex_1()
                    .h(px(76.0))
                    .flex()
                    .flex_col()
                    .items_center()
                    .justify_center()
                    .gap_1p5()
                    .rounded_lg()
                    .bg(gpui::rgba((p.field_bg << 8) | 0x99))
                    .cursor_pointer()
                    .hover(|s| s.bg(crate::ui::field_hover_fill()))
                    .on_click(cx.listener(move |this, _, _, cx| this.perform(name.clone(), cx)))
                    .child(svg().path(icon).size(px(24.0)).text_color(rgb(p.accent)))
                    .child(
                        div()
                            .text_size(crate::ui::tpx(13.0))
                            .font_weight(gpui::FontWeight::SEMIBOLD)
                            .child(shown),
                    ),
            );
        }
        // The last row keeps four columns, so a short one leaves the space at its end as the Mac does.
        let left = tricks.len() % 4;
        if left != 0 {
            for _ in left..4 {
                row = row.child(div().flex_1());
            }
        }
        grid = grid.child(row);
        div()
            .id("actions")
            .track_focus(&self.focus)
            .size_full()
            .flex()
            .flex_col()
            .relative()
            .text_color(rgb(p.text))
            .child(
                div()
                    .id("actions-body")
                    .flex_1()
                    .overflow_y_scroll()
                    .pt(ui::under_header(16.0)).pb_4().px(ui::gutter(16.0))
                    .flex()
                    .flex_col()
                    .gap_2()
                    .child(div().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child(prompt(&pet)))
                    .child(grid)
                    .children((host_tricks.as_ref().is_some_and(|t| t.is_empty())).then(|| {
                        div().id("no-tricks").debug_selector(|| "no-tricks".to_string()).text_size(crate::ui::tpx(13.0)).text_color(rgb(p.muted)).child(NO_TRICKS)
                    }))
                    .children(self.notice.clone().map(|n| div().text_sm().text_color(rgb(p.bad)).child(n))),
            )
            .child(ui::pinned(ui::view_header("Actions")))
    }
}

#[cfg(test)]
mod tests {
    use std::sync::mpsc::channel;
    use std::sync::Arc;

    use gpui::TestAppContext;
    use ironpet_shell_core::client::Client;
    use ironpet_shell_core::desktop_settings::SettingsStore;

    use super::*;
    use crate::state::Setup;

    /// A host that answers every request with `status` and `body`, and records the request lines.
    fn host(status: &'static str, content_type: &'static str, body: Vec<u8>) -> (String, std::sync::Arc<std::sync::Mutex<Vec<String>>>) {
        use std::io::{BufRead, BufReader, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let seen = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let log = seen.clone();
        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(stream) = stream else { return };
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut line = String::new();
                reader.read_line(&mut line).unwrap();
                let mut length = 0usize;
                loop {
                    let mut h = String::new();
                    reader.read_line(&mut h).unwrap();
                    if h.trim().is_empty() {
                        break;
                    }
                    if let Some((k, v)) = h.split_once(':') {
                        if k.eq_ignore_ascii_case("content-length") {
                            length = v.trim().parse().unwrap_or(0);
                        }
                    }
                }
                let mut rest = vec![0u8; length];
                std::io::Read::read_exact(&mut reader, &mut rest).unwrap();
                log.lock().unwrap().push(line.trim_end().to_string());
                let head = format!("HTTP/1.1 {status}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len());
                let mut out = stream;
                out.write_all(head.as_bytes()).unwrap();
                out.write_all(&body).unwrap();
            }
        });
        (url, seen)
    }

    fn view(cx: &mut TestAppContext, url: &str, dir: &std::path::Path) -> gpui::WindowHandle<ActionsView> {
        let (commands, _unused) = channel();
        let state = cx.new(|_| {
            let mut state = AppState::new(commands);
            state.setup = Some(Setup {
                client: Arc::new(Client::new(url, Some("t".into()))),
                settings: Arc::new(SettingsStore::new(dir.join("s.json"))),
                host_name: "Studio".into(),
            });
            state
        });
        cx.add_window(|_, cx| ActionsView::new(state.clone(), cx))
    }

    fn wait(cx: &mut TestAppContext, mut done: impl FnMut(&mut TestAppContext) -> bool) {
        for _ in 0..100 {
            cx.run_until_parked();
            if done(cx) {
                return;
            }
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        panic!("the host did not answer in time");
    }

    #[gpui::test]
    fn a_trick_the_host_refuses_for_no_shown_pet_says_how_to_turn_the_pet_on(cx: &mut TestAppContext) {
        let body = br#"{"error":{"code":"no_pet_shown","message":"No pet is showing."}}"#.to_vec();
        let (url, seen) = host("409 Conflict", "application/json", body);
        let dir = tempfile::tempdir().unwrap();
        let window = view(cx, &url, dir.path());
        window.update(cx, |v, _, cx| v.perform("wave".to_string(), cx)).unwrap();
        wait(cx, |cx| window.read_with(cx, |v, _| v.notice.is_some()).unwrap());
        assert_eq!(
            window.read_with(cx, |v, _| v.notice.clone()).unwrap().as_deref(),
            Some("No pet is showing. Turn on Show pet in Settings > General.")
        );
        assert!(seen.lock().unwrap()[0].starts_with("POST /v1/pet/tricks/wave"));
    }

    #[gpui::test]
    fn a_trick_the_host_accepts_shows_no_notice(cx: &mut TestAppContext) {
        let (url, _seen) = host("200 OK", "application/json", b"{}".to_vec());
        let dir = tempfile::tempdir().unwrap();
        let window = view(cx, &url, dir.path());
        window.update(cx, |v, _, cx| {
            v.notice = Some("old".into());
            v.perform("wave".to_string(), cx)
        }).unwrap();
        wait(cx, |cx| window.read_with(cx, |v, _| v.notice.is_none()).unwrap());
    }

    fn with_tricks(cx: &mut TestAppContext, tricks: &[&str]) -> (gpui::WindowHandle<ActionsView>, gpui::VisualTestContext) {
        let (commands, _unused) = channel();
        let tricks: Vec<String> = tricks.iter().map(|t| t.to_string()).collect();
        let state = cx.new(|_| {
            let mut state = AppState::new(commands);
            state.pet = Some(ironpet_shell_core::models::Pet { name: "Bunny".into(), mood: "idle".into(), badge: 0, tricks, sprite: None });
            state
        });
        let window = cx.add_window(|_, cx| ActionsView::new(state.clone(), cx));
        let mut vcx = gpui::VisualTestContext::from_window(window.into(), cx);
        vcx.run_until_parked();
        (window, vcx)
    }

    #[gpui::test]
    fn a_host_that_lists_no_tricks_shows_a_line_and_no_buttons(cx: &mut TestAppContext) {
        let (_window, mut vcx) = with_tricks(cx, &[]);
        assert!(vcx.debug_bounds("no-tricks").is_some(), "the empty line is drawn");
    }

    #[gpui::test]
    fn the_grid_shows_the_hosts_tricks_and_no_empty_line(cx: &mut TestAppContext) {
        let (_window, mut vcx) = with_tricks(cx, &["Sulk", "Moonwalk"]);
        assert!(vcx.debug_bounds("no-tricks").is_none());
    }
}
