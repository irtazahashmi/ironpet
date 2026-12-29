//! Settings, API keys, and the drop-down of saved keys that Voice, Connect apps and Integrations use. The model and every text are in
//! `ironpet_shell_core::api_keys`, which follows the Mac's `APIKeysSettings` and `APIKeyPicker`. This file draws them and wires the
//! clicks. A key's value goes from a masked field to the server and is cleared. Neither the model nor the screen keeps it.

use gpui::{div, prelude::*, px, rgb, Context, Div, Entity};
use ironpet_shell_core::api_keys::{self, Form};
use ironpet_shell_core::pages::PagesModel;

use super::{button, framed, group, id, line, muted, stacked, text_line};
use crate::settings_view::{Effect, Field, SettingsView};
use crate::text_input::{InputEvent, TextInput};
use crate::ui;

/// The fields of the inline forms. One form is open at a time, so Add and Replace share the value field.
pub(in crate::settings_view) struct ApiKeyInputs {
    title: Entity<TextInput>,
    value: Entity<TextInput>,
}

impl ApiKeyInputs {
    pub(in crate::settings_view) fn new(cx: &mut Context<SettingsView>) -> Self {
        let title = cx.new(|cx| TextInput::new("For example, OpenAI work", cx));
        let value = cx.new(|cx| TextInput::masked("Paste the key", cx));
        // Enter in a field sends the form, as its Save button does.
        for input in [&title, &value] {
            cx.subscribe(input, |this, _, _: &InputEvent, cx| this.send_key_form(cx)).detach();
        }
        Self { title, value }
    }
}

/// Reads again what the keys changed: the voice key's state, the Composio account and the Telegram bot.
fn refresh_users(pages: &mut PagesModel, client: &dyn ironpet_shell_core::pages::PagesHost) {
    pages.form.load(client);
    pages.connections.load(client, false);
    pages.telegram.load(client);
}

impl SettingsView {
    // MARK: Actions

    /// Empties the title and value fields, once a key went to the server.
    pub(in crate::settings_view) fn clear_api_key_inputs(&mut self, cx: &mut Context<Self>) {
        self.inputs.api_keys.title.update(cx, |i, cx| i.set_text("", cx));
        self.inputs.api_keys.value.update(cx, |i, cx| i.set_text("", cx));
    }

    fn open_key_form(&mut self, form: Form, cx: &mut Context<Self>) {
        let title = match &form {
            Form::Rename { id } => self.pages.api_keys.title_of(id).unwrap_or("").to_string(),
            _ => String::new(),
        };
        match &form {
            Form::Add { feature } => self.pages.api_keys.open_add(feature.as_deref()),
            Form::Replace { id } => self.pages.api_keys.open_replace(id),
            Form::Rename { id } => self.pages.api_keys.open_rename(id),
            Form::ConfirmRemove { id } => self.pages.api_keys.press_remove(id),
            Form::None => self.pages.api_keys.cancel_form(),
        }
        self.inputs.api_keys.title.update(cx, |i, cx| i.set_text(&title, cx));
        self.inputs.api_keys.value.update(cx, |i, cx| i.set_text("", cx));
        cx.notify();
    }

    fn cancel_key_form(&mut self, cx: &mut Context<Self>) {
        self.open_key_form(Form::None, cx);
    }

    /// Save of the open Add, Replace or Rename form.
    fn send_key_form(&mut self, cx: &mut Context<Self>) {
        let title = self.inputs.api_keys.title.read(cx).text().to_string();
        let value = self.inputs.api_keys.value.read(cx).text().to_string();
        let form = self.pages.api_keys.form().clone();
        self.run_pages(cx, move |pages, client| {
            let saved = match form {
                Form::Add { .. } => pages.api_keys.add(client, &title, &value),
                Form::Replace { .. } => pages.api_keys.replace(client, &value),
                Form::Rename { .. } => pages.api_keys.rename(client, &title),
                Form::ConfirmRemove { .. } | Form::None => false,
            };
            if !saved {
                return Effect::None;
            }
            refresh_users(pages, client);
            Effect::Clear(Field::ApiKeyForm)
        });
    }

    fn confirm_key_removal(&mut self, cx: &mut Context<Self>) {
        self.run_pages(cx, |pages, client| {
            if pages.api_keys.confirm_remove(client) {
                refresh_users(pages, client);
            }
            Effect::None
        });
    }

    /// A pick in a feature's drop-down. "Add new key…" opens the form under the drop-down and changes nothing yet.
    fn pick_api_key(&mut self, feature: &'static str, value: String, cx: &mut Context<Self>) {
        if value == api_keys::ADD_TAG {
            self.open_key_form(Form::Add { feature: Some(feature.to_string()) }, cx);
            return;
        }
        self.run_pages(cx, move |pages, client| {
            if pages.api_keys.pick(client, feature, &value) {
                refresh_users(pages, client);
            }
            Effect::None
        });
    }

    // MARK: Drawing

