//! The Settings screen: the agent, the pet, the global hotkey, the host this app is paired with, and the tabs the Mac has (Memory, Inbox,
//! Prompts, Writing style, Connections, Voice, Meetings, Usage and Screen), which read and change the host's settings.

mod pages;

use std::collections::{HashMap, VecDeque};

use gpui::{
    div, prelude::*, px, rgb, Context, Entity, FocusHandle, Focusable, SharedString, Window,
};
use ironpet_shell_core::client::Client;
use ironpet_shell_core::data_actions::{ExportFile, Pending};
use ironpet_shell_core::pages::PagesModel;
use ironpet_shell_core::pairing::PairingStore;
use ironpet_shell_core::setup::{SettingsModel, SettingsTab};
use ironpet_shell_core::theme::ThemeChoice;

use crate::state::AppState;
use crate::text_input::{InputEvent, TextInput};
use crate::ui::{self, button, heading, muted, pill};

/// A text field that shows a value the host holds. It takes the value again only when the host's value changed, so what the person is
/// typing stays until the host answers.
struct Synced {
    input: Entity<TextInput>,
    last: String,
}

impl Synced {
    fn new(input: Entity<TextInput>) -> Self {
        Self {
            input,
            last: String::new(),
        }
    }

    /// Shows `value` when it is new, or always with `force`, which puts back the old value after the host refused a change.
    fn sync(&mut self, value: &str, force: bool, cx: &mut gpui::App) {
        if force || self.last != value {
            self.last = value.to_string();
            self.input.update(cx, |input, cx| input.set_text(value, cx));
        }
    }
}

/// What a finished call of a page asks the screen to do.
enum Effect {
    None,
    /// Open this address in the system browser.
    Open(String),
    /// Empty a field that was sent (a key is never kept in the screen).
    Clear(Field),
    /// Ask for a folder and save the memory export's files in it.
    Export(Vec<ExportFile>),
}

#[derive(Clone, Copy)]
enum Field {
    RuleText,
    VoiceKey,
    ComposioKey,
    ExcludeApp,
}

/// Where a new writing rule applies.
#[derive(Clone, PartialEq, Eq)]
enum AddScope {
    All,
    /// An app or website that has a rule, by scope.
    Existing(String),
    /// A website typed in.
    Website,
}

type PageWork = Box<dyn FnOnce(&mut PagesModel, &Client) -> Effect + Send>;

pub struct SettingsView {
    state: Entity<AppState>,
    model: SettingsModel,
    /// The hotkey field.
    hotkey: Entity<TextInput>,
    tab: SettingsTab,
    /// The models of the tabs that read the host's settings, and the calls waiting to change them. One runs at a time, so a call
    /// always starts from the answer of the one before.
    pages: PagesModel,
    queue: VecDeque<PageWork>,
    busy: bool,
    inputs: PageInputs,
    add_scope: AddScope,
    /// The rule whose Delete was pressed once.
    confirm_delete: Option<String>,
    scroll: gpui::ScrollHandle,
    /// The destructive data button whose question is open (Forget Everything, Delete all captures, Delete the journal).
    confirm: Pending,
    /// A problem of the screen itself, such as a website that is not one.
    local_error: Option<String>,
    /// The time the Devices tab counts "last seen" from. Previews fix it.
    now: Option<i64>,
}

/// The text fields of the new tabs.
struct PageInputs {
    prompt: Entity<TextInput>,
    prompt_shown: Option<(String, String)>,
    rule_text: Entity<TextInput>,
    rule_site: Entity<TextInput>,
    rules: HashMap<String, Synced>,
    voice_url: Synced,
    voice_model: Synced,
    voice_key: Entity<TextInput>,
    reflect_model: Synced,
    summary_model: Synced,
    exclude_app: Entity<TextInput>,
    composio_key: Entity<TextInput>,
}

