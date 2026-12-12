//! The Settings screen: the agent, the pet, the global hotkey and the host this app is paired with.

use gpui::{
    div, prelude::*, px, rgb, ClipboardItem, Context, Entity, FocusHandle, Focusable, KeyDownEvent,
    SharedString, Window,
};
use ironpet_shell_core::pairing::PairingStore;
use ironpet_shell_core::setup::SettingsModel;

use crate::state::AppState;
use crate::ui::{self, button, heading, muted, pill};

pub struct SettingsView {
    state: Entity<AppState>,
    model: SettingsModel,
    focus: FocusHandle,
    /// What is typed in the hotkey field.
    hotkey_draft: String,
}

impl SettingsView {
    pub fn new(state: Entity<AppState>, cx: &mut Context<Self>) -> Self {
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
        let (host, hotkey) = match &state.read(cx).setup {
            Some(setup) => (setup.host_name.clone(), setup.settings.load().hotkey),
            None => (String::new(), None),
        };
        let model = SettingsModel::new(host, hotkey.as_deref());
        let mut view = Self {
            hotkey_draft: model.hotkey().to_string(),
            state,
            model,
            focus: cx.focus_handle(),
        };
        view.run(cx, |model, client| model.load(client));
        view
    }

    /// A view with a model that was filled before, for previews.
    #[cfg(feature = "previews")]
    pub fn with_model(
        state: Entity<AppState>,
        model: SettingsModel,
        cx: &mut Context<Self>,
    ) -> Self {
        Self {
            hotkey_draft: model.hotkey().to_string(),
            state,
            model,
            focus: cx.focus_handle(),
        }
    }

    /// The host may have changed while another screen was open, so the lists are read again when Settings is shown.
    pub fn refresh(&mut self, cx: &mut Context<Self>) {
        self.run(cx, |model, client| model.load(client));
    }

    fn run(
        &mut self,
        cx: &mut Context<Self>,
        work: impl FnOnce(&mut SettingsModel, &ironpet_shell_core::client::Client) + Send + 'static,
    ) {
        let Some(setup) = self.state.read(cx).setup.clone() else {
            return;
        };
        let mut model = self.model.clone();
        let task = cx.background_spawn(async move {
            work(&mut model, &setup.client);
            model
        });
        cx.spawn(async move |this, cx| {
            let model = task.await;
            let _ = this.update(cx, |this, cx| {
                this.model = model;
                cx.notify();
            });
        })
        .detach();
    }

    fn unpair(&mut self, cx: &mut Context<Self>) {
        let path = PairingStore::default_path();
        let Some(setup) = self.state.read(cx).setup.clone() else {
            return;
        };
        let mut model = self.model.clone();
        let task = cx.background_spawn(async move {
            let done = path
                .map(|p| model.unpair(&*setup.client, &PairingStore::new(p)).is_ok())
                .unwrap_or(false);
            (model, done)
        });
        let state = self.state.clone();
        cx.spawn(async move |this, cx| {
            let (model, done) = task.await;
            let _ = this.update(cx, |this, cx| {
                this.model = model;
                cx.notify();
            });
            if done {
                state.update(cx, |state, cx| {
                    state.unpaired = true;
                    cx.notify();
                });
            }
        })
        .detach();
    }

    fn save_hotkey(&mut self, cx: &mut Context<Self>) {
        let Some(setup) = self.state.read(cx).setup.clone() else {
            return;
        };
        if self
            .model
            .set_hotkey(&self.hotkey_draft, &setup.settings)
            .is_ok()
        {
            let text = self.model.hotkey().to_string();
            self.state
                .update(cx, |state, _| state.pending_hotkey = Some(text));
        }
        cx.notify();
    }

    fn key_down(&mut self, event: &KeyDownEvent, _window: &mut Window, cx: &mut Context<Self>) {
        let key = &event.keystroke;
        let modifiers = key.modifiers;
        if (modifiers.control || modifiers.platform) && key.key == "v" {
            if let Some(text) = cx
                .read_from_clipboard()
                .and_then(|item: ClipboardItem| item.text())
            {
                self.hotkey_draft.push_str(&text.replace(['\r', '\n'], ""));
                cx.notify();
            }
            return;
        }
        match key.key.as_str() {
            "enter" => self.save_hotkey(cx),
            "backspace" => {
                self.hotkey_draft.pop();
                cx.notify();
            }
            _ => {
                if modifiers.control || modifiers.platform || modifiers.alt {
                    return;
                }
                if let Some(text) = &key.key_char {
                    if !text.chars().any(char::is_control) {
                        self.hotkey_draft.push_str(text);
                        cx.notify();
                    }
                }
            }
        }
    }
}

