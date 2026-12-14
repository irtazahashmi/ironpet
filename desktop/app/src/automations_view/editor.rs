//! The panels of the automations screen that replace the list: the New automation form, the JSON editor behind Edit, and the read-only
//! "Show JSON" view. The model, the checks and the request bodies are in `shell-core/src/automation_editor.rs`.

use gpui::{div, prelude::*, px, rgb, ClipboardItem, Context, Div, Entity, SharedString, Stateful};
use ironpet_shell_core::automation_editor::{
    self as editor, AutomationFile, Draft, EditorHost, FileAction, Kind, OpenCommand, Schedule, WEEKDAYS,
};

use super::AutomationsView;
use crate::text_input::TextInput;
use crate::ui;

/// What an open panel is for.
pub(super) enum Target {
    New,
    /// The automation with this id and name, and the definition as it was when the editor opened.
    Edit { id: String, name: String, original: Option<String> },
}

/// The two ways to make an automation. The Mac only has the second: the person says what they want and the agent builds it.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Way {
    Form,
    Ask,
}

pub(super) struct EditorPanel {
    pub(super) target: Target,
    pub(super) way: Way,
    pub(super) draft: Draft,
    name: Entity<TextInput>,
    message: Entity<TextInput>,
    command: Entity<TextInput>,
    prompt: Entity<TextInput>,
    minutes: Entity<TextInput>,
    times: Entity<TextInput>,
    at: Entity<TextInput>,
    request: Entity<TextInput>,
    json: Entity<TextInput>,
    /// The host's lines, or the form's own, under the fields.
    pub(super) errors: Vec<String>,
    pub(super) busy: bool,
}

impl EditorPanel {
    pub(super) fn new(target: Target, cx: &mut Context<AutomationsView>) -> Self {
        let field = |text: &'static str, cx: &mut Context<AutomationsView>| cx.new(|cx| TextInput::new(text, cx));
        let area = |text: &'static str, cx: &mut Context<AutomationsView>| cx.new(|cx| TextInput::multiline(text, cx));
        let panel = Self {
            target,
            way: Way::Form,
            draft: Draft::default(),
            name: field("Stretch break", cx),
            message: area("Stand up and stretch", cx),
            command: area("git -C ~/code/app fetch --all", cx),
            prompt: area("Check my open pull requests and tell me which ones need a review", cx),
            minutes: field("45", cx),
            times: field("09:00, 17:30", cx),
            at: field("2026-12-20 15:30", cx),
            request: area("Remind me to stretch every 45 minutes", cx),
            json: area("{ }", cx),
            errors: Vec::new(),
            busy: false,
        };
        for input in panel.inputs() {
            cx.observe(&input, |_, _, cx| cx.notify()).detach();
        }
        panel
    }

    fn inputs(&self) -> [Entity<TextInput>; 9] {
        [
            self.name.clone(),
            self.message.clone(),
            self.command.clone(),
            self.prompt.clone(),
            self.minutes.clone(),
            self.times.clone(),
            self.at.clone(),
            self.request.clone(),
            self.json.clone(),
        ]
    }

    /// Puts a draft into the fields.
    #[cfg(feature = "previews")]
    pub(super) fn load_draft(&mut self, draft: Draft, cx: &mut Context<AutomationsView>) {
        self.name.update(cx, |i, cx| i.set_text(&draft.name, cx));
        let text = match draft.kind {
            Kind::Reminder => &self.message,
            Kind::Command => &self.command,
            Kind::Prompt => &self.prompt,
        };
        text.update(cx, |i, cx| i.set_text(&draft.text, cx));
        self.minutes.update(cx, |i, cx| i.set_text(&draft.minutes, cx));
        self.times.update(cx, |i, cx| i.set_text(&draft.times, cx));
        self.at.update(cx, |i, cx| i.set_text(&draft.at, cx));
        self.draft = draft;
    }

    pub(super) fn set_json(&mut self, text: &str, cx: &mut Context<AutomationsView>) {
        self.json.update(cx, |i, cx| i.set_text(text, cx));
    }

    /// The draft with what is typed in the fields.
    fn typed(&self, cx: &Context<AutomationsView>) -> Draft {
        let mut draft = self.draft.clone();
        draft.name = self.name.read(cx).text().to_string();
        draft.text = match draft.kind {
            Kind::Reminder => self.message.read(cx).text(),
            Kind::Command => self.command.read(cx).text(),
            Kind::Prompt => self.prompt.read(cx).text(),
        }
        .to_string();
        draft.minutes = self.minutes.read(cx).text().to_string();
        draft.times = self.times.read(cx).text().to_string();
        draft.at = self.at.read(cx).text().to_string();
        draft
    }
}

