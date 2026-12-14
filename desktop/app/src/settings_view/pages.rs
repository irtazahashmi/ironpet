//! The tabs Memory, Inbox, Prompts, Writing style, Connections, Voice, Meetings, Usage and Screen. Each reads the host's settings and
//! sends one change at a time. The wording, ranges and what each control does are in `ironpet_shell_core::settings_form` and the models
//! of each tab. This file draws them and wires the clicks.

use gpui::{div, prelude::*, px, rgb, Context, Div, Entity, SharedString, Stateful};
use ironpet_shell_core::connections::{Account, ABOUT as COMPOSIO_ABOUT};
use ironpet_shell_core::data_actions::{self, Action, ExportFile, Note};
use ironpet_shell_core::devices::{NO_DEVICES, SCREEN_TEXT_HELP};
use ironpet_shell_core::host_parts::Control;
use ironpet_shell_core::prompts::PromptState;
use ironpet_shell_core::settings_form::{self, stepper_label};
use ironpet_shell_core::setup::SettingsTab;
use ironpet_shell_core::usage::{self, Range};
use ironpet_shell_core::writing_style::website_scope;

use super::{AddScope, Effect, Field, PageInputs, SettingsView, Synced};
use crate::text_input::{InputEvent, TextInput};
use crate::ui::{self, button, framed, heading, muted};

/// What the Memory page's source switches do, as the Mac words it.
const MEMORY_NOTE: &str = "Chats covers your chats and automation answers, meetings the meeting summaries, and the screen the text of screen captures. Once an hour, PET sends what is new from each source that is on to the pet that already had it, which names the facts worth keeping. Each pass uses that pet's quota and shows as Memory in the Usage tab.";
const INBOX_SCAN_NOTE: &str = "Chats and the screen are off by default, since each scan sends text to an agent. The chat goes to its own agent, the screen text to the agent of the current chat and a meeting's action items to the summary agent. The agent only answers: it can add an item or add information to one, and never marks anything done. An item already in the Inbox is not added again, and one you removed does not come back. Apps on the screen capture skip list and secure fields are never read.";
const INBOX_REVIEW_NOTE: &str = "An agent looks at each item's pull request, ticket, mail thread or calendar event with the same tools as the chat: your MCP servers and command-line tools such as gh, acli, gws and hc. It runs in the permission mode you picked for the agent in the chat, and a request that mode still asks about is refused. It resolves an item only with evidence it read, adds a dated note with the current state, and merges items about the same thing. The prompt tells it to only read, never to comment, reply, merge or change anything outside ironpet. Items added in the last hour and items labelled keep are skipped. Each run sends item titles and notes to your chat's agent. Off by default.";
const MEMORY_DATA_NOTE: &str = "Stored on the host in ironpet.db. Export saves a Markdown copy of each page to the folder you pick; ironpet does not read it back.";
const PROMPTS_NOTE: &str = "What PET tells the pet on its own. Changes apply to the next run. Words in braces, such as {name}, are filled in on each run.";
const WRITING_NOTE: &str = "Reply drafts and rewrites follow the rules for the app or website you are in and the rules for all apps. ironpet adds rules from messages you send and from how you change its drafts. A rule you edit stays as you wrote it, and a rule you delete is not learned again. Press Enter in a rule to save an edit.";
const VOICE_NOTE: &str = "Hold the shortcut or the chat's microphone button, speak, and let go. The text lands in the chat box. With Hold to talk off, press once to start and again to stop. Esc cancels.";
const SERVER_NOTE: &str = "One OpenAI-style server does both: /audio/transcriptions for voice notes and /audio/speech for replies. ironpet ships no models. While voice notes are off, nothing is sent except a reply you read with its speaker button; with a remote server, recordings and reply text leave the host. The key is kept on the host and is never shown again.";
const MEETINGS_NOTE: &str = "Off by default. Turning it on needs a voice server under Voice. When on, \"Start meeting transcript\" appears in the pet's menu. It records your microphone as Me and one app's audio as Them, sends both to that server in chunks, and keeps the audio and transcript in ~/.ironpet/meetings on the host. \"Record meeting in the room\" in the same menu records only your microphone, like a voice recorder, and tells the speakers apart by voice. Tell everyone on the call or in the room.";
const CALLS_NOTE: &str = "When another app, such as WhatsApp, Zoom or a browser, uses your microphone for about 10 seconds, PET asks whether to record the call. Nothing is recorded until you click Record.";
const ROOM_NOTE: &str = "Off by default. About 5 minutes before an event that has a location and no Zoom, Teams, Meet or other call link, PET asks whether to record it in the room, and names the meeting after the event. ironpet reads event titles, locations, links and notes on the host only, and changes nothing in your calendar. Nothing is recorded until you click Record in the room.";
const SUMMARY_NOTE: &str = "When a meeting ends, the transcript is sent to the summary harness, which only gets the meeting folder and has every permission request refused: it can read the transcript and answer, and it cannot change files or run commands. ironpet writes summary.md itself. The server, model and key are the ones under Voice.";
const SCREEN_NOTE: &str = "Off by default. When on, ironpet reads the text of the window you are using through Accessibility, with no rules for particular apps, and keeps what changed in ~/.ironpet/ironpet.db on the host. Keys, tokens and passwords are replaced by [redacted:\u{2026}] before the text is stored, and password fields are never read. Your pets can search it with the screen_search and screen_window tools. Nothing leaves the host otherwise. Password managers and private browser windows are never captured. When off, nothing is read.";
const JOURNAL_NOTE: &str = "Once an hour while you are active, and once more when the day ends, your active agent writes a few lines about what you did, from your screen captures (when capture is on), meetings, tasks, chat and agent runs. Only text ironpet already keeps is sent, only to that agent, and the entries stay in ~/.ironpet/ironpet.db on the host. Excluded apps, private windows and denied sites never reach it. Your pets can read it with the journal_get tool.";
const OCR_NOTE: &str = "Some windows (a canvas, a remote desktop, a game) expose no text to Accessibility. With this on, ironpet takes a screenshot of that window, reads its text on the host, and drops the image. The image is never saved to disk. With it off, such windows are skipped.";
const EXCLUDE_NOTE: &str = "These apps are not read at all. Password managers, authenticator apps and private browser windows are always excluded and do not need to be listed.";
const DESKTOP_NOTE: &str = "Off by default. When on, your pets can read and operate other apps through Accessibility with the desktop_* tools, using the Accessibility access ironpet has. They press buttons, set text, pick options, tick boxes, expand rows and focus elements, open web addresses, and can press keys in one app. They send no mouse events. Password fields, password managers, the apps you excluded from screen capture and private browser windows are never read or operated, and nothing works while capture is paused. An action on an element or window that says send, pay, delete, submit or buy waits for your Approve. So does a key press of Cmd+Return, Cmd+Q or Cmd+W, or of Return or a Cmd combo in such a window.";
const USAGE_NOTE: &str = "Only what ironpet runs itself: chat (Telegram included), automation prompts, meeting summaries and transcription. Band sessions and Claude Code or Codex sessions started elsewhere are not counted. Numbers come from the harness or provider, never estimated, and stay on the host.";
const USAGE_TABLE_NOTE: &str = "A dash means the harness or provider did not report it.";