impl SettingsView {
    pub fn new(state: Entity<AppState>, cx: &mut Context<Self>) -> Self {
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
        let (host, hotkey) = match &state.read(cx).setup {
            Some(setup) => (setup.host_name.clone(), setup.settings.load().hotkey),
            None => (String::new(), None),
        };
        let model = SettingsModel::new(host, hotkey.as_deref());
        let hotkey_input = Self::hotkey_input(model.hotkey(), cx);
        let mut view = Self {
            hotkey: hotkey_input,
            state,
            model,
            tab: SettingsTab::default(),
            pages: PagesModel::new(),
            queue: VecDeque::new(),
            busy: false,
            inputs: Self::page_inputs(cx),
            add_scope: AddScope::All,
            confirm_delete: None,
            confirm: Pending::default(),
            scroll: gpui::ScrollHandle::new(),
            local_error: None,
            now: None,
        };
        view.run(cx, |model, client| model.load(client));
        view.load_tab(cx);
        view
    }

    /// A view with a model that was filled before, for previews.
    #[cfg(feature = "previews")]
    pub fn with_model(
        state: Entity<AppState>,
        model: SettingsModel,
        pages: PagesModel,
        cx: &mut Context<Self>,
    ) -> Self {
        let hotkey = Self::hotkey_input(model.hotkey(), cx);
        let mut view = Self {
            hotkey,
            state,
            model,
            tab: SettingsTab::default(),
            pages,
            queue: VecDeque::new(),
            busy: false,
            inputs: Self::page_inputs(cx),
            add_scope: AddScope::All,
            confirm_delete: None,
            confirm: Pending::default(),
            scroll: gpui::ScrollHandle::new(),
            local_error: None,
            now: None,
        };
        view.sync_inputs(cx);
        view
    }

    /// Fixes the clock of the Devices tab, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_now(&mut self, now: i64) {
        self.now = Some(now);
    }

    /// Opens a tab, for previews.
    #[cfg(feature = "previews")]
    pub fn show_tab(&mut self, tab: SettingsTab) {
        self.tab = tab;
    }

    /// Scrolls the page down, for previews of a part below the first screen.
    #[cfg(feature = "previews")]
    pub fn preview_scroll(&mut self, pixels: f32) {
        self.scroll.set_offset(gpui::point(px(0.0), px(-pixels)));
    }

    /// Opens the question of a destructive button, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_confirm(&mut self, action: ironpet_shell_core::data_actions::Action) {
        self.confirm.press(action);
    }

    /// The hotkey field, filled with the saved combination. Enter saves it.
    fn hotkey_input(saved: &str, cx: &mut Context<Self>) -> Entity<TextInput> {
        let input = cx.new(|cx| {
            let mut input = TextInput::new("Ctrl+Alt+Space", cx);
            input.set_text(saved, cx);
            input
        });
        cx.subscribe(&input, |this, _, event: &InputEvent, cx| match event {
            InputEvent::Submit => this.save_hotkey(cx),
        })
        .detach();
        input
    }

    /// The host may have changed while another screen was open, so the lists are read again when Settings is shown.
    pub fn refresh(&mut self, cx: &mut Context<Self>) {
        self.run(cx, |model, client| model.load(client));
        self.load_tab(cx);
    }

    /// Shows the Memory tab, for the Memory list's empty state.
    pub fn open_memory_tab(&mut self, cx: &mut Context<Self>) {
        self.open_tab(SettingsTab::Memory, cx);
    }

    /// Opens a tab and reads what it shows from the host.
    fn open_tab(&mut self, tab: SettingsTab, cx: &mut Context<Self>) {
        self.tab = tab;
        self.local_error = None;
        self.confirm_delete = None;
        self.confirm.cancel();
        self.load_tab(cx);
        cx.notify();
    }

    fn load_tab(&mut self, cx: &mut Context<Self>) {
        let tab = self.tab;
        self.run_pages(cx, move |pages, client| {
            pages.load_tab(tab, client);
            Effect::None
        });
    }

    /// Queues a call that changes the pages' models. The next one starts when the last has answered.
    fn run_pages(
        &mut self,
        cx: &mut Context<Self>,
        work: impl FnOnce(&mut PagesModel, &Client) -> Effect + Send + 'static,
    ) {
        self.queue.push_back(Box::new(work));
        self.pump(cx);
    }

    fn pump(&mut self, cx: &mut Context<Self>) {
        if self.busy {
            return;
        }
        let Some(work) = self.queue.pop_front() else {
            return;
        };
        let Some(setup) = self.state.read(cx).setup.clone() else {
            self.queue.clear();
            return;
        };
        self.busy = true;
        let mut pages = self.pages.clone();
        let task = cx.background_spawn(async move {
            let effect = work(&mut pages, &setup.client);
            (pages, effect)
        });
        cx.spawn(async move |this, cx| {
            let (pages, effect) = task.await;
            let _ = this.update(cx, |this, cx| {
                this.pages = pages;
                this.busy = false;
                this.sync_inputs(cx);
                match effect {
                    Effect::None => {}
                    Effect::Open(url) => crate::tasks_view::open_in_browser(&url),
                    Effect::Clear(field) => this.clear_field(field, cx),
                    Effect::Export(files) => this.choose_export_folder(files, cx),
                }
                cx.notify();
                this.pump(cx);
            });
        })
        .detach();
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

    /// Saves the appearance and redraws every window in it.
    fn set_theme(&mut self, theme: ThemeChoice, cx: &mut Context<Self>) {
        let setup = self.state.read(cx).setup.clone();
        if let Some(setup) = setup {
            setup.settings.update(|s| s.theme = theme);
        }
        self.state.update(cx, |state, cx| {
            state.theme = theme;
            cx.notify();
        });
    }

    fn save_hotkey(&mut self, cx: &mut Context<Self>) {
        let Some(setup) = self.state.read(cx).setup.clone() else {
            return;
        };
        let draft = self.hotkey.read(cx).text().to_string();
        if self.model.set_hotkey(&draft, &setup.settings).is_ok() {
            let text = self.model.hotkey().to_string();
            self.state
                .update(cx, |state, _| state.pending_hotkey = Some(text));
        }
        cx.notify();
    }
}

