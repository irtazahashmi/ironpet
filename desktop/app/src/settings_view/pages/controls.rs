//! The rows and actions that more than one Settings tab uses: switches, steppers, text rows, the agent and menu pickers, and saving a value.

use gpui::{div, prelude::*, px, Context, Div, Entity, SharedString, Stateful};
use ironpet_shell_core::settings_form::{self, stepper_label};

use super::{Effect, SettingsView, TextInput, framed, glyph, id, line, muted, stepper};
use crate::ui;

impl SettingsView {
    pub(super) fn pet_name(&self) -> String {
        self.model
            .pets()
            .iter()
            .find(|p| p.selected)
            .map_or_else(|| "The pet".to_string(), |p| p.name.clone())
    }

    /// A page that has not heard from the host yet says so.
    pub(super) fn waiting(&self) -> Option<Vec<Div>> {
        (!self.pages.form.loaded() && self.pages.form.error().is_none())
            .then(|| vec![muted("Loading\u{2026}")])
    }

    pub(super) fn toggle_row(&self, key: &'static str, cx: &mut Context<Self>) -> Div {
        let field = settings_form::find(key).expect("a key of the table");
        let enabled = self.pages.form.is_enabled(key);
        let mut switch = ui::switch(id("switch", key), self.pages.form.bool(key), enabled);
        if enabled {
            switch = switch.on_click(cx.listener(move |this, _, _, cx| this.toggle(key, cx)));
        }
        line(field.label, field.inline_help(), switch)
    }

    pub(super) fn stepper_row(&self, key: &'static str, cx: &mut Context<Self>) -> Div {
        let enabled = self.pages.form.is_enabled(key);
        let value = self.pages.form.int(key).unwrap_or(0);
        let up = cx.listener(move |this, _, _, cx| this.step(key, true, cx));
        let down = cx.listener(move |this, _, _, cx| this.step(key, false, cx));
        line(stepper_label(key, value), settings_form::find(key).and_then(|f| f.inline_help()), stepper(id("stepper", key), enabled, up, down))
    }

    /// A text field of a setting. It saves on Enter and when the field loses focus, with no button.
    pub(super) fn text_row(&self, key: &'static str, input: &Entity<TextInput>, enabled: bool, _cx: &mut Context<Self>) -> Div {
        let field = settings_form::find(key).expect("a key of the table");
        line(
            field.label,
            field.inline_help(),
            div().w(px(280.0)).opacity(if enabled { 1.0 } else { 0.4 }).child(framed(input.clone())),
        )
    }

    /// The harnesses of the host as a pop-up menu. Memory also offers the chat's own.
    pub(super) fn agent_row(&self, key: &'static str, same_as_chat: bool, cx: &mut Context<Self>) -> Div {
        let field = settings_form::find(key).expect("a key of the table");
        let enabled = self.pages.form.is_enabled(key);
        let current = self.pages.form.text(key).map(str::to_string);
        let mut options: Vec<(String, String)> = Vec::new();
        if same_as_chat {
            let label = if key == "replyDraft.agent" { "Same as the chat" } else { "Same as the chat (recommended)" };
            options.push((String::new(), label.into()));
        }
        let mut agents: Vec<(String, String)> =
            self.model.agents().iter().map(|a| (a.id.clone(), a.name.clone())).collect();
        // The saved harness shows even when this host does not list it, so the row never looks empty.
        if let Some(saved) = &current {
            if !agents.iter().any(|(id, _)| id == saved) {
                agents.push((saved.clone(), saved.clone()));
            }
        }
        options.extend(agents);
        let chosen = current.clone().unwrap_or_default();
        let control = self.select(
            id("select", key),
            &chosen,
            options,
            enabled,
            cx,
            move |this, value, cx| {
                let agent = (!value.is_empty()).then_some(value);
                if key == "replyDraft.agent" {
                    this.choose_reply_agent(agent, cx);
                } else {
                    this.choose_agent(key, agent, cx);
                }
            },
        );
        line(field.label, None, control)
    }