/// The read-only JSON of the host's automations, for a host on another machine.
pub(super) struct JsonPanel {
    pub(super) view: Entity<TextInput>,
    pub(super) loaded: bool,
    pub(super) error: Option<String>,
    pub(super) copied: bool,
}

pub(super) enum Panel {
    None,
    Editor(Box<EditorPanel>),
    Json(JsonPanel),
}

/// A choice among a few, drawn as a button that turns accent coloured when it is the one chosen.
fn choice(id: impl Into<gpui::ElementId>, label: &str, chosen: bool) -> Stateful<Div> {
    let p = ui::palette();
    ui::button(id, label.to_string(), if chosen { p.accent } else { p.text })
}

fn labelled(label: &'static str, body: impl IntoElement) -> Div {
    let p = ui::palette();
    div()
        .flex()
        .flex_col()
        .gap_1()
        .child(
            div()
                .text_xs()
                .font_weight(gpui::FontWeight::SEMIBOLD)
                .text_color(rgb(p.muted))
                .child(label),
        )
        .child(body)
}

/// A wide field. `ui::framed` grows sideways, so a row holds it.
fn wide(input: &Entity<TextInput>) -> Div {
    div().flex().child(ui::framed(input.clone()))
}

fn run(command: &OpenCommand) {
    let _ = std::process::Command::new(command.program).args(&command.args).spawn();
}

/// The computer's name, to tell whether the host runs on it.
fn this_machine() -> String {
    std::env::var("COMPUTERNAME")
        .or_else(|_| std::env::var("HOSTNAME"))
        .ok()
        .filter(|name| !name.is_empty())
        .or_else(|| {
            let out = std::process::Command::new("hostname").output().ok()?;
            Some(String::from_utf8_lossy(&out.stdout).trim().to_string())
        })
        .unwrap_or_default()
}

impl AutomationsView {
    pub(super) fn open_new(&mut self, cx: &mut Context<Self>) {
        self.menu = None;
        self.notice = None;
        self.panel = Panel::Editor(Box::new(EditorPanel::new(Target::New, cx)));
        cx.notify();
    }

    pub(super) fn open_edit(&mut self, id: String, name: String, cx: &mut Context<Self>) {
        self.menu = None;
        self.notice = None;
        self.panel = Panel::Editor(Box::new(EditorPanel::new(
            Target::Edit { id: id.clone(), name, original: None },
            cx,
        )));
        self.on_host(
            cx,
            move |client| client.definition(&id).map(|d| (editor::definition_text(&d), d)),
            |this, result, cx| {
                if let Panel::Editor(panel) = &mut this.panel {
                    match result {
                        Ok((text, original)) => {
                            panel.set_json(&text, cx);
                            if let Target::Edit { original: slot, .. } = &mut panel.target {
                                *slot = Some(original);
                            }
                        }
                        Err(e) => panel.errors = vec![e],
                    }
                }
            },
        );
        cx.notify();
    }

    pub(super) fn close_panel(&mut self, cx: &mut Context<Self>) {
        self.panel = Panel::None;
        cx.notify();
    }

    /// Sends the form, the request or the edited JSON. A host that refuses keeps the panel open with its lines under the fields.
    fn submit(&mut self, cx: &mut Context<Self>) {
        let Panel::Editor(panel) = &mut self.panel else { return };
        if panel.busy {
            return;
        }
        let draft = panel.typed(cx);
        let request = panel.request.read(cx).text().to_string();
        let edited = panel.json.read(cx).text().to_string();
        let way = panel.way;
        let is_edit = matches!(panel.target, Target::Edit { .. });
        let edit = match &panel.target {
            Target::New => None,
            Target::Edit { id, original, .. } => match original {
                Some(original) => Some((id.clone(), original.clone())),
                None => return,
            },
        };
        panel.errors.clear();
        panel.busy = true;
        self.on_host(
            cx,
            move |client| match (&edit, way) {
                (Some((id, original)), _) => editor::save_edit(client, id, original, &edited),
                (None, Way::Ask) => editor::ask(client, &request),
                (None, Way::Form) => editor::create(client, &draft),
            },
            move |this, result, cx| match result {
                Ok(()) => {
                    this.notice = Some(match (is_edit, way) {
                        (true, _) => "Saved. A command or prompt you changed waits for Approve on the host.".to_string(),
                        (false, Way::Ask) => "Sent to your pet. It tells you in the chat what it made.".to_string(),
                        (false, Way::Form) => "Created. A command or prompt waits for Approve on the host.".to_string(),
                    });
                    this.panel = Panel::None;
                    this.state.read(cx).refresh_lists();
                }
                Err(errors) => {
                    if let Panel::Editor(panel) = &mut this.panel {
                        panel.busy = false;
                        panel.errors = errors;
                    }
                }
            },
        );
        cx.notify();
    }

