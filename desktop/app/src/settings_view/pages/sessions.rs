//! Settings, General: "Open sessions in" and "Watch sessions", as the Mac's General section has them. What the server offers and every
//! text is in `ironpet_shell_core::watch_sessions`.

use gpui::{div, prelude::*, px, Context, Div, SharedString};
use ironpet_shell_core::watch_sessions as sessions;

use super::{group, line, muted, text_line, Effect, SettingsView};
use crate::ui;

impl SettingsView {
    /// The server's name and whether it is on this computer. An unknown server counts as this computer.
    pub(in crate::settings_view) fn server_place(&self) -> (String, bool) {
        match self.server.status.as_ref() {
            Some(status) => (status.name.clone(), status.same_computer),
            None => (String::new(), true),
        }
    }

    /// The groups "Open sessions in" and "Watch sessions", or one line that says why there is no control.
    pub(super) fn sessions_groups(&self, cx: &mut Context<Self>) -> Vec<Div> {
        let (server, same) = self.server_place();
        let place = sessions::place(&server, same);
        let model = &self.pages.sessions;
        match model.state.as_ref() {
            None => Vec::new(),
            Some(Err(message)) => vec![group(None, vec![text_line(message.clone())], None)],
            Some(Ok(None)) => vec![group(None, vec![text_line(sessions::too_old_text(&place))], None)],
            Some(Ok(Some(settings))) => {
                let mut open_rows = Vec::new();
                let mut open_note = None;
                if settings.can_open {
                    let picker = self.select(
                        SharedString::from("select-open-in"),
                        &settings.open_in,
                        model.open_options(),
                        true,
                        cx,
                        |this, id, cx| this.set_open_in(id, cx),
                    );
                    open_rows.push(line("Open sessions in", None, picker));
                    open_note = Some(sessions::open_note(&server, same));
                } else {
                    open_rows.push(text_line(sessions::cannot_open_text(&place)));
                }
                let mut watch_rows = vec![line(
                    "Track coding agents",
                    Some("Off removes ironpet's hooks from every agent's config and hides the Agents section on every connected device."),
                    ui::switch("switch-track-agents", settings.track_agents, settings.can_watch)
                        .on_click(cx.listener(move |this, _, _, cx| this.set_tracking(!this.tracking(), cx))),
                )];
                if settings.can_watch {
                    for (ix, agent) in settings.agents.iter().enumerate() {
                        let id = agent.id.clone();
                        let on = agent.watched;
                        watch_rows.push(help_line(
                            format!("Watch {}", agent.name),
                            agent.help(),
                            ui::switch(("switch-watch-agent", ix), on, settings.track_agents)
                                .on_click(cx.listener(move |this, _, _, cx| this.set_watch(id.clone(), !on, cx))),
                        ));
                    }
                } else {
                    watch_rows.push(text_line(sessions::cannot_watch_text(&place)));
                }
                if let Some(error) = &model.error {
                    watch_rows.push(muted(error.clone()).py_2());
                }
                let note = sessions::footer(&server, same, &self.pet_name());
                vec![group(None, open_rows, open_note), group(Some("Watch sessions"), watch_rows, Some(note))]
            }
        }
    }

    fn tracking(&self) -> bool {
        self.pages.sessions.settings().map(|s| s.track_agents).unwrap_or(true)
    }

    fn set_open_in(&mut self, id: String, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.sessions.set_open_in(client, &id);
            Effect::None
        });
    }

    fn set_tracking(&mut self, on: bool, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.sessions.set_tracking(client, on);
            Effect::None
        });
    }

    fn set_watch(&mut self, agent: String, on: bool, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.sessions.set_watch(client, &agent, on);
            Effect::None
        });
    }

    /// The sidebar's Agents item follows the switch at once, not at the next read of the settings.
    pub(in crate::settings_view) fn sync_agents_item(&self, cx: &mut Context<Self>) {
        let Some(settings) = self.pages.sessions.settings() else { return };
        let on = settings.track_agents;
        self.state.update(cx, |state, cx| {
            if state.chrome.agents_on != on {
                state.chrome.agents_on = on;
                cx.notify();
            }
        });
    }
}

/// A row like `line`, with a help text that is not a constant.
fn help_line(label: String, help: String, control: impl IntoElement) -> Div {
    let title = div()
        .id(SharedString::from(format!("help-{label}")))
        .min_w(px(0.0))
        .overflow_hidden()
        .whitespace_nowrap()
        .text_ellipsis()
        .text_size(crate::ui::tpx(12.0))
        .tooltip(ui::tooltip(help))
        .child(label);
    div()
        .flex()
        .items_center()
        .gap_3()
        .py_2()
        .child(div().flex_1().min_w(px(0.0)).flex().child(title))
        .child(div().flex_none().child(control))
}