impl Focusable for SettingsView {
    fn focus_handle(&self, cx: &gpui::App) -> FocusHandle {
        self.hotkey.read(cx).focus_handle(cx)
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
        .bg(rgb(ui::palette().field_bg))
        .cursor_pointer()
        .hover(|s| s.bg(rgb(ui::palette().field_hover)))
}

impl Render for SettingsView {
    fn render(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let model = &self.model;
        let chosen = self.state.read(cx).theme;
        let mut appearance = div().flex().gap_2();
        for choice in ThemeChoice::ALL {
            let colour = if choice == chosen {
                ui::palette().accent
            } else {
                ui::palette().text
            };
            appearance = appearance.child(
                button(("theme", choice as usize), choice.label(), colour)
                    .on_click(cx.listener(move |this, _, _, cx| this.set_theme(choice, cx))),
            );
        }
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
                        if agent.current { ui::palette().good } else { ui::palette().muted },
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
                    .when(pet.selected, |r| r.child(pill("In use", ui::palette().good))),
            );
        }

        let message: SharedString = model
            .error()
            .or(model.notice())
            .unwrap_or_default()
            .to_string()
            .into();
        let message_colour = if model.error().is_some() {
            ui::palette().bad
        } else {
            ui::palette().good
        };
        let host: SharedString = if model.host().is_empty() {
            "this host".into()
        } else {
            model.host().to_string().into()
        };