    /// The first press asks, the second deletes.
    pub(super) fn delete(&mut self, id: String, cx: &mut Context<Self>) {
        if self.confirm_delete.as_deref() != Some(id.as_str()) {
            self.confirm_delete = Some(id);
            cx.notify();
            return;
        }
        self.confirm_delete = None;
        self.menu = None;
        self.notice = None;
        self.on_host(
            cx,
            move |client| client.delete(&id),
            |this, result, cx| {
                this.notice = result.err();
                this.state.read(cx).refresh_lists();
            },
        );
    }

    /// "Open automations.json": opens the file when the host runs on this computer, and shows the list as JSON when it does not.
    pub(super) fn open_file(&mut self, cx: &mut Context<Self>) {
        self.notice = None;
        let Some(setup) = self.state.read(cx).setup.clone() else { return };
        let base = setup.client.base_url().to_string();
        let name = setup.host_name.clone();
        self.on_host(
            cx,
            move |client| client.file(),
            move |this, result, cx| match result {
                Err(e) => this.notice = Some(e),
                Ok(file) => this.handle_file(&base, &name, &file, cx),
            },
        );
    }

    fn handle_file(&mut self, base: &str, host_name: &str, file: &AutomationFile, cx: &mut Context<Self>) {
        let local = editor::host_is_local(base, host_name, &this_machine());
        match editor::file_action(local, file, std::env::consts::OS) {
            FileAction::Open(command) => run(&command),
            FileAction::Message(m) => self.notice = Some(m),
            FileAction::ShowJson => self.show_json(cx),
        }
    }

    pub(super) fn show_json(&mut self, cx: &mut Context<Self>) {
        self.menu = None;
        let view = cx.new(|cx| TextInput::multiline("", cx));
        cx.observe(&view, |_, _, cx| cx.notify()).detach();
        self.panel = Panel::Json(JsonPanel { view, loaded: false, error: None, copied: false });
        self.on_host(
            cx,
            |client| client.list_json().map(|v| editor::pretty_json(&v)),
            |this, result, cx| {
                if let Panel::Json(panel) = &mut this.panel {
                    panel.loaded = true;
                    match result {
                        Ok(text) => panel.view.update(cx, |i, cx| i.set_text(&text, cx)),
                        Err(e) => panel.error = Some(e),
                    }
                }
            },
        );
        cx.notify();
    }