    /// The page: every saved key with the features that use it, Add key, and the computer that keeps them.
    pub(in crate::settings_view) fn api_keys_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        let p = ui::palette();
        let model = &self.pages.api_keys;
        if let Some(reason) = model.reason() {
            return vec![group(Some("API keys"), vec![text_line(reason)], None)];
        }
        if !model.supported() {
            let text = model.error().map(str::to_string).unwrap_or_else(|| "Reading the saved keys…".to_string());
            return vec![group(Some("API keys"), vec![text_line(text)], None)];
        }
        let mut rows: Vec<Div> = Vec::new();
        if let Some(text) = model.empty_text() {
            rows.push(div().py_2().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child(text));
        }
        for row in model.rows() {
            let (replace, rename, remove) = (row.id.clone(), row.id.clone(), row.id.clone());
            let mut item = div()
                .flex()
                .flex_col()
                .gap_1()
                .py_2()
                .child(div().text_size(crate::ui::tpx(13.0)).font_weight(gpui::FontWeight::MEDIUM).child(row.title.clone()))
                .child(muted(api_keys::usage(row)))
                .child(
                    div()
                        .flex()
                        .gap_2()
                        .pt_1()
                        .child(button(id("apikey-replace", &row.id), "Replace…", p.text).on_click(cx.listener(move |this, _, _, cx| {
                            this.open_key_form(Form::Replace { id: replace.clone() }, cx)
                        })))
                        .child(button(id("apikey-rename", &row.id), "Rename…", p.text).on_click(cx.listener(move |this, _, _, cx| {
                            this.open_key_form(Form::Rename { id: rename.clone() }, cx)
                        })))
                        .child(button(id("apikey-remove", &row.id), "Remove", p.bad).on_click(cx.listener(move |this, _, _, cx| {
                            this.open_key_form(Form::ConfirmRemove { id: remove.clone() }, cx)
                        }))),
                );
            match model.form() {
                Form::Replace { id: open } if open == &row.id => {
                    item = item.child(self.key_form(
                        &format!("Replace \"{}\"", row.title),
                        vec![stacked("New key", None, framed(self.inputs.api_keys.value.clone()))],
                        Some(api_keys::REPLACE_NOTE),
                        "Replace",
                        cx,
                    ))
                }
                Form::Rename { id: open } if open == &row.id => {
                    item = item.child(self.key_form(
                        "Rename key",
                        vec![stacked("Title", None, framed(self.inputs.api_keys.title.clone()))],
                        None,
                        "Rename",
                        cx,
                    ))
                }
                Form::ConfirmRemove { id: open } if open == &row.id => item = item.child(self.removal_card(cx)),
                _ => {}
            }
            rows.push(item);
        }
        rows.push(
            div().py_2().flex().child(button("apikeys-add", "Add key…", p.accent).on_click(cx.listener(|this, _, _, cx| {
                this.open_key_form(Form::Add { feature: None }, cx)
            }))),
        );
        if matches!(model.form(), Form::Add { feature: None }) {
            rows.push(div().py_2().child(self.add_form(cx)));
        }
        vec![group(Some("API keys"), rows, Some(model.footer()))]
    }

    /// The inline question before a removal. It names the features that use the key and the server's computer.
    fn removal_card(&self, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let text = self.pages.api_keys.removal_text().unwrap_or_default();
        div()
            .flex()
            .flex_col()
            .gap_1p5()
            .p_2p5()
            .rounded_md()
            .bg(ui::card_fill())
            .child(div().text_size(crate::ui::tpx(12.0)).child(text))
            .child(
                div()
                    .flex()
                    .justify_end()
                    .gap_2()
                    .child(button("apikey-remove-cancel", "Cancel", p.text).on_click(cx.listener(|this, _, _, cx| this.cancel_key_form(cx))))
                    .child(button("apikey-remove-confirm", "Remove", p.bad).on_click(cx.listener(|this, _, _, cx| this.confirm_key_removal(cx)))),
            )
    }

    /// A card with its fields, its problem line, Cancel and the save button.
    fn key_form(&self, title: &str, fields: Vec<Div>, note: Option<&str>, save: &'static str, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let mut card = div()
            .flex()
            .flex_col()
            .gap_1p5()
            .p_2p5()
            .rounded_md()
            .bg(ui::card_fill())
            .child(div().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(title.to_string()))
            .children(fields);
        if let Some(problem) = self.pages.api_keys.error() {
            card = card.child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.bad)).child(problem.to_string()));
        }
        if let Some(note) = note {
            card = card.child(muted(note));
        }
        card.child(
            div()
                .flex()
                .justify_end()
                .gap_2()
                .child(button("apikey-form-cancel", "Cancel", p.text).on_click(cx.listener(|this, _, _, cx| this.cancel_key_form(cx))))
                .child(button("apikey-form-save", save, p.accent).on_click(cx.listener(|this, _, _, cx| this.send_key_form(cx)))),
        )
    }

    /// The Add form: a title and a masked key. With a feature the saved key is selected for it.
    fn add_form(&self, cx: &mut Context<Self>) -> Div {
        self.key_form(
            "Add new key",
            vec![
                stacked("Title", None, framed(self.inputs.api_keys.title.clone())),
                stacked("Key", None, framed(self.inputs.api_keys.value.clone())),
            ],
            Some(api_keys::ADD_NOTE),
            "Save",
            cx,
        )
    }

    /// The drop-down of one feature's key, or `None` while the server has no API keys list, so the page keeps its paste field.
    /// "Add new key…" opens the Add form under it.
    pub(in crate::settings_view) fn api_key_picker(&self, feature: &'static str, label: &'static str, cx: &mut Context<Self>) -> Option<Div> {
        let p = ui::palette();
        let picker = self.pages.api_keys.picker(feature)?;
        let control = self.select(id("select", &format!("apikey-{feature}")), &picker.chosen, picker.options, true, cx, move |this, value, cx| {
            this.pick_api_key(feature, value, cx)
        });
        let mut body = div().flex().flex_col().child(line(label, None, control));
        if self.pages.api_keys.adding_for(feature) {
            body = body.child(div().pb_2().child(self.add_form(cx)));
        } else if let Some(problem) = self.pages.api_keys.error() {
            body = body.child(div().pb_2().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.bad)).child(problem.to_string()));
        }
        Some(body)
    }
}