impl Focusable for SettingsView {
    fn focus_handle(&self, _cx: &gpui::App) -> FocusHandle {
        self.focus.clone()
    }
}

fn row(id: impl Into<gpui::ElementId>) -> gpui::Stateful<gpui::Div> {
    div()
        .id(id)
        .flex()
        .items_center()
        .gap_3()
        .px_3()
        .py_2()
        .rounded_md()
        .bg(rgb(ui::FIELD_BG))
        .cursor_pointer()
        .hover(|s| s.bg(rgb(0x343843)))
}

impl Render for SettingsView {
    fn render(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let model = &self.model;
        let mut agents = div().flex().flex_col().gap_1p5();
        if model.agents().is_empty() {
            agents = agents.child(muted("No supported agent CLI was found on this computer."));
        }
        for (ix, agent) in model.agents().iter().enumerate() {
            let id = agent.id.clone();
            agents = agents.child(
                row(("agent", ix))
                    .on_click(cx.listener(move |this, _, _, cx| {
                        let id = id.clone();
                        this.run(cx, move |model, client| model.choose_agent(client, &id));
                    }))
                    .child(div().flex_1().text_sm().child(agent.name.clone()))
                    .child(pill(
                        if agent.current {
                            "In use".to_string()
                        } else {
                            agent.state.label().to_string()
                        },
                        if agent.current { ui::GOOD } else { ui::MUTED },
                    )),
            );
        }
        let mut pets = div().flex().flex_col().gap_1p5();
        for (ix, pet) in model.pets().iter().enumerate() {
            let id = pet.id.clone();
            pets = pets.child(
                row(("pet", ix))
                    .on_click(cx.listener(move |this, _, _, cx| {
                        let id = id.clone();
                        this.run(cx, move |model, client| model.choose_pet(client, &id));
                    }))
                    .child(div().flex_1().text_sm().child(pet.name.clone()))
                    .when(pet.selected, |r| r.child(pill("In use", ui::GOOD))),
            );
        }

        let draft: SharedString = if self.hotkey_draft.is_empty() {
            "Ctrl+Alt+Space".into()
        } else {
            self.hotkey_draft.clone().into()
        };
        let message: SharedString = model
            .error()
            .or(model.notice())
            .unwrap_or_default()
            .to_string()
            .into();
        let message_colour = if model.error().is_some() {
            ui::BAD
        } else {
            ui::GOOD
        };
        let host: SharedString = if model.host().is_empty() {
            "this host".into()
        } else {
            model.host().to_string().into()
        };

        div()
            .id("settings")
            .track_focus(&self.focus)
            .on_key_down(cx.listener(Self::key_down))
            .size_full()
            .overflow_y_scroll()
            .bg(rgb(ui::CONTENT_BG))
            .text_color(rgb(ui::TEXT))
            .child(
                div()
                    .max_w(px(560.0))
                    .p_6()
                    .flex()
                    .flex_col()
                    .gap_5()
                    .child(
                        div()
                            .text_xl()
                            .font_weight(gpui::FontWeight::SEMIBOLD)
                            .child("Settings"),
                    )
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap_2()
                            .child(heading("Agent"))
                            .child(agents),
                    )
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap_2()
                            .child(heading("Pet"))
                            .child(pets),
                    )
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap_2()
                            .child(heading("Global hotkey"))
                            .child(muted(
                                "Opens the chat from any app. Type a combination and press Enter.",
                            ))
                            .child(
                                div()
                                    .px_3()
                                    .py_2()
                                    .rounded_md()
                                    .bg(rgb(ui::FIELD_BG))
                                    .text_sm()
                                    .text_color(rgb(if self.hotkey_draft.is_empty() {
                                        ui::MUTED
                                    } else {
                                        0xffffff
                                    }))
                                    .child(draft),
                            ),
                    )
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap_2()
                            .child(heading("Host"))
                            .child(div().text_sm().child(format!("Paired with {host}")))
                            .child(
                                div().child(
                                    button("unpair", "Unpair", ui::BAD)
                                        .on_click(cx.listener(|this, _, _, cx| this.unpair(cx))),
                                ),
                            ),
                    )
                    .child(
                        div()
                            .h(px(20.0))
                            .text_xs()
                            .text_color(rgb(message_colour))
                            .child(message),
                    ),
            )
    }
}

#[cfg(test)]
mod tests {
    use std::io::{BufRead, BufReader, Read, Write};
    use std::net::TcpListener;
    use std::sync::mpsc::channel;
    use std::sync::{Arc, Mutex};
    use std::thread;