    /// Opens the log page for one automation, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_logs(&mut self, id: &str) {
        self.logs = true;
        self.log_only = Some(id.to_string());
    }

    /// Opens the JSON view with text, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_json(&mut self, text: &str, cx: &mut Context<Self>) {
        let view = cx.new(|cx| TextInput::multiline("", cx));
        view.update(cx, |i, cx| i.set_text(text, cx));
        self.panel = Panel::Json(JsonPanel { view, loaded: true, error: None, copied: false });
    }

    /// Opens the New automation form with a draft and the host's lines, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_new(&mut self, draft: Draft, errors: Vec<String>, cx: &mut Context<Self>) {
        let mut panel = EditorPanel::new(Target::New, cx);
        panel.load_draft(draft, cx);
        panel.errors = errors;
        self.panel = Panel::Editor(Box::new(panel));
    }

    pub(super) fn render_panel(&mut self, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let body = match &self.panel {
            Panel::Editor(_) => self.editor_body(cx),
            Panel::Json(_) => self.json_body(cx),
            Panel::None => div().id("no-panel"),
        };
        let (title, action): (String, Option<(&'static str, bool)>) = match &self.panel {
            Panel::Editor(e) => match &e.target {
                Target::New => ("New automation".into(), Some((if e.way == Way::Ask { "Ask the pet" } else { "Create" }, e.busy))),
                Target::Edit { name, original, .. } => (format!("Edit {name}"), Some(("Save", e.busy || original.is_none()))),
            },
            _ => ("Automations JSON".into(), None),
        };
        let json_text = match &self.panel {
            Panel::Json(j) => Some(j.view.read(cx).text().to_string()),
            _ => None,
        };
        let copied = matches!(&self.panel, Panel::Json(j) if j.copied);
        let is_json = json_text.is_some();
        div()
            .w(px(if is_json { 560.0 } else { 500.0 }))
            .max_h(px(500.0))
            .flex_none()
            .flex()
            .flex_col()
            .gap_2()
            .p_4()
            .rounded(px(12.0))
            .bg(rgb(p.card_bg))
            .border_1()
            .border_color(ui::divider())
            .shadow_lg()
            .child(
                div()
                    .text_size(px(14.0))
                    .font_weight(gpui::FontWeight::BOLD)
                    .child(SharedString::from(title)),
            )
            .child(body)
            .child(
                div()
                    .flex_none()
                    .flex()
                    .justify_end()
                    .gap_2()
                    .when_some(json_text, |row, text| {
                        row.child(ui::button("copy-json", if copied { "Copied" } else { "Copy" }, p.text).on_click(
                            cx.listener(move |this, _, _, cx| {
                                cx.write_to_clipboard(ClipboardItem::new_string(text.clone()));
                                if let Panel::Json(panel) = &mut this.panel {
                                    panel.copied = true;
                                }
                                cx.notify();
                            }),
                        ))
                    })
                    .child(
                        ui::button("close-panel", if action.is_some() { "Cancel" } else { "Back" }, p.text)
                            .on_click(cx.listener(|this, _, _, cx| this.close_panel(cx))),
                    )
                    .when_some(action, |row, (label, disabled)| {
                        let button = ui::button("submit-panel", label, p.on_accent).bg(rgb(p.accent));
                        row.child(if disabled {
                            button.opacity(0.5)
                        } else {
                            button.on_click(cx.listener(|this, _, _, cx| this.submit(cx)))
                        })
                    }),
            )
    }

    fn json_body(&self, cx: &mut Context<Self>) -> Stateful<Div> {
        let p = ui::palette();
        let Panel::Json(panel) = &self.panel else { return div().id("json-body") };
        let note = match (&panel.error, panel.loaded) {
            (Some(e), _) => e.clone(),
            (None, false) => "Loading the automations".to_string(),
            (None, true) => "The host's automations, read only. The file is on another computer.".to_string(),
        };
        let _ = cx;
        div()
            .id("json-body")
            .flex_1()
            .min_h(px(0.0))
            .overflow_y_scroll()
            .flex()
            .flex_col()
            .gap_2()
            .child(div().text_xs().text_color(rgb(if panel.error.is_some() { p.bad } else { p.muted })).child(SharedString::from(note)))
            .child(
                div()
                    .flex()
                    .child(ui::framed(panel.view.clone()).font_family("monospace").text_xs()),
            )
    }

    fn editor_body(&mut self, cx: &mut Context<Self>) -> Stateful<Div> {
        let p = ui::palette();
        let Panel::Editor(panel) = &self.panel else { return div().id("editor-body") };
        let mut col = div()
            .id("editor-body")
            .flex_1()
            .min_h(px(0.0))
            .overflow_y_scroll()
            .flex()
            .flex_col()
            .gap_3();
        match &panel.target {
            Target::New => {
                col = col.child(
                    div()
                        .flex()
                        .gap_2()
                        .child(choice("way-form", "Form", panel.way == Way::Form).on_click(cx.listener(|this, _, _, cx| {
                            if let Panel::Editor(e) = &mut this.panel {
                                e.way = Way::Form;
                                e.errors.clear();
                            }
                            cx.notify();
                        })))
                        .child(choice("way-ask", "Ask the pet", panel.way == Way::Ask).on_click(cx.listener(|this, _, _, cx| {
                            if let Panel::Editor(e) = &mut this.panel {
                                e.way = Way::Ask;
                                e.errors.clear();
                            }
                            cx.notify();
                        }))),
                );
            }
            Target::Edit { .. } => {}
        }
        match (&panel.target, panel.way) {
            (Target::Edit { original, .. }, _) => {
                col = col
                    .child(ui::muted(
                        "The automation as JSON. A removed key is removed from the automation. Fields are described in automations.schema.json next to automations.json. A command, script or prompt you change waits for Approve on the host.",
                    ))
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap_3()
                            .child(div().text_size(px(13.0)).child("Host"))
                            .child(
                                div()
                                    .flex()
                                    .items_center()
                                    .gap_2()
                                    .px_2()
                                    .h(px(22.0))
                                    .rounded_md()
                                    .bg(gpui::rgba((p.field_hover << 8) | 0xaa))
                                    .text_size(px(12.0))
                                    .child(SharedString::from(if self.device.is_empty() { "This host".to_string() } else { self.device.clone() }))
                                    .child(gpui::svg().path("icons/chevron-down.svg").size(px(10.0)).text_color(rgb(p.muted))),
                            ),
                    )
                    .child(if original.is_some() {
                        wide(&panel.json).font_family("monospace").text_xs()
                    } else {
                        div().child(ui::muted("Loading the definition"))
                    });
            }
            (Target::New, Way::Ask) => {
                col = col
                    .child(ui::muted(
                        "Say it in your own words. Your pet creates it with the automation tools and tells you what it made. For example: remind me to stretch every 45 minutes, tell me when CI fails on one of my PRs, or every weekday at 17:30 ask the pet to summarize what I changed today.",
                    ))
                    .child(labelled("What kind of automation do you want?", wide(&panel.request)));
            }
            (Target::New, Way::Form) => col = self.form_fields(col, cx),
        }
        let Panel::Editor(panel) = &self.panel else { return col };
        if panel.busy {
            col = col.child(ui::muted("Sending"));
        }
        if !panel.errors.is_empty() {
            let mut errors = div().flex().flex_col().gap_0p5();
            for line in &panel.errors {
                errors = errors.child(
                    div()
                        .text_xs()
                        .text_color(rgb(p.bad))
                        .whitespace_normal()
                        .child(SharedString::from(line.clone())),
                );
            }
            col = col.child(errors);
        }
        col
    }

    fn form_fields(&self, mut col: Stateful<Div>, cx: &mut Context<Self>) -> Stateful<Div> {
        let p = ui::palette();
        let Panel::Editor(panel) = &self.panel else { return col };
        let draft = &panel.draft;
        col = col.child(labelled("Name", wide(&panel.name)));
        let mut kinds = div().flex().gap_2();
        for (ix, kind) in Kind::ALL.into_iter().enumerate() {
            kinds = kinds.child(choice(("kind", ix), kind.label(), draft.kind == kind).on_click(cx.listener(
                move |this, _, _, cx| {
                    if let Panel::Editor(e) = &mut this.panel {
                        e.draft.kind = kind;
                    }
                    cx.notify();
                },
            )));
        }
        col = col.child(labelled("What it does", kinds));
        let input = match draft.kind {
            Kind::Reminder => &panel.message,
            Kind::Command => &panel.command,
            Kind::Prompt => &panel.prompt,
        };
        col = col.child(labelled(draft.kind.field_label(), wide(input)));
        if draft.kind.needs_approval() {
            col = col.child(ui::muted(
                "A command or prompt written from this app waits for Approve on the host before it runs.",
            ));
        }
        let mut schedules = div().flex().gap_2();
        for (ix, schedule) in Schedule::ALL.into_iter().enumerate() {
            schedules = schedules.child(choice(("schedule", ix), schedule.label(), draft.schedule == schedule).on_click(cx.listener(
                move |this, _, _, cx| {
                    if let Panel::Editor(e) = &mut this.panel {
                        e.draft.schedule = schedule;
                    }
                    cx.notify();
                },
            )));
        }
        col = col.child(labelled("When", schedules));
        match draft.schedule {
            Schedule::Every => {
                col = col
                    .child(labelled("Minutes between runs", wide(&panel.minutes)))
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap_3()
                            .child(ui::switch("keyboard-time", draft.keyboard_time, true).on_click(cx.listener(
                                |this, _, _, cx| {
                                    if let Panel::Editor(e) = &mut this.panel {
                                        e.draft.keyboard_time = !e.draft.keyboard_time;
                                    }
                                    cx.notify();
                                },
                            )))
                            .child(div().text_sm().child("Count only the time you are at the keyboard")),
                    );
            }
            Schedule::Daily => {
                let mut days = div().flex().flex_wrap().gap_1p5();
                for (ix, (_, label)) in WEEKDAYS.iter().enumerate() {
                    days = days.child(choice(("day", ix), label, draft.weekdays[ix]).on_click(cx.listener(
                        move |this, _, _, cx| {
                            if let Panel::Editor(e) = &mut this.panel {
                                e.draft.weekdays[ix] = !e.draft.weekdays[ix];
                            }
                            cx.notify();
                        },
                    )));
                }
                col = col
                    .child(labelled("Times of day, separated by commas", wide(&panel.times)))
                    .child(labelled("On", days))
                    .child(ui::muted("With no day chosen it runs every day."));
            }
            Schedule::Once => {
                col = col.child(labelled("Date and time on the host's clock", wide(&panel.at)));
            }
        }
        col.child(
            div()
                .flex()
                .items_center()
                .gap_3()
                .child(ui::switch("enabled", draft.enabled, true).on_click(cx.listener(|this, _, _, cx| {
                    if let Panel::Editor(e) = &mut this.panel {
                        e.draft.enabled = !e.draft.enabled;
                    }
                    cx.notify();
                })))
                .child(div().text_sm().text_color(rgb(p.text)).child("Turn it on when it is created")),
        )
    }
}