#[cfg(test)]
mod tests {
    use std::io::{BufRead, BufReader, Read, Write};
    use std::net::TcpListener;
    use std::sync::mpsc::channel;
    use std::sync::{Arc, Mutex};
    use std::thread;

    use gpui::{AppContext, TestAppContext};
    use ironpet_shell_core::client::Client;
    use ironpet_shell_core::desktop_settings::SettingsStore;
    use ironpet_shell_core::setup::SettingsTab;

    use crate::settings_view::SettingsView;
    use crate::state::{AppState, Setup};

    const SESSIONS: &str = r#"{"open_in":"dev.zed.Zed","can_open":true,"open_choices":[{"id":"dev.zed.Zed","name":"Zed"}],"track_agents":true,"can_watch":true,"agents":[{"id":"codex","name":"Codex","present":true,"watched":true,"note":"Trust the hooks.","config_file":"~/.codex/hooks.json"}]}"#;

    /// A host that answers `/v1/settings/sessions` with `answer` (status and body) and everything else with `{}`. It records each
    /// request as "line body".
    fn host(status: u16, answer: &'static str) -> (String, Arc<Mutex<Vec<String>>>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let seen = Arc::new(Mutex::new(Vec::new()));
        let log = seen.clone();
        thread::spawn(move || {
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
                let mut body = vec![0u8; length];
                reader.read_exact(&mut body).unwrap();
                let line = line.trim_end().to_string();
                let (code, text) = if line.contains("/v1/settings/sessions") { (status, answer) } else { (200, "{}") };
                log.lock().unwrap().push(format!("{line} {}", String::from_utf8_lossy(&body)));
                let reply = format!(
                    "HTTP/1.1 {code} X\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{text}",
                    text.len()
                );
                let mut out = stream;
                out.write_all(reply.as_bytes()).unwrap();
            }
        });
        (url, seen)
    }

    fn view(cx: &mut TestAppContext, url: &str) -> (gpui::WindowHandle<SettingsView>, tempfile::TempDir) {
        let dir = tempfile::tempdir().unwrap();
        let (commands, _unused) = channel();
        let url = url.to_string();
        let path = dir.path().join("s.json");
        let state = cx.new(move |_| {
            let mut state = AppState::new(commands);
            state.setup = Some(Setup {
                client: Arc::new(Client::new(&url, Some("t".into()))),
                settings: Arc::new(SettingsStore::new(path)),
                host_name: "Office Mac".into(),
            });
            state
        });
        let window = cx.add_window(|_, cx| SettingsView::new(state, cx));
        window.update(cx, |v, _, cx| v.open_tab(SettingsTab::General, cx)).unwrap();
        (window, dir)
    }

    fn wait_for(cx: &mut TestAppContext, mut done: impl FnMut(&mut TestAppContext) -> bool) {
        for _ in 0..75 {
            cx.run_until_parked();
            if done(cx) {
                return;
            }
            thread::sleep(std::time::Duration::from_millis(40));
        }
    }

    #[gpui::test]
    fn choosing_an_app_and_flipping_switches_send_their_bodies(cx: &mut TestAppContext) {
        let (url, seen) = host(200, SESSIONS);
        let (window, _dir) = view(cx, &url);
                wait_for(cx, |cx| window.read_with(cx, |v, _| v.pages.sessions.settings().is_some()).unwrap_or(false));
        window
            .update(cx, |v, _, cx| {
                v.set_open_in("auto".into(), cx);
                v.set_watch("codex".into(), false, cx);
                v.set_tracking(false, cx);
            })
            .unwrap();
        wait_for(cx, |_| seen.lock().unwrap().iter().filter(|l| l.starts_with("PUT /v1/settings/sessions")).count() == 3);
        let puts: Vec<String> = seen.lock().unwrap().iter().filter(|l| l.starts_with("PUT /v1/settings/sessions")).cloned().collect();
        assert_eq!(puts.len(), 3, "{puts:?}");
        assert!(puts[0].ends_with(r#"{"open_in":"auto"}"#), "{}", puts[0]);
        assert!(puts[1].ends_with(r#"{"watch":{"id":"codex","on":false}}"#), "{}", puts[1]);
        assert!(puts[2].ends_with(r#"{"track_agents":false}"#), "{}", puts[2]);
    }

    #[gpui::test]
    fn an_older_server_shows_one_line_and_no_control(cx: &mut TestAppContext) {
        let (url, seen) = host(404, r#"{"error":{"code":"not_found","message":"no such route"}}"#);
        let (window, _dir) = view(cx, &url);
        wait_for(cx, |cx| window.read_with(cx, |v, _| v.pages.sessions.too_old()).unwrap_or(false));
        assert!(window.read_with(cx, |v, _| v.pages.sessions.too_old()).unwrap());
        assert!(window.read_with(cx, |v, _| v.pages.sessions.settings().is_none()).unwrap());
        assert!(seen.lock().unwrap().iter().all(|l| !l.starts_with("PUT /v1/settings/sessions")));
    }
}