        let section = |title: &'static str, note: Option<&'static str>, body: gpui::Div| {
            div()
                .flex()
                .flex_col()
                .gap_2()
                .child(heading(title))
                .children(note.map(muted))
                .child(body)
        };
        let mut tabs = div().flex().flex_wrap().gap_1();
        for tab in SettingsTab::ALL {
            let colour = if tab == self.tab { ui::palette().accent } else { ui::palette().text };
            tabs = tabs.child(
                button(("settings-tab", tab as usize), tab.label(), colour)
                    .on_click(cx.listener(move |this, _, _, cx| this.open_tab(tab, cx))),
            );
        }
        let hotkey_field = div()
            .px_3()
            .py_2()
            .rounded_md()
            .bg(rgb(ui::palette().field_bg))
            .text_sm()
            .text_color(rgb(ui::palette().text))
            .child(self.hotkey.clone());
        let unpair = div()
            .flex()
            .flex_col()
            .gap_2()
            .child(div().text_sm().child(format!("Paired with {host}")))
            .child(div().child(
                button("unpair", "Unpair", ui::palette().bad)
                    .on_click(cx.listener(|this, _, _, cx| this.unpair(cx))),
            ));
        let sections: Vec<gpui::Div> = match self.tab {
            SettingsTab::General => vec![
                section("Appearance", Some("System follows the operating system."), appearance),
                section(
                    "Global hotkey",
                    Some("Opens the chat from any app. Type a combination and press Enter."),
                    hotkey_field,
                ),
                section("Pet", None, pets),
            ],
            SettingsTab::Agent => vec![section("Agent", None, agents)],
            SettingsTab::Devices => {
                let mut sections = self.devices_page(cx);
                sections.push(section("Host", None, unpair));
                sections
            }
            tab => self.page_sections(tab, cx),
        };
        let page_error: Option<SharedString> = self.page_error().map(Into::into);