/// A section: an optional heading, rows in a card, and a note under it.
fn group(title: Option<&'static str>, rows: Vec<Div>, note: Option<String>) -> Div {
    let p = ui::palette();
    let mut card = div().flex().flex_col().rounded_md().bg(crate::ui::card_fill()).px_3();
    for (ix, row) in rows.into_iter().enumerate() {
        card = card.child(if ix == 0 {
            row
        } else {
            row.border_t_1().border_color(rgb(p.field_bg))
        });
    }
    div()
        .flex()
        .flex_col()
        .gap_2()
        .children(title.map(heading))
        .child(card)
        .children(note.map(muted))
}

/// A label with its help text on the left and a control on the right.
fn line(label: impl Into<SharedString>, help: Option<&str>, control: impl IntoElement) -> Div {
    div()
        .flex()
        .items_center()
        .gap_3()
        .py_2()
        .child(
            div()
                .flex_1()
                .min_w(px(0.0))
                .flex()
                .flex_col()
                .gap_0p5()
                .child(div().text_sm().child(label.into()))
                .children(help.map(|h| muted(h.to_string()))),
        )
        .child(div().flex_none().child(control))
}

/// A label with a wide control under it.
fn stacked(label: impl Into<SharedString>, help: Option<&str>, control: impl IntoElement) -> Div {
    div()
        .flex()
        .flex_col()
        .gap_1p5()
        .py_2()
        .child(div().text_sm().child(label.into()))
        .children(help.map(|h| muted(h.to_string())))
        .child(control)
}

fn text_line(text: impl Into<SharedString>) -> Div {
    div().py_2().text_sm().child(text.into())
}

/// A choice among several, drawn as a button that is lit while it is the one in use.
fn choice(id: impl Into<SharedString>, label: impl Into<SharedString>, chosen: bool) -> Stateful<Div> {
    let p = ui::palette();
    button(id.into(), label, if chosen { p.accent } else { p.text })
}

fn flow(items: Vec<Stateful<Div>>) -> Div {
    div().flex().flex_wrap().gap_1p5().children(items)
}

fn id(prefix: &str, key: &str) -> SharedString {
    SharedString::from(format!("{prefix}-{key}"))
}

impl SettingsView {
    pub(super) fn page_inputs(cx: &mut Context<Self>) -> PageInputs {
        fn plain(placeholder: &'static str, cx: &mut Context<SettingsView>) -> Entity<TextInput> {
            cx.new(|cx| TextInput::new(placeholder, cx))
        }
        let prompt = cx.new(|cx| TextInput::multiline("The prompt", cx));
        let rule_text = plain("Short and casual, no greeting", cx);
        let rule_site = plain("mail.example.com", cx);
        let voice_url = plain("http://localhost:8000/v1", cx);
        let voice_model = plain("whisper-1", cx);
        let voice_key = cx.new(|cx| TextInput::masked("Optional", cx));
        let reflect_model = plain("Default", cx);
        let summary_model = plain("Default", cx);
        let exclude_app = plain("Bundle id or app name", cx);
        let composio_key = cx.new(|cx| TextInput::masked("Composio API key", cx));

        // Enter in a field sends it, as the Save button next to it does.
        let on_enter = |cx: &mut Context<Self>,
                        input: &Entity<TextInput>,
                        act: fn(&mut Self, &mut Context<Self>)| {
            cx.subscribe(input, move |this, _, _: &InputEvent, cx| act(this, cx))
                .detach();
        };
        on_enter(cx, &voice_url, |t, cx| t.save_text("voice.baseUrl", cx));
        on_enter(cx, &voice_model, |t, cx| t.save_text("voice.model", cx));
        on_enter(cx, &voice_key, |t, cx| t.save_voice_key(cx));
        on_enter(cx, &reflect_model, |t, cx| t.save_text("memory.reflectModel", cx));
        on_enter(cx, &summary_model, |t, cx| t.save_text("meetings.summaryModel", cx));
        on_enter(cx, &exclude_app, |t, cx| t.exclude_app(cx));
        on_enter(cx, &composio_key, |t, cx| t.save_composio_key(cx));
        on_enter(cx, &rule_text, |t, cx| t.add_rule(cx));
        on_enter(cx, &rule_site, |t, cx| t.add_rule(cx));
        PageInputs {
            prompt,
            prompt_shown: None,
            rule_text,
            rule_site,
            rules: Default::default(),
            voice_url: Synced::new(voice_url),
            voice_model: Synced::new(voice_model),
            voice_key,
            reflect_model: Synced::new(reflect_model),
            summary_model: Synced::new(summary_model),
            exclude_app,
            composio_key,
        }
    }

    /// Puts the host's values into the text fields that show them.
    pub(super) fn sync_inputs(&mut self, cx: &mut Context<Self>) {
        // After a refusal every field goes back to what the host holds.
        let force = self.pages.form.error().is_some();
        let form = &self.pages.form;
        let text = |key: &str| form.text(key).unwrap_or("").to_string();
        let (url, model, reflect, summary) = (
            text("voice.baseUrl"),
            text("voice.model"),
            text("memory.reflectModel"),
            text("meetings.summaryModel"),
        );
        self.inputs.voice_url.sync(&url, force, cx);
        self.inputs.voice_model.sync(&model, force, cx);
        self.inputs.reflect_model.sync(&reflect, force, cx);
        self.inputs.summary_model.sync(&summary, force, cx);

        // The prompt editor shows the text in use, again after a save, a reset, or another prompt.
        let shown = self
            .pages
            .prompts
            .current()
            .map(|p| (p.id.clone(), p.text.clone()));
        if shown != self.inputs.prompt_shown {
            let text = shown.as_ref().map(|(_, t)| t.as_str()).unwrap_or("");
            self.inputs.prompt.update(cx, |i, cx| i.set_text(text, cx));
            self.inputs.prompt_shown = shown;
        }

        // One field for each rule, so an edit in progress stays when another rule changes.
        let rules = self.pages.writing.rules().to_vec();
        self.inputs
            .rules
            .retain(|id, _| rules.iter().any(|r| &r.id == id));
        let force = self.pages.writing.message().is_some();
        for rule in &rules {
            if !self.inputs.rules.contains_key(&rule.id) {
                let input = cx.new(|cx| TextInput::new("Rule", cx));
                let rule_id = rule.id.clone();
                cx.subscribe(&input, move |this, _, _: &InputEvent, cx| {
                    this.save_rule(&rule_id, cx)
                })
                .detach();
                self.inputs.rules.insert(rule.id.clone(), Synced::new(input));
            }
            if let Some(synced) = self.inputs.rules.get_mut(&rule.id) {
                synced.sync(&rule.text, force, cx);
            }
        }
    }