    /// A pop-up menu: the chosen entry with up and down arrows, and the entries in a list under it while it is open. `options` are
    /// `(value, label)`, and `pick` gets the value of the one pressed.
    pub(super) fn select(
        &self,
        key: SharedString,
        chosen: &str,
        options: Vec<(String, String)>,
        enabled: bool,
        cx: &mut Context<Self>,
        pick: impl Fn(&mut Self, String, &mut Context<Self>) + 'static,
    ) -> Div {
        let p = ui::palette();
        let label = options
            .iter()
            .find(|(value, _)| value == chosen)
            .map(|(_, label)| label.clone())
            .unwrap_or_else(|| chosen.to_string());
        let trigger = self.menu_trigger(&key, enabled, cx).child(label).child(glyph("icons/chevron-updown.svg", 11.0, p.muted));
        self.popup(key, trigger, chosen, options, cx, pick)
    }

    /// The pressable part of a pop-up menu: it opens and closes the list of `key`.
    pub(super) fn menu_trigger(&self, key: &SharedString, enabled: bool, cx: &mut Context<Self>) -> Stateful<Div> {
        let toggle_key = key.clone();
        div()
            .id(key.clone())
            .flex()
            .items_center()
            .gap_2()
            .justify_end()
            .text_size(crate::ui::tpx(12.0))
            .font_weight(gpui::FontWeight::SEMIBOLD)
            .opacity(if enabled { 1.0 } else { 0.4 })
            .when(enabled, |t| {
                t.cursor_pointer().on_click(cx.listener(move |this, _, window, cx| {
                    this.menu = if this.menu.as_ref() == Some(&toggle_key) { None } else { Some(toggle_key.clone()) };
                    // The keyboard focus goes into the page, so Esc reaches it and closes the list.
                    window.focus(&this.menu_focus, cx);
                    cx.notify();
                }))
            })
    }

    /// The trigger with the list of entries under it while its menu is open.
    pub(super) fn popup(
        &self,
        key: SharedString,
        trigger: Stateful<Div>,
        chosen: &str,
        options: Vec<(String, String)>,
        cx: &mut Context<Self>,
        pick: impl Fn(&mut Self, String, &mut Context<Self>) + 'static,
    ) -> Div {
        let p = ui::palette();
        let open = self.menu.as_ref() == Some(&key);
        let pick = std::rc::Rc::new(pick);
        let panel = open.then(|| {
            let list_id = SharedString::from(format!("{key}-list"));
            let mut list = div()
                .id(list_id.clone())
                .debug_selector({
                    let list_id = list_id.to_string();
                    move || list_id.clone()
                })
                .min_w(px(200.0))
                .p_1()
                .rounded(px(8.0))
                .bg(ui::popover_bg())
                .border_1()
                .border_color(ui::popover_edge())
                .shadow_md()
                .flex()
                .flex_col();
            for (ix, (value, text)) in options.into_iter().enumerate() {
                let picked = value == chosen;
                let pick = pick.clone();
                list = list.child(
                    div()
                        .id(SharedString::from(format!("{key}-{ix}")))
                        .h(px(26.0))
                        .px_2()
                        .flex()
                        .items_center()
                        .gap_2()
                        .rounded_md()
                        .text_size(crate::ui::tpx(13.0))
                        .cursor_pointer()
                        .hover(|s| s.bg(crate::ui::hover_fill()))
                        .child(div().w(px(12.0)).when(picked, |c| c.child(glyph("icons/check.svg", 11.0, p.text))))
                        .child(SharedString::from(text))
                        .on_click(cx.listener(move |this, _, _, cx| {
                            this.menu = None;
                            pick(this, value.clone(), cx);
                            cx.notify();
                        })),
                );
            }
            list.into_any_element()
        });
        let view = cx.entity().downgrade();
        ui::dropdown(SharedString::from(format!("{key}-overlay")), trigger, ui::Edge::Right, panel, move |_, app| {
            let _ = view.update(app, |this, cx| {
                this.menu = None;
                cx.notify();
            });
        })
        .flex()
        .justify_end()
    }