    use gpui::TestAppContext;
    use ironpet_shell_core::client::Client;
    use ironpet_shell_core::desktop_settings::SettingsStore;

    use super::*;
    use crate::state::Setup;

    /// A host that answers the setup calls and records each request line.
    fn host() -> (String, Arc<Mutex<Vec<String>>>) {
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
                let answer = if line.starts_with("GET /v1/chat/current") {
                    r#"{"items":[],"agent":{"id":"cursor","name":"Cursor"},"options":{"agents":[{"id":"claude","name":"Claude Code"},{"id":"cursor","name":"Cursor"}]}}"#
                } else if line.starts_with("GET /v1/settings/pets") {
                    r#"{"pets":[{"id":"p1","name":"Ghost","built_in":true,"selected":true},{"id":"p2","name":"Mochi","built_in":true,"selected":false}]}"#
                } else {
                    "{}"
                };
                log.lock().unwrap().push(line);
                let reply = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{answer}",
                    answer.len()
                );
                let mut out = stream;
                out.write_all(reply.as_bytes()).unwrap();
            }
        });
        (url, seen)
    }

    #[gpui::test]
    fn settings_load_from_the_host_and_a_click_changes_the_agent(cx: &mut TestAppContext) {
        let (url, seen) = host();
        let dir = tempfile::tempdir().unwrap();
        let (commands, _unused) = channel();
        let state = cx.new(|_| {
            let mut state = AppState::new(commands);
            state.setup = Some(Setup {
                client: Arc::new(Client::new(&url, Some("t".into()))),
                settings: Arc::new(SettingsStore::new(dir.path().join("s.json"))),
                host_name: "Office PC".into(),
            });
            state
        });
        let window = cx.add_window(|_, cx| SettingsView::new(state.clone(), cx));
        // The background executor of a test runs real threads, so give the host time to answer.
        for _ in 0..50 {
            cx.run_until_parked();
            if window.read_with(cx, |v, _| v.model.pets().len()).unwrap() == 2 {
                break;
            }
            thread::sleep(std::time::Duration::from_millis(40));
        }
        let (agents, pets, host_name) = window
            .read_with(cx, |v, _| {
                (
                    v.model.agents().len(),
                    v.model.pets().len(),
                    v.model.host().to_string(),
                )
            })
            .unwrap();
        assert_eq!((agents, pets), (2, 2));
        assert_eq!(host_name, "Office PC");

        window
            .update(cx, |v, _, cx| {
                v.run(cx, |model, client| model.choose_agent(client, "claude"))
            })
            .unwrap();
        for _ in 0..50 {
            cx.run_until_parked();
            if seen
                .lock()
                .unwrap()
                .iter()
                .any(|l| l.starts_with("PATCH /v1/chat/options"))
            {
                break;
            }
            thread::sleep(std::time::Duration::from_millis(40));
        }
        assert!(seen
            .lock()
            .unwrap()
            .iter()
            .any(|l| l == "PATCH /v1/chat/options HTTP/1.1"));
    }

    #[gpui::test]
    fn a_typed_hotkey_is_saved_and_handed_to_the_app(cx: &mut TestAppContext) {
        let (url, _seen) = host();
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(SettingsStore::new(dir.path().join("s.json")));
        let (commands, _unused) = channel();
        let state = cx.new(|_| {
            let mut state = AppState::new(commands);
            state.setup = Some(Setup {
                client: Arc::new(Client::new(&url, Some("t".into()))),
                settings: store.clone(),
                host_name: "PC".into(),
            });
            state
        });
        let window = cx.add_window(|_, cx| SettingsView::new(state.clone(), cx));
        window
            .update(cx, |v, _, cx| {
                v.hotkey_draft = "Ctrl+Shift+J".into();
                v.save_hotkey(cx);
            })
            .unwrap();
        assert_eq!(store.load().hotkey.as_deref(), Some("Ctrl+Shift+J"));
        let pending = state.update(cx, |s, _| s.pending_hotkey.take());
        assert_eq!(pending.as_deref(), Some("Ctrl+Shift+J"));

        // Text that is not a hotkey is refused and nothing is handed on.
        window
            .update(cx, |v, _, cx| {
                v.hotkey_draft = "J".into();
                v.save_hotkey(cx);
            })
            .unwrap();
        assert!(state.update(cx, |s, _| s.pending_hotkey.take()).is_none());
        assert_eq!(store.load().hotkey.as_deref(), Some("Ctrl+Shift+J"));
    }
}