    pub(super) fn clear_field(&mut self, field: Field, cx: &mut Context<Self>) {
        let input = match field {
            Field::RuleText => &self.inputs.rule_text,
            Field::VoiceKey => &self.inputs.voice_key,
            Field::ComposioKey => &self.inputs.composio_key,
            Field::ExcludeApp => &self.inputs.exclude_app,
        };
        input.update(cx, |i, cx| i.set_text("", cx));
    }

    /// The problem the open tab shows at its top.
    pub(super) fn page_error(&self) -> Option<String> {
        if let Some(local) = &self.local_error {
            return Some(local.clone());
        }
        let p = &self.pages;
        match self.tab {
            SettingsTab::Memory
            | SettingsTab::Inbox
            | SettingsTab::Voice
            | SettingsTab::Meetings
            | SettingsTab::Screen => p.form.error().map(str::to_string),
            SettingsTab::Prompts => p.prompts.message().map(str::to_string),
            SettingsTab::WritingStyle => p.writing.message().map(str::to_string),
            SettingsTab::Connections => p.connections.problem().map(str::to_string),
            SettingsTab::Usage => p.usage.message().map(str::to_string),
            SettingsTab::Devices => p.devices.message().map(str::to_string),
            _ => None,
        }
    }

    pub(super) fn page_sections(&self, tab: SettingsTab, cx: &mut Context<Self>) -> Vec<Div> {
        match tab {
            SettingsTab::Memory => self.memory_page(cx),
            SettingsTab::Inbox => self.inbox_page(cx),
            SettingsTab::Prompts => self.prompts_page(cx),
            SettingsTab::WritingStyle => self.writing_page(cx),
            SettingsTab::Connections => self.connections_page(cx),
            SettingsTab::Voice => self.voice_page(cx),
            SettingsTab::Meetings => self.meetings_page(cx),
            SettingsTab::Usage => self.usage_page(cx),
            SettingsTab::Screen => self.screen_page(cx),
            _ => Vec::new(),
        }
    }