    pub(in crate::settings_view) fn toggle(&mut self, key: &'static str, cx: &mut Context<Self>) {
        self.local_error = None;
        // Turning Screen capture or Desktop control on asks macOS now, while the person is at the page. The value is read before the
        // write, which runs on another context. Each ask happens once per run of the app and only while not allowed.
        let asks = ironpet_shell_core::desktop_agent_settings::permission_asks(key, !self.pages.form.bool(key));
        let service = ironpet_shell_core::device_tools::service::global();
        for ask in asks {
            service.ask_for(*ask);
        }
        self.run_pages(cx, move |pages, client| {
            pages.form.toggle(client, key);
            Effect::None
        });
    }

    pub(super) fn step(&mut self, key: &'static str, up: bool, cx: &mut Context<Self>) {
        self.local_error = None;
        self.run_pages(cx, move |pages, client| {
            pages.form.step(client, key, up);
            Effect::None
        });
    }

    pub(super) fn save_text(&mut self, key: &'static str, cx: &mut Context<Self>) {
        let input = match key {
            "voice.baseUrl" => &self.inputs.voice_url.input,
            "voice.model" => &self.inputs.voice_model.input,
            "speech.model" => &self.inputs.speech_model.input,
            "speech.voice" => &self.inputs.speech_voice.input,
            "remote.machineName" => &self.inputs.machine_name.input,
            "memory.reflectModel" => &self.inputs.reflect_model.input,
            "meetings.summaryModel" => &self.inputs.summary_model.input,
            "nudges.workHours.start" => &self.inputs.work_start.input,
            "nudges.workHours.end" => &self.inputs.work_end.input,
            _ => return,
        };
        let text = input.read(cx).text().to_string();
        // A field that lost focus without a change sends nothing.
        if self.pages.form.text(key).unwrap_or("") == text.trim() {
            return;
        }
        self.run_pages(cx, move |pages, client| {
            pages.form.set_text(client, key, &text);
            Effect::None
        });
    }

    /// The names typed for the reply drafts. Saves on Enter and when the field loses focus, and only when the list changed.
    pub(super) fn save_names(&mut self, cx: &mut Context<Self>) {
        let text = self.inputs.my_names.input.read(cx).text().to_string();
        self.run_pages(cx, move |pages, client| {
            pages.form.set_names(client, &text);
            Effect::None
        });
    }

    /// The chat's agent: the one marked in use, or Claude Code when the host lists none.
    pub(in crate::settings_view) fn chat_agent(&self) -> String {
        self.model.agents().iter().find(|a| a.current).map_or_else(|| "claude".to_string(), |a| a.id.clone())
    }

    /// Chooses the reply draft agent and reads its models. The chat keeps its own agent.
    fn choose_reply_agent(&mut self, agent: Option<String>, cx: &mut Context<Self>) {
        let chat_agent = self.chat_agent();
        self.run_pages(cx, move |pages, client| {
            pages.set_reply_agent(client, agent.as_deref(), &chat_agent);
            Effect::None
        });
    }

    /// A number typed into a field: the paste limits. It saves on Enter and when the field loses focus.
    pub(in crate::settings_view) fn save_number(&mut self, key: &'static str, cx: &mut Context<Self>) {
        let input = match key {
            "chat.pasteAttachmentChars" => &self.inputs.paste_chars.input,
            _ => &self.inputs.paste_lines.input,
        };
        let text = input.read(cx).text().to_string();
        self.run_pages(cx, move |pages, client| {
            pages.form.set_number(client, key, &text);
            Effect::None
        });
    }

    pub(in crate::settings_view) fn choose_agent(&mut self, key: &'static str, agent: Option<String>, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.form.set_agent(client, key, agent.as_deref());
            Effect::None
        });
    }
}