        div()
            .id("settings")
            .size_full()
            .overflow_y_scroll()
            .track_scroll(&self.scroll)
            .text_color(rgb(ui::palette().text))
            .child(
                div()
                    .max_w(px(640.0))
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
                    .child(tabs)
                    .children(page_error.map(|e| {
                        div().text_sm().text_color(rgb(ui::palette().bad)).child(e)
                    }))
                    .children(sections)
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
                v.hotkey.update(cx, |i, cx| i.set_text("Ctrl+Shift+J", cx));
                v.save_hotkey(cx);
            })
            .unwrap();
        assert_eq!(store.load().hotkey.as_deref(), Some("Ctrl+Shift+J"));
        let pending = state.update(cx, |s, _| s.pending_hotkey.take());
        assert_eq!(pending.as_deref(), Some("Ctrl+Shift+J"));

        // Text that is not a hotkey is refused and nothing is handed on.
        window
            .update(cx, |v, _, cx| {
                v.hotkey.update(cx, |i, cx| i.set_text("J", cx));
                v.save_hotkey(cx);
            })
            .unwrap();
        assert!(state.update(cx, |s, _| s.pending_hotkey.take()).is_none());
        assert_eq!(store.load().hotkey.as_deref(), Some("Ctrl+Shift+J"));
    }

    /// A host that answers the settings routes and records each request line with its body.
    fn settings_host() -> (String, Arc<Mutex<Vec<String>>>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let seen = Arc::new(Mutex::new(Vec::new()));
        let log = seen.clone();
        thread::spawn(move || {
            let mut voice_enabled = true;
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
                let body = String::from_utf8_lossy(&body).into_owned();
                let (status, answer) = if line.starts_with("PATCH /v1/settings") {
                    if body.contains("holdToTalk") {
                        (400, r#"{"error":{"code":"invalid","message":"\"voice.holdToTalk\" must be true or false"}}"#.to_string())
                    } else {
                        voice_enabled = body.contains(r#""enabled":true"#);
                        (200, format!(r#"{{"voice":{{"enabled":{voice_enabled},"holdToTalk":true,"provider":"server","baseUrl":"http://localhost:8000/v1","model":"whisper-1","key_set":false}}}}"#))
                    }
                } else if line.starts_with("GET /v1/devices ") {
                    (200, r#"{"devices":[{"id":"d2","name":"Work iPhone","kind":"phone","screen":false,"this_device":false},{"id":"d1","name":"PC","kind":"windows","screen":false,"this_device":true}]}"#.to_string())
                } else if line.starts_with("PUT /v1/devices/d1/screen") {
                    (200, r#"{"id":"d1","screen":true}"#.to_string())
                } else if line.starts_with("PUT /v1/devices/") {
                    (404, r#"{"error":{"code":"not_found","message":"no such device"}}"#.to_string())
                } else if line.starts_with("POST /v1/screen/captures/delete") {
                    (503, r#"{"error":{"code":"unavailable","message":"Screen capture is not available on this host"}}"#.to_string())
                } else if line.starts_with("GET /v1/settings ") {
                    (200, format!(r#"{{"voice":{{"enabled":{voice_enabled},"holdToTalk":true,"provider":"server","baseUrl":"http://localhost:8000/v1","model":"whisper-1","key_set":false}}}}"#))
                } else {
                    (200, "{}".to_string())
                };
                log.lock().unwrap().push(format!("{line} {body}"));
                let reply = format!(
                    "HTTP/1.1 {status} X\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{answer}",
                    answer.len()
                );
                let mut out = stream;
                out.write_all(reply.as_bytes()).unwrap();
            }
        });
        (url, seen)
    }

    fn wait_for(cx: &mut TestAppContext, done: impl Fn(&mut TestAppContext) -> bool) {
        for _ in 0..100 {
            cx.run_until_parked();
            if done(cx) {
                return;
            }
            thread::sleep(std::time::Duration::from_millis(30));
        }
    }

    #[gpui::test]
    fn a_page_change_is_one_patch_and_the_view_shows_the_hosts_answer(cx: &mut TestAppContext) {
        let (url, seen) = settings_host();
        let dir = tempfile::tempdir().unwrap();
        let (commands, _unused) = channel();
        let state = cx.new(|_| {
            let mut state = AppState::new(commands);
            state.setup = Some(Setup {
                client: Arc::new(Client::new(&url, Some("t".into()))),
                settings: Arc::new(SettingsStore::new(dir.path().join("s.json"))),
                host_name: "PC".into(),
            });
            state
        });
        let window = cx.add_window(|_, cx| SettingsView::new(state.clone(), cx));
        window
            .update(cx, |v, _, cx| v.open_tab(SettingsTab::Voice, cx))
            .unwrap();
        wait_for(cx, |cx| {
            window.read_with(cx, |v, _| v.pages.form.loaded()).unwrap()
        });
        let on = window.read_with(cx, |v, _| v.pages.form.bool("voice.enabled")).unwrap();
        assert!(on);

        window.update(cx, |v, _, cx| v.toggle("voice.enabled", cx)).unwrap();
        wait_for(cx, |cx| {
            !window.read_with(cx, |v, _| v.pages.form.bool("voice.enabled")).unwrap()
        });
        assert!(seen
            .lock()
            .unwrap()
            .iter()
            .any(|l| l == r#"PATCH /v1/settings HTTP/1.1 {"voice":{"enabled":false}}"#));
        assert!(!window.read_with(cx, |v, _| v.pages.form.bool("voice.enabled")).unwrap());

        // A refusal keeps the old value and shows the host's own message.
        window.update(cx, |v, _, cx| v.toggle("voice.holdToTalk", cx)).unwrap();
        wait_for(cx, |cx| {
            window.read_with(cx, |v, _| v.page_error().is_some()).unwrap()
        });
        let (error, hold) = window
            .read_with(cx, |v, _| (v.page_error(), v.pages.form.bool("voice.holdToTalk")))
            .unwrap();
        assert_eq!(error.as_deref(), Some("\"voice.holdToTalk\" must be true or false"));
        assert!(hold);
    }

    #[gpui::test]
    fn a_device_switch_moves_at_once_and_goes_back_when_the_host_refuses(cx: &mut TestAppContext) {
        let (url, seen) = settings_host();
        let dir = tempfile::tempdir().unwrap();
        let (commands, _unused) = channel();
        let state = cx.new(|_| {
            let mut state = AppState::new(commands);
            state.setup = Some(Setup {
                client: Arc::new(Client::new(&url, Some("t".into()))),
                settings: Arc::new(SettingsStore::new(dir.path().join("s.json"))),
                host_name: "PC".into(),
            });
            state
        });
        let window = cx.add_window(|_, cx| SettingsView::new(state.clone(), cx));
        window.update(cx, |v, _, cx| v.open_tab(SettingsTab::Devices, cx)).unwrap();
        wait_for(cx, |cx| window.read_with(cx, |v, _| v.pages.devices.loaded()).unwrap());
        let screen = |cx: &mut TestAppContext, id: &str| {
            window
                .read_with(cx, |v, _| v.pages.devices.rows(0).into_iter().find(|r| r.id == id).map(|r| r.screen))
                .unwrap()
        };
        let titles = window
            .read_with(cx, |v, _| v.pages.devices.rows(0).into_iter().map(|r| r.title).collect::<Vec<_>>())
            .unwrap();
        assert_eq!(titles, ["This PC", "Work iPhone"]);

        window.update(cx, |v, _, cx| v.toggle_device_screen("d1".into(), true, cx)).unwrap();
        assert_eq!(screen(cx, "d1"), Some(true), "moves before the host answers");
        wait_for(cx, |_| seen.lock().unwrap().iter().any(|l| l.starts_with("PUT /v1/devices/d1/screen")));
        assert!(seen.lock().unwrap().iter().any(|l| l == r#"PUT /v1/devices/d1/screen HTTP/1.1 {"enabled":true}"#));
        assert_eq!(screen(cx, "d1"), Some(true));

        window.update(cx, |v, _, cx| v.toggle_device_screen("d2".into(), true, cx)).unwrap();
        assert_eq!(screen(cx, "d2"), Some(true));
        wait_for(cx, |cx| window.read_with(cx, |v, _| v.page_error().is_some()).unwrap());
        assert_eq!(screen(cx, "d2"), Some(false), "put back after the 404");
        assert_eq!(window.read_with(cx, |v, _| v.page_error()).unwrap().as_deref(), Some("no such device"));
    }

    #[gpui::test]
    fn a_destructive_button_calls_the_host_on_the_second_press_and_a_503_shows_the_hosts_line(cx: &mut TestAppContext) {
        use ironpet_shell_core::data_actions::Action;

        let (url, seen) = settings_host();
        let dir = tempfile::tempdir().unwrap();
        let (commands, _unused) = channel();
        let state = cx.new(|_| {
            let mut state = AppState::new(commands);
            state.setup = Some(Setup {
                client: Arc::new(Client::new(&url, Some("t".into()))),
                settings: Arc::new(SettingsStore::new(dir.path().join("s.json"))),
                host_name: "PC".into(),
            });
            state
        });
        let window = cx.add_window(|_, cx| SettingsView::new(state.clone(), cx));
        window.update(cx, |v, _, cx| v.open_tab(SettingsTab::Memory, cx)).unwrap();
        wait_for(cx, |cx| window.read_with(cx, |v, _| v.pages.form.loaded()).unwrap());
        let forgets = || seen.lock().unwrap().iter().filter(|l| l.contains("/v1/memory/forget-all")).count();

        window.update(cx, |v, _, cx| v.press_data(Action::ForgetMemory, cx)).unwrap();
        cx.run_until_parked();
        assert_eq!(forgets(), 0, "the first press only asks");
        assert_eq!(window.read_with(cx, |v, _| v.confirm.open()).unwrap(), Some(Action::ForgetMemory));

        window.update(cx, |v, _, cx| v.press_data(Action::ForgetMemory, cx)).unwrap();
        wait_for(cx, |_| forgets() == 1);
        assert!(seen.lock().unwrap().iter().any(|l| l == r#"POST /v1/memory/forget-all HTTP/1.1 {"confirm":true}"#));
        assert_eq!(window.read_with(cx, |v, _| v.confirm.open()).unwrap(), None);

        window.update(cx, |v, _, cx| v.press_data(Action::DeleteCaptures, cx)).unwrap();
        window.update(cx, |v, _, cx| v.press_data(Action::DeleteCaptures, cx)).unwrap();
        wait_for(cx, |cx| window.read_with(cx, |v, _| v.pages.data.unavailable(Action::DeleteCaptures).is_some()).unwrap());
        let message = window
            .read_with(cx, |v, _| v.pages.data.unavailable(Action::DeleteCaptures).map(str::to_string))
            .unwrap();
        assert_eq!(message.as_deref(), Some("Screen capture is not available on this host"));
        assert_eq!(window.read_with(cx, |v, _| v.page_error()).unwrap(), None, "not a generic error");
    }
}