    /// The paired devices, each with its Screen text switch, like the Mac's Settings > Devices.
    pub(super) fn devices_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        let devices = &self.pages.devices;
        if !devices.loaded() {
            return if devices.message().is_some() { Vec::new() } else { vec![muted("Loading\u{2026}")] };
        }
        let now = self.now.unwrap_or_else(ironpet_shell_core::inbox::now);
        let mut rows: Vec<Div> = Vec::new();
        for row in devices.rows(now) {
            let device_id = row.id.clone();
            let on = row.screen;
            let switch = ui::switch(id("device-screen", &row.id), on, true)
                .on_click(cx.listener(move |this, _, _, cx| this.toggle_device_screen(device_id.clone(), !on, cx)));
            rows.push(
                div()
                    .flex()
                    .items_center()
                    .gap_3()
                    .py_2()
                    .child(
                        div()
                            .flex_1()
                            .min_w(px(0.0))
                            .flex()
                            .flex_col()
                            .gap_0p5()
                            .child(div().text_sm().child(row.title))
                            .child(muted(row.detail)),
                    )
                    .child(
                        div()
                            .flex_none()
                            .flex()
                            .items_center()
                            .gap_2()
                            .child(div().text_sm().child("Screen text"))
                            .child(switch),
                    ),
            );
        }
        if rows.is_empty() {
            rows.push(muted(NO_DEVICES).py_2());
        }
        vec![group(Some("Paired devices"), rows, Some(SCREEN_TEXT_HELP.to_string()))]
    }

    fn pet_name(&self) -> String {
        self.model
            .pets()
            .iter()
            .find(|p| p.selected)
            .map_or_else(|| "The pet".to_string(), |p| p.name.clone())
    }

    /// A page that has not heard from the host yet says so.
    fn waiting(&self) -> Option<Vec<Div>> {
        (!self.pages.form.loaded() && self.pages.form.error().is_none())
            .then(|| vec![muted("Loading\u{2026}")])
    }

    // Controls

    fn toggle_row(&self, key: &'static str, cx: &mut Context<Self>) -> Div {
        let field = settings_form::find(key).expect("a key of the table");
        let enabled = self.pages.form.is_enabled(key);
        let mut switch = ui::switch(id("switch", key), self.pages.form.bool(key), enabled);
        if enabled {
            switch = switch.on_click(cx.listener(move |this, _, _, cx| this.toggle(key, cx)));
        }
        line(field.label, field.inline_help(), switch)
    }

    fn stepper_row(&self, key: &'static str, cx: &mut Context<Self>) -> Div {
        let field = settings_form::find(key).expect("a key of the table");
        let enabled = self.pages.form.is_enabled(key);
        let value = self.pages.form.int(key).unwrap_or(0);
        let p = ui::palette();
        let colour = if enabled { p.text } else { p.muted };
        let mut down = button(id("down", key), "\u{2212}", colour);
        let mut up = button(id("up", key), "+", colour);
        if enabled {
            down = down.on_click(cx.listener(move |this, _, _, cx| this.step(key, false, cx)));
            up = up.on_click(cx.listener(move |this, _, _, cx| this.step(key, true, cx)));
        }
        line(
            stepper_label(key, value),
            field.inline_help(),
            div().flex().gap_1().child(down).child(up),
        )
    }

    /// A text field of a setting with a Save button. Enter in the field saves too.
    fn text_row(&self, key: &'static str, input: &Entity<TextInput>, enabled: bool, cx: &mut Context<Self>) -> Div {
        let field = settings_form::find(key).expect("a key of the table");
        let mut save = button(id("save", key), "Save", if enabled { ui::palette().text } else { ui::palette().muted });
        if enabled {
            save = save.on_click(cx.listener(move |this, _, _, cx| this.save_text(key, cx)));
        }
        stacked(
            field.label,
            field.inline_help(),
            div().flex().gap_2().child(framed(input.clone())).child(save),
        )
    }

    /// The harnesses of the host, with the one in use. Memory also offers the chat's own.
    fn agent_row(&self, key: &'static str, same_as_chat: bool, cx: &mut Context<Self>) -> Div {
        let field = settings_form::find(key).expect("a key of the table");
        let enabled = self.pages.form.is_enabled(key);
        let current = self.pages.form.text(key).map(str::to_string);
        let mut options = Vec::new();
        if same_as_chat {
            let chosen = current.is_none();
            let mut b = choice(id("agent-none", key), "Same as the chat (recommended)", chosen);
            if enabled {
                b = b.on_click(cx.listener(move |this, _, _, cx| this.choose_agent(key, None, cx)));
            }
            options.push(b);
        }
        let mut agents: Vec<(String, String)> = self
            .model
            .agents()
            .iter()
            .map(|a| (a.id.clone(), a.name.clone()))
            .collect();
        // The saved harness shows even when this host does not list it, so the row never looks empty.
        if let Some(saved) = &current {
            if !agents.iter().any(|(id, _)| id == saved) {
                agents.push((saved.clone(), saved.clone()));
            }
        }
        for (ix, (agent, name)) in agents.into_iter().enumerate() {
            let chosen = current.as_deref() == Some(agent.as_str());
            let mut b = choice(SharedString::from(format!("agent-{key}-{ix}")), name, chosen);
            if enabled {
                b = b.on_click(cx.listener(move |this, _, _, cx| {
                    this.choose_agent(key, Some(agent.clone()), cx)
                }));
            }
            options.push(b);
        }
        stacked(field.label, None, flow(options))
    }

    // Changes

    /// Moves a device's Screen text switch at once and sends the change. The host's answer settles it, and a refusal puts it back.
    pub(super) fn toggle_device_screen(&mut self, device_id: String, on: bool, cx: &mut Context<Self>) {
        let Some(previous) = self.pages.devices.begin_screen(&device_id, on) else {
            return;
        };
        cx.notify();
        let Some(setup) = self.state.read(cx).setup.clone() else {
            self.pages.devices.finish_screen(&device_id, previous, Err("This app is not paired with a host.".into()));
            cx.notify();
            return;
        };
        let id = device_id.clone();
        let task = cx.background_spawn(async move {
            ironpet_shell_core::pages::PagesHost::set_device_screen(&*setup.client, &id, on)
        });
        cx.spawn(async move |this, cx| {
            let answer = task.await;
            let _ = this.update(cx, |this, cx| {
                this.pages.devices.finish_screen(&device_id, previous, answer);
                cx.notify();
            });
        })
        .detach();
    }

    pub(super) fn toggle(&mut self, key: &'static str, cx: &mut Context<Self>) {
        self.local_error = None;
        self.run_pages(cx, move |pages, client| {
            pages.form.toggle(client, key);
            Effect::None
        });
    }

    fn step(&mut self, key: &'static str, up: bool, cx: &mut Context<Self>) {
        self.local_error = None;
        self.run_pages(cx, move |pages, client| {
            pages.form.step(client, key, up);
            Effect::None
        });
    }

    fn save_text(&mut self, key: &'static str, cx: &mut Context<Self>) {
        let input = match key {
            "voice.baseUrl" => &self.inputs.voice_url.input,
            "voice.model" => &self.inputs.voice_model.input,
            "memory.reflectModel" => &self.inputs.reflect_model.input,
            "meetings.summaryModel" => &self.inputs.summary_model.input,
            _ => return,
        };
        let text = input.read(cx).text().to_string();
        self.run_pages(cx, move |pages, client| {
            pages.form.set_text(client, key, &text);
            Effect::None
        });
    }

    fn choose_agent(&mut self, key: &'static str, agent: Option<String>, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.form.set_agent(client, key, agent.as_deref());
            Effect::None
        });
    }

    fn exclude_app(&mut self, cx: &mut Context<Self>) {
        let entry = self.inputs.exclude_app.read(cx).text().to_string();
        self.run_pages(cx, move |pages, client| {
            if pages.form.exclude_app(client, &entry) {
                Effect::Clear(Field::ExcludeApp)
            } else {
                Effect::None
            }
        });
    }

    fn include_app(&mut self, entry: String, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.form.include_app(client, &entry);
            Effect::None
        });
    }

    /// Sends the key in the field to the host and empties the field. The screen keeps nothing of it.
    fn save_voice_key(&mut self, cx: &mut Context<Self>) {
        let key = self.inputs.voice_key.read(cx).text().to_string();
        if key.trim().is_empty() {
            return;
        }
        self.run_pages(cx, move |pages, client| {
            if pages.form.save_voice_key(client, &key) {
                Effect::Clear(Field::VoiceKey)
            } else {
                Effect::None
            }
        });
    }

    fn remove_voice_key(&mut self, cx: &mut Context<Self>) {
        self.run_pages(cx, |pages, client| {
            pages.form.save_voice_key(client, "");
            Effect::None
        });
    }

    // Data buttons

    /// A button that acts on the host's data, with the line that explains it. The line takes the control's place when the host lacks
    /// the part it needs, or when the host answered 503. A destructive button opens its question under the row first, and the answer
    /// of the call shows under the row.
    fn data_rows(&self, action: Action, help: &'static str, colour: u32, cx: &mut Context<Self>) -> Vec<Div> {
        let p = ui::palette();
        let parts = self.pages.form.host_parts();
        let data = &self.pages.data;
        let reason = action
            .control()
            .and_then(|c| parts.reason(c))
            .map(str::to_string)
            .or_else(|| data.unavailable(action).map(str::to_string));
        if let Some(reason) = reason {
            return vec![muted(reason).py_2()];
        }
        let id = SharedString::from(format!("data-{action:?}"));
        let press = button(id, action.label(), colour)
            .on_click(cx.listener(move |this, _, _, cx| this.press_data(action, cx)));
        let mut rows = vec![line(help, None, press)];
        if self.confirm.open() == Some(action) {
            if let Some(ask) = action.confirmation(&self.pet_name()) {
                rows.push(
                    div()
                        .flex()
                        .flex_col()
                        .gap_1p5()
                        .py_2()
                        .child(div().text_sm().font_weight(gpui::FontWeight::SEMIBOLD).child(ask.title))
                        .child(muted(ask.message))
                        .child(
                            div()
                                .flex()
                                .gap_2()
                                .child(
                                    button(SharedString::from(format!("data-go-{action:?}")), ask.button, p.bad)
                                        .on_click(cx.listener(move |this, _, _, cx| this.press_data(action, cx))),
                                )
                                .child(
                                    button(SharedString::from(format!("data-cancel-{action:?}")), "Cancel", p.text)
                                        .on_click(cx.listener(|this, _, _, cx| {
                                            this.confirm.cancel();
                                            cx.notify();
                                        })),
                                ),
                        ),
                );
            }
        }
        match data.note(action) {
            Some(Note::Done(text)) => rows.push(div().py_1().text_xs().text_color(rgb(p.good)).child(text.clone())),
            Some(Note::Failed(text)) => rows.push(div().py_1().text_xs().text_color(rgb(p.bad)).child(text.clone())),
            _ => {}
        }
        rows
    }

    /// A press of a data button. A destructive one asks first, and the second press calls the host.
    pub(super) fn press_data(&mut self, action: Action, cx: &mut Context<Self>) {
        self.local_error = None;
        if !self.confirm.press(action) {
            cx.notify();
            return;
        }
        match action {
            Action::ExportMemory => self.run_pages(cx, |pages, client| match pages.data.export(client) {
                Some(files) => Effect::Export(files),
                None => Effect::None,
            }),
            Action::ForgetMemory => self.run_pages(cx, |pages, client| {
                pages.data.forget_memory(client);
                Effect::None
            }),
            Action::ReviewInbox => self.run_pages(cx, |pages, client| {
                pages.data.review_inbox(client);
                Effect::None
            }),
            Action::DeleteCaptures => self.run_pages(cx, |pages, client| {
                pages.data.delete_captures(client);
                Effect::None
            }),
            Action::ClearJournal => self.run_pages(cx, |pages, client| {
                pages.data.clear_journal(client);
                Effect::None
            }),
            Action::TestVoice => self.test_voice(cx),
        }
    }

    /// Asks for a folder, then writes the export's files in it. `prompt_for_paths` is the only folder dialog GPUI has.
    pub(super) fn choose_export_folder(&mut self, files: Vec<ExportFile>, cx: &mut Context<Self>) {
        let picked = cx.prompt_for_paths(gpui::PathPromptOptions {
            files: false,
            directories: true,
            multiple: false,
            prompt: Some("Export here".into()),
        });
        cx.spawn(async move |this, cx| {
            let result = picked.await;
            let _ = this.update(cx, |this, cx| {
                match result {
                    Ok(Ok(Some(paths))) => {
                        if let Some(folder) = paths.into_iter().next() {
                            this.run_pages(cx, move |pages, _| {
                                let done = data_actions::write_export(&folder, &files)
                                    .map(|count| data_actions::export_done(count, &folder));
                                pages.data.finish_export(done);
                                Effect::None
                            });
                        }
                    }
                    Ok(Err(e)) => this.local_error = Some(format!("Cannot open the folder dialog: {e}")),
                    _ => {}
                }
                cx.notify();
            });
        })
        .detach();
    }

    /// Test connection. Like the Mac, it saves the server fields and a typed key first, so the host tests what the fields show.
    fn test_voice(&mut self, cx: &mut Context<Self>) {
        let url = self.inputs.voice_url.input.read(cx).text().to_string();
        let name = self.inputs.voice_model.input.read(cx).text().to_string();
        let key = self.inputs.voice_key.read(cx).text().to_string();
        self.run_pages(cx, move |pages, client| {
            for (setting, text) in [("voice.baseUrl", &url), ("voice.model", &name)] {
                if pages.form.text(setting) != Some(text.trim()) && !pages.form.set_text(client, setting, text) {
                    return Effect::None;
                }
            }
            let mut saved_key = false;
            if !key.trim().is_empty() {
                if !pages.form.save_voice_key(client, &key) {
                    return Effect::None;
                }
                saved_key = true;
            }
            pages.data.test_voice(client);
            if saved_key { Effect::Clear(Field::VoiceKey) } else { Effect::None }
        });
    }

    // Prompts

    fn prompt_draft(&self, cx: &Context<Self>) -> String {
        self.inputs.prompt.read(cx).text().to_string()
    }

    fn select_prompt(&mut self, prompt_id: String, cx: &mut Context<Self>) {
        self.pages.prompts.select(&prompt_id);
        self.sync_inputs(cx);
        cx.notify();
    }

    fn save_prompt(&mut self, cx: &mut Context<Self>) {
        let draft = self.prompt_draft(cx);
        self.run_pages(cx, move |pages, client| {
            pages.prompts.save(client, &draft);
            Effect::None
        });
    }

    /// Restores the default. Also what "Use new default" does while an update waits.
    fn reset_prompt(&mut self, cx: &mut Context<Self>) {
        self.run_pages(cx, |pages, client| {
            pages.prompts.reset(client);
            Effect::None
        });
    }

    fn keep_prompt(&mut self, cx: &mut Context<Self>) {
        self.run_pages(cx, |pages, client| {
            pages.prompts.keep_mine(client);
            Effect::None
        });
    }

    // Writing style

    fn save_rule(&mut self, rule_id: &str, cx: &mut Context<Self>) {
        let Some(synced) = self.inputs.rules.get(rule_id) else {
            return;
        };
        let text = synced.input.read(cx).text().to_string();
        let rule_id = rule_id.to_string();
        self.run_pages(cx, move |pages, client| {
            pages.writing.edit(client, &rule_id, &text);
            Effect::None
        });
    }

    fn set_rule_enabled(&mut self, rule_id: String, on: bool, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.writing.set_enabled(client, &rule_id, on);
            Effect::None
        });
    }

    /// The first press asks, the second deletes.
    fn delete_rule(&mut self, rule_id: String, cx: &mut Context<Self>) {
        if self.confirm_delete.as_deref() != Some(rule_id.as_str()) {
            self.confirm_delete = Some(rule_id);
            cx.notify();
            return;
        }
        self.confirm_delete = None;
        self.run_pages(cx, move |pages, client| {
            pages.writing.delete(client, &rule_id);
            Effect::None
        });
    }

    fn add_rule(&mut self, cx: &mut Context<Self>) {
        let text = self.inputs.rule_text.read(cx).text().to_string();
        let scope = match &self.add_scope {
            AddScope::All => "all".to_string(),
            AddScope::Existing(scope) => scope.clone(),
            AddScope::Website => {
                let typed = self.inputs.rule_site.read(cx).text().to_string();
                match website_scope(&typed) {
                    Some(scope) => scope,
                    None => {
                        self.local_error = Some("Type a website such as mail.example.com.".into());
                        cx.notify();
                        return;
                    }
                }
            }
        };
        self.local_error = None;
        self.run_pages(cx, move |pages, client| {
            if pages.writing.add(client, &text, &scope) {
                Effect::Clear(Field::RuleText)
            } else {
                Effect::None
            }
        });
    }

    // Connections

    fn save_composio_key(&mut self, cx: &mut Context<Self>) {
        let key = self.inputs.composio_key.read(cx).text().to_string();
        self.run_pages(cx, move |pages, client| {
            if pages.connections.save_key(client, &key) {
                Effect::Clear(Field::ComposioKey)
            } else {
                Effect::None
            }
        });
    }

    fn connect_app(&mut self, slug: String, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            match pages.connections.connect(client, &slug) {
                Some(url) => Effect::Open(url),
                None => Effect::None,
            }
        });
    }

    fn disconnect_app(&mut self, slug: String, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            match pages.connections.disconnect(client, &slug) {
                Some(url) => Effect::Open(url.to_string()),
                None => Effect::None,
            }
        });
    }

    // Pages

    fn memory_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        if let Some(wait) = self.waiting() {
            return wait;
        }
        let form = &self.pages.form;
        let enabled = form.is_enabled("memory.reflectModel");
        let model: Div = if form.text("memory.reflectAgent").is_some() {
            self.text_row("memory.reflectModel", &self.inputs.reflect_model.input, enabled, cx)
        } else {
            line("Model", None, muted("Haiku for Claude Code, each harness's default for the others"))
        };
        let note = MEMORY_NOTE.replace("PET", &self.pet_name());
        let parts = form.host_parts();
        let mut data_rows = Vec::new();
        if let Some(reason) = parts.reason(Control::MemoryExport) {
            data_rows.push(muted(reason).py_2());
        } else {
            data_rows.extend(self.data_rows(Action::ExportMemory, "Saves a Markdown copy of each page to a folder you choose.", ui::palette().text, cx));
            data_rows.extend(self.data_rows(Action::ForgetMemory, "Deletes everything the pet has learned.", ui::palette().bad, cx));
        }
        vec![group(
            Some("Learning"),
            vec![
                self.toggle_row("memory.reflect", cx),
                self.toggle_row("memory.learnFromMeetings", cx),
                self.agent_row("memory.reflectAgent", true, cx),
                model,
                self.stepper_row("memory.digestMinutes", cx),
                self.toggle_row("memory.learnFromScreen", cx),
            ],
            Some(note),
        ),
        group(Some("Data"), data_rows, Some(MEMORY_DATA_NOTE.to_string()))]
    }

    fn inbox_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        if let Some(wait) = self.waiting() {
            return wait;
        }
        let mut review = vec![
            self.toggle_row("tasks.inboxReview", cx),
            self.stepper_row("tasks.inboxReviewMinutes", cx),
        ];
        review.extend(self.data_rows(
            Action::ReviewInbox,
            "Checks every open item now, except items added in the last hour and items labelled keep.",
            ui::palette().text,
            cx,
        ));
        vec![
            group(
                None,
                vec![
                    self.toggle_row("tasks.inboxScan", cx),
                    self.toggle_row("tasks.meetingSuggestions", cx),
                    self.stepper_row("tasks.inboxScanMinutes", cx),
                    self.toggle_row("tasks.inboxScanScreen", cx),
                    self.toggle_row("tasks.inboxScanBubbles", cx),
                ],
                Some(INBOX_SCAN_NOTE.into()),
            ),
            group(None, review, Some(INBOX_REVIEW_NOTE.into())),
        ]
    }

    fn prompts_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        let p = ui::palette();
        let prompts = &self.pages.prompts;
        if !prompts.loaded() {
            return vec![muted("Loading\u{2026}")];
        }
        let picker = flow(
            prompts
                .prompts()
                .iter()
                .enumerate()
                .map(|(ix, prompt)| {
                    let prompt_id = prompt.id.clone();
                    choice(
                        SharedString::from(format!("prompt-{ix}")),
                        match prompt.state.badge() {
                            Some(badge) => format!("{} \u{b7} {badge}", prompt.title),
                            None => prompt.title.clone(),
                        },
                        prompts.selected() == Some(prompt.id.as_str()),
                    )
                    .on_click(cx.listener(move |this, _, _, cx| {
                        this.select_prompt(prompt_id.clone(), cx)
                    }))
                })
                .collect(),
        );
        let mut sections = vec![div()
            .flex()
            .flex_col()
            .gap_2()
            .child(muted(PROMPTS_NOTE.replace("PET", &self.pet_name())))
            .child(
                // Twenty prompts would push the editor off the screen, so the list scrolls.
                div()
                    .id("prompt-list")
                    .max_h(px(132.0))
                    .overflow_y_scroll()
                    .child(picker),
            )];
        let Some(prompt) = prompts.current() else {
            return sections;
        };
        if let Some(update) = &prompt.update {
            let _ = update;
            let lines: Vec<Div> = prompts
                .changes()
                .iter()
                .map(|change| {
                    div()
                        .text_xs()
                        .text_color(rgb(if change.removed { p.bad } else { p.good }))
                        .child(change.text())
                })
                .collect();
            sections.push(group(
                Some("A newer default is available"),
                vec![
                    div()
                        .py_2()
                        .flex()
                        .flex_col()
                        .gap_2()
                        .child(div().text_sm().child(format!(
                            "{}'s default for this prompt changed in an update. Your text is kept until you choose.",
                            self.pet_name()
                        )))
                        .child(div().flex().flex_col().children(lines))
                        .child(
                            div()
                                .flex()
                                .gap_2()
                                .child(
                                    button("keep-mine", "Keep mine", p.text)
                                        .on_click(cx.listener(|this, _, _, cx| this.keep_prompt(cx))),
                                )
                                .child(
                                    button("use-default", "Use new default", p.text)
                                        .on_click(cx.listener(|this, _, _, cx| this.reset_prompt(cx))),
                                ),
                        ),
                ],
                None,
            ));
        }
        let draft = self.prompt_draft(cx);
        let unsaved = prompts.has_unsaved_edit(&draft);
        let can_reset = prompts.can_reset(&draft);
        let state_colour = if prompt.state == PromptState::Updated { p.warn } else { p.muted };
        let mut save = button("save-prompt", "Save", if unsaved { p.text } else { p.muted });
        if unsaved {
            save = save.on_click(cx.listener(|this, _, _, cx| this.save_prompt(cx)));
        }
        let mut reset = button("reset-prompt", "Reset to default", if can_reset { p.text } else { p.muted });
        if can_reset {
            reset = reset.on_click(cx.listener(|this, _, _, cx| this.reset_prompt(cx)));
        }
        let mut editor = div().flex().flex_col().gap_2().py_2().child(
            div()
                .p_3()
                .rounded_md()
                .bg(rgb(p.field_bg))
                .text_sm()
                .text_color(rgb(p.text))
                .child(self.inputs.prompt.clone()),
        );
        if !prompt.placeholders.is_empty() {
            let names: Vec<String> = prompt.placeholders.iter().map(|n| format!("{{{n}}}")).collect();
            editor = editor.child(muted(format!("Placeholders: {}", names.join(", "))));
        }
        editor = editor.child(
            div()
                .flex()
                .items_center()
                .gap_2()
                .child(
                    div()
                        .flex_1()
                        .text_xs()
                        .text_color(rgb(state_colour))
                        .child(prompt.state.label()),
                )
                .child(reset)
                .child(save),
        );
        sections.push(group(None, vec![editor], None));
        sections
    }

    fn writing_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        let p = ui::palette();
        let writing = &self.pages.writing;
        if !writing.loaded() {
            return vec![muted("Loading\u{2026}")];
        }
        let mut rows: Vec<Div> = Vec::new();
        if writing.rules().is_empty() {
            rows.push(text_line(writing.empty_text()));
        }
        for (ix, rule) in writing.rules().iter().enumerate() {
            let Some(synced) = self.inputs.rules.get(&rule.id) else {
                continue;
            };
            let (toggle_id, delete_id) = (rule.id.clone(), rule.id.clone());
            let on = rule.enabled;
            let asked = self.confirm_delete.as_deref() == Some(rule.id.as_str());
            rows.push(
                div()
                    .flex()
                    .items_center()
                    .gap_3()
                    .py_2()
                    .child(
                        div()
                            .flex_1()
                            .min_w(px(0.0))
                            .flex()
                            .flex_col()
                            .gap_0p5()
                            .child(
                                div()
                                    .text_sm()
                                    .text_color(rgb(if on { p.text } else { p.muted }))
                                    .child(synced.input.clone()),
                            )
                            .child(muted(rule.details())),
                    )
                    .child(
                        ui::switch(SharedString::from(format!("rule-switch-{ix}")), on, true)
                            .on_click(cx.listener(move |this, _, _, cx| {
                                this.set_rule_enabled(toggle_id.clone(), !on, cx)
                            })),
                    )
                    .child(
                        button(
                            SharedString::from(format!("rule-delete-{ix}")),
                            if asked { "Delete rule" } else { "Delete" },
                            if asked { p.bad } else { p.muted },
                        )
                        .on_click(cx.listener(move |this, _, _, cx| {
                            this.delete_rule(delete_id.clone(), cx)
                        })),
                    ),
            );
        }
        // Add rule
        let mut scopes = vec![{
            let b = choice("scope-all", "All apps", self.add_scope == AddScope::All);
            b.on_click(cx.listener(|this, _, _, cx| {
                this.add_scope = AddScope::All;
                cx.notify();
            }))
        }];
        for (ix, option) in writing.options().into_iter().enumerate() {
            let scope = option.scope.clone();
            scopes.push(
                choice(
                    SharedString::from(format!("scope-{ix}")),
                    option.name,
                    self.add_scope == AddScope::Existing(option.scope),
                )
                .on_click(cx.listener(move |this, _, _, cx| {
                    this.add_scope = AddScope::Existing(scope.clone());
                    cx.notify();
                })),
            );
        }
        scopes.push(
            choice("scope-site", "Another website\u{2026}", self.add_scope == AddScope::Website)
                .on_click(cx.listener(|this, _, _, cx| {
                    this.add_scope = AddScope::Website;
                    cx.notify();
                })),
        );
        let mut add = div()
            .flex()
            .flex_col()
            .gap_2()
            .py_2()
            .child(div().text_sm().child("Add rule"))
            .child(
                div()
                    .flex()
                    .gap_2()
                    .child(framed(self.inputs.rule_text.clone()))
                    .child(
                        button("add-rule", "Add", p.text)
                            .on_click(cx.listener(|this, _, _, cx| this.add_rule(cx))),
                    ),
            )
            .child(muted("For"))
            .child(flow(scopes));
        if self.add_scope == AddScope::Website {
            add = add.child(div().flex().child(framed(self.inputs.rule_site.clone())));
        }
        vec![
            muted(WRITING_NOTE),
            group(None, vec![add], None),
            div()
                .flex()
                .flex_col()
                .gap_2()
                .child(div().text_sm().font_weight(gpui::FontWeight::SEMIBOLD).child(writing.count_text()))
                .child(group(None, rows, None)),
        ]
    }

    fn connections_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        let p = ui::palette();
        let connections = &self.pages.connections;
        if !connections.loaded() {
            return vec![muted("Loading\u{2026}")];
        }
        let status = connections.status();
        let account: Vec<Div> = match connections.account() {
            Account::SignedOut => vec![stacked(
                "Composio API key",
                None,
                div()
                    .flex()
                    .gap_2()
                    .child(framed(self.inputs.composio_key.clone()))
                    .child(
                        button("save-composio-key", "Save key", p.text)
                            .on_click(cx.listener(|this, _, _, cx| this.save_composio_key(cx))),
                    ),
            )],
            Account::SigningIn => vec![text_line("Finish signing in in your browser on the host\u{2026}")],
            Account::SignedIn => vec![line(
                format!("Signed in as {}", status.account.clone().unwrap_or_default()),
                None,
                button("composio-sign-out", "Sign out", p.text).on_click(cx.listener(|this, _, _, cx| {
                    this.run_pages(cx, |pages, client| {
                        pages.connections.sign_out(client);
                        Effect::None
                    })
                })),
            )],
        };
        let mut sections = vec![group(Some("Composio"), account, Some(COMPOSIO_ABOUT.to_string()))];
        if connections.account() == Account::SignedIn {
            let mut rows: Vec<Div> = Vec::new();
            if connections.apps().is_empty() {
                rows.push(text_line(connections.empty_text()));
            }
            for (ix, app) in connections.apps().iter().enumerate() {
                let slug = app.slug.clone();
                let button = if app.connected {
                    button(SharedString::from(format!("disconnect-{ix}")), "Disconnect", p.text)
                        .on_click(cx.listener(move |this, _, _, cx| this.disconnect_app(slug.clone(), cx)))
                } else {
                    button(SharedString::from(format!("connect-{ix}")), "Connect", p.text)
                        .on_click(cx.listener(move |this, _, _, cx| this.connect_app(slug.clone(), cx)))
                };
                let account = app.account.clone().filter(|_| app.connected);
                rows.push(line(app.name.clone(), account.as_deref(), button));
            }
            sections.push(
                div()
                    .flex()
                    .flex_col()
                    .gap_2()
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .child(div().flex_1().child(heading("Apps")))
                            .child(
                                button("composio-refresh", "Refresh", p.accent).on_click(cx.listener(
                                    |this, _, _, cx| {
                                        this.run_pages(cx, |pages, client| {
                                            pages.connections.load(client, true);
                                            Effect::None
                                        })
                                    },
                                )),
                            ),
                    )
                    .child(group(None, rows, None)),
            );
        }
        sections
    }

    fn voice_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        if let Some(wait) = self.waiting() {
            return wait;
        }
        let p = ui::palette();
        let form = &self.pages.form;
        let server = form.text("voice.provider") != Some("onDevice");
        let in_use = if server {
            format!("In use: the speech server at {}", form.text("voice.baseUrl").unwrap_or(""))
        } else {
            "In use: models on the host".to_string()
        };
        let current = form.text("voice.provider").map(str::to_string);
        let mut providers = Vec::new();
        for (key, label, value) in [("host", "On the host", "onDevice"), ("server", "A speech server", "server")] {
            providers.push(
                choice(id("provider", key), label, current.as_deref() == Some(value)).on_click(
                    cx.listener(move |this, _, _, cx| {
                        this.run_pages(cx, move |pages, client| {
                            pages.form.set(client, "voice.provider", value.into());
                            Effect::None
                        })
                    }),
                ),
            );
        }
        let mut sections = vec![
            group(
                Some("Talk to the pet"),
                vec![self.toggle_row("voice.enabled", cx), self.toggle_row("voice.holdToTalk", cx)],
                Some(VOICE_NOTE.to_string()),
            ),
            group(
                None,
                vec![stacked(
                    "Voice runs on",
                    Some(&in_use),
                    flow(providers),
                )],
                None,
            ),
        ];
        if server {
            let key_set = form.voice_key_set();
            let mut key_row = div()
                .flex()
                .gap_2()
                .child(framed(self.inputs.voice_key.clone()))
                .child(
                    button("save-voice-key", "Save", p.text)
                        .on_click(cx.listener(|this, _, _, cx| this.save_voice_key(cx))),
                );
            if key_set {
                key_row = key_row.child(
                    button("remove-voice-key", "Remove", p.bad)
                        .on_click(cx.listener(|this, _, _, cx| this.remove_voice_key(cx))),
                );
            }
            let key_help = if key_set { "A key is saved on the host. Paste a new one to replace it." } else { "No key is saved. A local server needs none." };
            sections.push(group(
                Some("Server"),
                vec![
                    self.text_row("voice.baseUrl", &self.inputs.voice_url.input, true, cx),
                    self.text_row("voice.model", &self.inputs.voice_model.input, true, cx),
                    stacked("API key", Some(key_help), key_row),
                ]
                .into_iter()
                .chain(self.data_rows(Action::TestVoice, "Connection", p.text, cx))
                .collect(),
                Some(SERVER_NOTE.to_string()),
            ));
        }
        sections
    }

    fn meetings_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        if let Some(wait) = self.waiting() {
            return wait;
        }
        let name = self.pet_name();
        let model = self.text_row("meetings.summaryModel", &self.inputs.summary_model.input, true, cx);
        // The switches below still save. What needs recording on the host (its status, the speaker list, kept recordings) has no
        // controls here, and a host without recording says so where the Mac shows them.
        let status = self.pages.form.host_parts().reason(Control::MeetingStatus).map(|reason| {
            group(Some("Recording"), vec![muted(reason).py_2()], None)
        });
        let mut sections: Vec<Div> = status.into_iter().collect();
        sections.extend(vec![
            group(None, vec![self.toggle_row("meetings.enabled", cx)], Some(MEETINGS_NOTE.to_string())),
            group(
                None,
                vec![self.toggle_row("meetings.offerToRecordCalls", cx)],
                Some(CALLS_NOTE.replace("PET", &name)),
            ),
            group(
                None,
                vec![self.toggle_row("meetings.suggestRoomRecordings", cx)],
                Some(ROOM_NOTE.replace("PET", &name)),
            ),
            group(None, vec![self.toggle_row("meetings.recogniseSpeakers", cx)], None),
            group(
                Some("Summary"),
                vec![
                    self.toggle_row("meetings.autoSummary", cx),
                    self.agent_row("meetings.summaryAgent", false, cx),
                    model,
                    muted("Leave the model blank to use the harness's own choice.").py_2(),
                ],
                Some(SUMMARY_NOTE.to_string()),
            ),
        ]);
        sections
    }

    fn screen_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        if let Some(wait) = self.waiting() {
            return wait;
        }
        let p = ui::palette();
        let form = &self.pages.form;
        let mut sections = vec![group(
            None,
            vec![self.toggle_row("screenCapture.enabled", cx)],
            Some(SCREEN_NOTE.to_string()),
        )];
        let mut journal = vec![self.toggle_row("journal.enabled", cx)];
        if form.bool("journal.enabled") {
            journal.push(self.stepper_row("journal.retentionDays", cx));
        }
        if form.bool("journal.enabled") {
            journal.extend(self.data_rows(Action::ClearJournal, "Deletes every entry the host has written.", p.bad, cx));
        }
        sections.push(group(Some("Journal"), journal, Some(JOURNAL_NOTE.to_string())));
        // The switches still save. A host with no capture says so where the Mac shows the capture status, and the controls that
        // need capture (pause, permission, the capture count) are not offered.
        if let Some(reason) = form.host_parts().reason(Control::ScreenStatus) {
            sections.push(group(Some("Status"), vec![muted(reason).py_2()], None));
        }
        if form.bool("screenCapture.enabled") {
            sections.push(group(
                Some("Screenshot fallback"),
                vec![self.toggle_row("screenCapture.ocr", cx)],
                Some(OCR_NOTE.to_string()),
            ));
            let apps = form.list("screenCapture.excludedApps");
            let mut rows: Vec<Div> = Vec::new();
            if apps.is_empty() {
                rows.push(muted("No apps excluded.").py_2());
            }
            for (ix, entry) in apps.into_iter().enumerate() {
                let removed = entry.clone();
                rows.push(line(
                    entry,
                    None,
                    button(SharedString::from(format!("include-{ix}")), "Capture again", p.text)
                        .on_click(cx.listener(move |this, _, _, cx| this.include_app(removed.clone(), cx))),
                ));
            }
            rows.push(stacked(
                "Add app",
                None,
                div()
                    .flex()
                    .gap_2()
                    .child(framed(self.inputs.exclude_app.clone()))
                    .child(
                        button("exclude-app", "Add", p.text)
                            .on_click(cx.listener(|this, _, _, cx| this.exclude_app(cx))),
                    ),
            ));
            sections.push(group(Some("Never capture"), rows, Some(EXCLUDE_NOTE.to_string())));
            let mut data = vec![self.stepper_row("screenCapture.retentionDays", cx)];
            data.extend(self.data_rows(Action::DeleteCaptures, "Deletes every capture the host has stored.", p.bad, cx));
            sections.push(group(
                Some("Data"),
                data,
                Some("Older captures are deleted automatically.".to_string()),
            ));
        }
        sections.push(group(
            Some("Desktop control"),
            vec![self.toggle_row("desktopControl.enabled", cx)],
            Some(DESKTOP_NOTE.to_string()),
        ));
        sections
    }

    fn usage_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        let p = ui::palette();
        let model = &self.pages.usage;
        let ranges: Vec<Stateful<Div>> = Range::ALL
            .into_iter()
            .map(|range| {
                choice(id("range", range.label()), range.label(), model.range() == range).on_click(
                    cx.listener(move |this, _, _, cx| {
                        this.run_pages(cx, move |pages, client| {
                            pages.usage.set_range(range);
                            pages.usage.load(client);
                            Effect::None
                        })
                    }),
                )
            })
            .collect();
        let mut head = vec![div().py_2().flex().flex_col().gap_2().child(flow(ranges))];
        if let Some(usage) = model.usage() {
            head.push(
                div()
                    .py_2()
                    .text_sm()
                    .child(usage::summary_line(usage.today_cost, usage.range_cost)),
            );
        }
        let mut rows: Vec<Div> = Vec::new();
        let groups = model.usage().map(|u| u.groups()).unwrap_or_default();
        if groups.is_empty() {
            rows.push(text_line(model.empty_text()).text_color(rgb(p.muted)));
        }
        for group_ in groups {
            let mut table = div().py_2().flex().flex_col().gap_1p5().child(
                div().text_sm().font_weight(gpui::FontWeight::SEMIBOLD).child(group_.title),
            );
            for row in group_.rows {
                table = table.child(
                    div()
                        .pl_3()
                        .flex()
                        .flex_col()
                        .child(
                            div()
                                .flex()
                                .gap_3()
                                .text_sm()
                                .child(div().flex_1().min_w(px(0.0)).child(row.model))
                                .child(div().child(row.requests))
                                .children(row.cost.map(|c| div().w(px(70.0)).flex().justify_end().child(c))),
                        )
                        .child(muted(row.tokens)),
                );
            }
            rows.push(table);
        }
        vec![
            group(None, head, Some(USAGE_NOTE.to_string())),
            group(Some("By feature and model"), rows, Some(USAGE_TABLE_NOTE.to_string())),
        ]
    }
}
