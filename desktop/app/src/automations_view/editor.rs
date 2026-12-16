//! The panels of the automations screen that replace the list: the New automation form, the JSON editor behind Edit, and the read-only
//! "Show JSON" view. The model, the checks and the request bodies are in `shell-core/src/automation_editor.rs`.

use gpui::{div, prelude::*, px, rgb, ClipboardItem, Context, Div, Entity, SharedString, Stateful};
use ironpet_shell_core::automation_editor::{self as editor, AutomationFile, EditorHost, FileAction, OpenCommand};

use super::AutomationsView;
use crate::text_input::TextInput;
use crate::ui;

/// What an open panel is for.
pub(super) enum Target {
    New,
    /// The automation with this id and name, and the definition as it was when the editor opened.
    Edit { id: String, name: String, original: Option<String> },
}

pub(super) struct EditorPanel {
    pub(super) target: Target,
    json: Entity<TextInput>,
    /// The host's lines, or the editor's own, under the text.
    pub(super) errors: Vec<String>,
    pub(super) busy: bool,
}

impl EditorPanel {
    pub(super) fn new(target: Target, cx: &mut Context<AutomationsView>) -> Self {
        let json = cx.new(|cx| TextInput::multiline("{ }", cx));
        cx.observe(&json, |_, _, cx| cx.notify()).detach();
        Self { target, json, errors: Vec::new(), busy: false }
    }

    pub(super) fn set_json(&mut self, text: &str, cx: &mut Context<AutomationsView>) {
        self.json.update(cx, |i, cx| i.set_text(text, cx));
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
        let mut panel = EditorPanel::new(Target::New, cx);
        panel.set_json(editor::NEW_TEMPLATE, cx);
        self.panel = Panel::Editor(Box::new(panel));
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
        let edited = panel.json.read(cx).text().to_string();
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
            move |client| match &edit {
                Some((id, original)) => editor::save_edit(client, id, original, &edited),
                None => editor::create_json(client, &edited),
            },
            move |this, result, cx| match result {
                Ok(()) => {
                    this.notice = Some(if is_edit {
                        "Saved. A command or prompt you changed waits for Approve on the host.".to_string()
                    } else {
                        "Created. A command or prompt waits for Approve on the host.".to_string()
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
    pub fn preview_logs(&mut self) {
        self.logs = true;
        self.log_only = None;
    }

    /// Opens the JSON view with text, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_json(&mut self, text: &str, cx: &mut Context<Self>) {
        let view = cx.new(|cx| TextInput::multiline("", cx));
        view.update(cx, |i, cx| i.set_text(text, cx));
        self.panel = Panel::Json(JsonPanel { view, loaded: true, error: None, copied: false });
    }

    /// Opens the New automation sheet with its template and the host's lines, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_new(&mut self, errors: Vec<String>, cx: &mut Context<Self>) {
        let mut panel = EditorPanel::new(Target::New, cx);
        panel.set_json(editor::NEW_TEMPLATE, cx);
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
                Target::New => ("New automation".into(), Some(("Save", e.busy))),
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
            .bg(crate::ui::card_fill())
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
                    .child(ui::framed(panel.view.clone()).font_family(crate::chat_view::MONO).text_xs()),
            )
    }

    fn editor_body(&mut self, cx: &mut Context<Self>) -> Stateful<Div> {
        let _ = cx;
        let p = ui::palette();
        let Panel::Editor(panel) = &self.panel else { return div().id("editor-body") };
        let loaded = !matches!(&panel.target, Target::Edit { original: None, .. });
        let mut col = div()
            .id("editor-body")
            .flex_1()
            .min_h(px(0.0))
            .overflow_y_scroll()
            .flex()
            .flex_col()
            .gap_2()
            .child(ui::muted(
                "The automation as JSON. Fields are described in automations.schema.json next to automations.json. A removed key is removed from the automation. A command, script or prompt you add or change waits for Approve on the host.",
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
            .child(if loaded {
                wide(&panel.json).font_family(crate::chat_view::MONO).text_xs()
            } else {
                div().child(ui::muted("Loading the definition"))
            });
        if panel.busy {
            col = col.child(ui::muted("Sending"));
        }
        if !panel.errors.is_empty() {
            let mut errors = div().flex().flex_col().gap_0p5();
            for line in &panel.errors {
                errors = errors.child(
                    div().text_xs().text_color(rgb(p.bad)).whitespace_normal().child(SharedString::from(line.clone())),
                );
            }
            col = col.child(errors);
        }
        col
    }
}
