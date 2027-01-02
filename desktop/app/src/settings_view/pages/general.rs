//! Settings, General: the pets and their details, the background, the reply draft and the chat options. The wording is in the
//! models of `ironpet_shell_core`; this file draws the rows and wires the clicks.

use std::sync::Arc;

use gpui::{div, prelude::*, px, rgb, Context, Div, Entity, SharedString};
use ironpet_shell_core::pages::PagesHost;
use ironpet_shell_core::reply_draft_settings;
use ironpet_shell_core::settings_form;
use ironpet_shell_core::desktop_settings::PetSize;
use ironpet_shell_core::theme::{TextSize, ThemeChoice};
use ironpet_shell_core::shortcuts::Shortcut;

use super::{Effect, OwnClick, SettingsView, TextInput, button, framed, glyph, group, id, line, muted, pill, pressable, remove_pet_title, stacked, system_notifications_label};
use crate::ui;

const PASTE_NOTE: &str = "Pasting more than either limit adds the text to the chat as a pasted-text.txt attachment. The pet still reads all of it. Characters: 500 to 100,000. Lines: 10 to 2,000.";
const REPLY_DRAFT_OLD_HOST: &str = "Reply draft settings need a newer ironpet on the host.";

/// The line under the reply draft rows. The account name that is always included is the Mac's or Windows' own.
fn reply_draft_note(platform: reply_draft_settings::Platform) -> String {
    let account = if platform == reply_draft_settings::Platform::Windows { "Windows" } else { "Mac" };
    format!("Without an agent, the active chat's agent writes the draft. Cheapest is Haiku for Claude Code and the agent's default for the others. Names in chat apps are how you appear in Slack, Teams and other chats, separated by commas. Reply drafts are always written as you. Your {account} account name is always included.")
}

const BACKGROUND_NOTE: &str = "Shown behind the messages. A custom image is copied into ~/.ironpet/backgrounds on the host and scaled to fill the panel.";

impl SettingsView {
    /// General: the pets, the chat background, the paste limits, the agent the chat uses and the app's own settings.
    pub(in crate::settings_view) fn general_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        let p = ui::palette();
        let model = &self.model;
        // A pet's page shows only that pet's own settings. The background, pasted text, agent and the rest are shared by every pet, so
        // they stay on the list.
        if let Some(id) = self.pet_open.as_deref().filter(|id| self.pages.pets.get(id).is_some()) {
            return vec![self.pet_details(id, cx)];
        }
        let mut sections = vec![self.pets_group(cx)];
        sections.push(self.background_group(cx));
        sections.push(group(
            Some("Pasted text"),
            vec![
                self.number_row("chat.pasteAttachmentChars", &self.inputs.paste_chars.input),
                self.number_row("chat.pasteAttachmentLines", &self.inputs.paste_lines.input),
            ],
            Some(PASTE_NOTE.to_string()),
        ));
        sections.extend(self.agent_setup_groups(cx));
        let mut agents = Vec::new();
        if model.agents().is_empty() {
            agents.push(muted("No supported agent CLI was found on this computer.").py_2());
        }
        for (ix, agent) in model.agents().iter().enumerate() {
            let agent_id = agent.id.clone();
            let (text, colour) = if agent.current {
                ("In use".to_string(), p.good)
            } else {
                (agent.state.label().to_string(), p.muted)
            };
            agents.push(pressable(
                ("agent", ix),
                line(agent.name.clone(), None, pill(text, colour)),
                cx.listener(move |this, _, _, cx| {
                    let id = agent_id.clone();
                    this.run(cx, move |model, client| model.choose_agent(client, &id));
                }),
            ));
        }
        sections.push(group(Some("Agent"), agents, Some("The agent the chat talks to. Pressing one makes it the chat's agent.".into())));
        let chosen = self.state.read(cx).theme;
        let themes: Vec<(String, String)> =
            ThemeChoice::ALL.iter().map(|t| (t.label().to_string(), t.label().to_string())).collect();
        let appearance = self.select(SharedString::from("select-appearance"), chosen.label(), themes, true, cx, |this, label, cx| {
            if let Some(choice) = ThemeChoice::ALL.into_iter().find(|t| t.label() == label) {
                this.set_theme(choice, cx);
            }
        });
        // Open chat, then the two screen pictures where this system offers them, then Copy version, as the Mac's General page.
        let platform = self.reply_platform;
        let mut shortcut_rows: Vec<Div> = [Shortcut::OpenChat, Shortcut::CaptureWindow, Shortcut::CaptureRegion, Shortcut::CopyVersion]
            .into_iter()
            .filter(|s| Shortcut::all_for(platform).contains(s))
            .map(|s| self.shortcut_link_row(s, cx))
            .collect();
        let mut shortcut_note = None;
        if reply_draft_settings::offered_on(platform) {
            shortcut_rows.push(self.shortcut_link_row(Shortcut::ReplyDraft, cx));
            shortcut_rows.extend(self.reply_draft_rows(cx));
            shortcut_note = Some(reply_draft_note(platform));
        } else if let Some(line) = reply_draft_settings::not_available_line(platform) {
            shortcut_rows.push(muted(line).py_2());
        }
        sections.push(group(Some("Shortcuts"), shortcut_rows, shortcut_note));
        let text_size = self.state.read(cx).text_size;
        let sizes: Vec<(String, String)> = TextSize::ALL.iter().map(|s| (s.label().to_string(), s.label().to_string())).collect();
        let text_size = self.select(SharedString::from("select-text-size"), text_size.label(), sizes, true, cx, |this, label, cx| {
            if let Some(size) = TextSize::ALL.into_iter().find(|s| s.label() == label) {
                this.state.update(cx, |state, cx| state.set_text_size(size, cx));
            }
        });
        let mut app = vec![
            line("Appearance", Some("System follows the operating system."), appearance),
            line("Text size", None, text_size),
            line(
                "Launch at login",
                None,
                ui::switch("launch-at-login", self.launch_at_login, true).on_click(cx.listener(|this, _, _, cx| this.toggle_login(cx))),
            ),
        ];
        // These settings are this computer's own: changing one sends nothing to the host, so two computers on one server can differ.
        let (auto_hide, pet_shown, pet_on_top, notifications_off) = {
            let state = self.state.read(cx);
            (state.auto_hide, state.pet_shown, state.pet_on_top, state.system_notifications_off.load(std::sync::atomic::Ordering::Relaxed))
        };
        if let Some(label) = system_notifications_label() {
            app.push(line(
                label,
                None,
                ui::switch("system-notifications", !notifications_off, true).on_click(cx.listener(move |this, _, _, cx| {
                    this.state.update(cx, |state, cx| state.set_system_notifications(notifications_off, cx));
                })),
            ));
        }
        app.push(line(
            "Auto-hide chat when not in focus",
            None,
            ui::switch("auto-hide", auto_hide, true).on_click(cx.listener(move |this, _, _, cx| {
                this.state.update(cx, |state, cx| state.set_auto_hide(!auto_hide, cx));
            })),
        ));
        app.push(line(
            "Show pet on screen",
            None,
            ui::switch("show-pet", pet_shown, true).on_click(cx.listener(move |this, _, _, cx| {
                this.state.update(cx, |state, cx| state.set_pet_shown(!pet_shown, cx));
            })),
        ));
        match crate::pet_frame::on_top_row(crate::pet_frame::Platform::current(), pet_shown) {
            crate::pet_frame::OnTopRow::Hidden => {}
            crate::pet_frame::OnTopRow::Disabled => app.push(line("Keep pet always on top", None, ui::switch("keep-pet-on-top", pet_on_top, false))),
            crate::pet_frame::OnTopRow::Enabled => app.push(line(
                "Keep pet always on top",
                None,
                ui::switch("keep-pet-on-top", pet_on_top, true).on_click(cx.listener(move |this, _, _, cx| {
                    this.state.update(cx, |state, cx| state.set_pet_on_top(!pet_on_top, cx));
                })),
            )),
        }
        let pet_size = self.state.read(cx).pet_size;
        let pet_sizes: Vec<(String, String)> = PetSize::ALL.iter().map(|s| (s.label().to_string(), s.label().to_string())).collect();
        let pet_size_select = self.select(SharedString::from("select-pet-size"), pet_size.label(), pet_sizes, pet_shown, cx, |this, label, cx| {
            if let Some(size) = PetSize::ALL.into_iter().find(|s| s.label() == label) {
                this.state.update(cx, |state, cx| state.set_pet_size(size, cx));
            }
        });
        app.push(line("Pet size", None, pet_size_select));
        app.push(self.toggle_row("welcomeBack.enabled", cx));
        sections.push(group(Some("App"), app, Some(self.welcome_back_note())));
        sections.push(self.updates_group(cx));
        sections.push(self.skills_group(cx));
        sections.extend(self.sessions_groups(cx));
        sections.push(
            div().flex().justify_end().child(
                button("open-config", "Open config.json", p.text)
                    .on_click(cx.listener(|this, _, _, cx| this.open_config(cx))),
            ),
        );
        sections
    }

    fn welcome_back_note(&self) -> String {
        let minutes = self.pages.form.int("reminders.idleResetMinutes").unwrap_or(5);
        format!(
            "When you come back after {minutes} minute{} away, {} sums up what happened in one bubble instead of the ones you missed. Built from what ironpet already knows on the host. The away time is set under Settings, Automations.",
            if minutes == 1 { "" } else { "s" },
            self.pet_name()
        )
    }

    /// A whole number in a field on the right, which saves on Enter and when the field loses focus.
    fn number_row(&self, key: &'static str, input: &Entity<TextInput>) -> Div {
        let field = settings_form::find(key).expect("a key of the table");
        line(field.label, None, div().w(px(90.0)).child(framed(input.clone())))
    }

    /// The list of pets with a switch and a Remove button each, and Add pet.
    fn pets_group(&self, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let pets = &self.pages.pets;
        let mut rows = Vec::new();
        for record in pets.records() {
            let open_id = record.id.clone();
            let switch_id = record.id.clone();
            let remove_id = record.id.clone();
            let on = record.enabled;
            let number = record.number;
            let harness = self
                .model
                .agents()
                .iter()
                .find(|a| a.id == record.agent_cli)
                .map(|a| a.name.clone())
                .unwrap_or_else(|| record.agent_cli.clone());
            let name = if record.is_first() {
                self.pages.form.text("pet.name").unwrap_or(&record.name).to_string()
            } else {
                record.name.clone()
            };
            let can_remove = pets.can_remove(&record.id);
            // The trash button asks in a dialog. A pet that cannot be removed still takes the click, so the row does not open.
            let trash = div()
                .id(("pet-remove", record.number as usize))
                .debug_selector(move || format!("pet-remove-{number}"))
                .flex()
                .items_center()
                .px_1()
                .h(px(22.0))
                .rounded_md()
                .child(glyph("icons/trash.svg", 14.0, p.muted))
                .opacity(if can_remove { 1.0 } else { 0.3 })
                .when(can_remove, |c| c.cursor_pointer())
                .on_own_click(cx.listener(move |this, _, _, cx| {
                    if can_remove {
                        this.ask_remove_pet(remove_id.clone(), cx);
                    }
                }));
            let mut right = div().flex().items_center().gap_3().child(glyph("icons/chevron-right.svg", 11.0, p.muted));
            if !record.is_first() {
                right = right.child(
                    ui::switch(("pet-on", record.number as usize), on, true)
                        .debug_selector(move || format!("pet-on-{number}"))
                        .on_own_click(cx.listener(move |this, _, _, cx| this.set_pet_field(switch_id.clone(), serde_json::json!({ "enabled": !on }), cx))),
                );
            }
            right = right.child(trash);
            rows.push(div().child(
                div()
                    .id(("pet-row", record.number as usize))
                    .debug_selector(move || format!("pet-row-{number}"))
                    .flex()
                    .items_center()
                    .gap_3()
                    .py_2()
                    .cursor_pointer()
                    .on_click(cx.listener(move |this, _, _, cx| this.open_pet(open_id.clone(), cx)))
                    .child(
                        div()
                            .w(px(32.0))
                            .h(px(35.0))
                            .flex_none()
                            .children(self.thumb_of.get(&record.id).and_then(|h| self.thumbs.get(h)).map(Arc::clone).map(|t| gpui::img(t).w(px(32.0)).h(px(35.0)))),
                    )
                    .child(
                        div()
                            .flex_1()
                            .min_w(px(0.0))
                            .flex()
                            .flex_col()
                            .child(div().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::MEDIUM).child(name))
                            .child(muted(harness)),
                    )
                    .child(right),
            ));
        }
        if rows.is_empty() {
            rows.push(muted(if pets.loaded() { "No pets." } else { "Loading\u{2026}" }).py_2());
        }
        rows.push(div().py_2().child(div().child(button("add-pet", "Add pet", p.text).on_click(cx.listener(|this, _, _, cx| this.add_pet(cx))))));
        group(Some("Pets"), rows, Some(ironpet_shell_core::pet_records::PETS_NOTE.to_string()))
    }

    /// The dialog that asks before a pet is removed, as the Mac's alert does: the pet's name in the title, Cancel and a red Remove.
    pub(in crate::settings_view) fn remove_pet_card(&self, id: &str, cx: &mut Context<Self>) -> Option<Div> {
        let p = ui::palette();
        let record = self.pages.pets.get(id)?;
        let remove_id = id.to_string();
        Some(
            div()
                .flex()
                .flex_col()
                .gap_3()
                .child(div().text_size(crate::ui::tpx(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(remove_pet_title(&record.name)))
                .child(muted("Its chats and automations stay on disk but are no longer listed."))
                .child(
                    div()
                        .flex()
                        .justify_end()
                        .gap_2()
                        .child(ui::dialog_text_button("remove-pet-cancel", "Cancel", p.text).debug_selector(|| "remove-pet-cancel".to_string()).on_own_click(cx.listener(|this, _, _, cx| {
                            this.pet_confirm = None;
                            cx.notify();
                        })))
                        .child(
                            ui::dialog_text_button("remove-pet-confirm", "Remove", p.bad)
                                .debug_selector(|| "remove-pet-confirm".to_string())
                                .on_own_click(cx.listener(move |this, _, _, cx| this.remove_pet(remove_id.clone(), cx))),
                        ),
                ),
        )
    }

    /// One pet's name, image, harness, model and instructions. The harness and the image apply at once, the rest on Enter, on Done and
    /// when a field loses focus.
    fn pet_details(&self, id: &str, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let record = self.pages.pets.get(id).cloned().expect("an open pet");
        let mut agents: Vec<(String, String)> = self.model.agents().iter().map(|a| (a.id.clone(), a.name.clone())).collect();
        if !agents.iter().any(|(a, _)| *a == record.agent_cli) {
            agents.push((record.agent_cli.clone(), record.agent_cli.clone()));
        }
        let harness_id = record.id.clone();
        let harness = self.select(
            SharedString::from("select-pet-harness"),
            &record.agent_cli,
            agents,
            true,
            cx,
            move |this, value, cx| this.set_pet_field(harness_id.clone(), serde_json::json!({ "agentCli": value }), cx),
        );
        let back = div()
            .id("pet-back")
            .flex()
            .items_center()
            .gap_1()
            .text_size(crate::ui::tpx(12.0))
            .text_color(rgb(p.muted))
            .cursor_pointer()
            .on_click(cx.listener(|this, _, _, cx| this.close_pet(cx)))
            .child(glyph("icons/chevron-left.svg", 12.0, p.muted))
            .child("Pets");
        div()
            .flex()
            .flex_col()
            .gap_2()
            .child(back)
            .child(self.pet_image_group(&record, cx))
            .child(group(
                None,
                vec![
                    line("Name", None, div().w(px(280.0)).child(framed(self.inputs.pet_name.clone()))),
                    line("Harness", None, harness),
                    line("Model", None, div().w(px(280.0)).child(framed(self.inputs.pet_model.clone()))),
                    stacked("Instructions", None, framed(self.inputs.pet_instructions.clone()).min_h(px(90.0))),
                ],
                None,
            ))
            .child(div().flex().justify_end().child(button("pet-done", "Done", p.text).debug_selector(|| "pet-done".to_string()).on_click(cx.listener(|this, _, _, cx| this.close_pet(cx)))))
    }

    /// The chat background: Default, the built-ins and a picture of the person's own.
    fn background_group(&self, cx: &mut Context<Self>) -> Div {
        use ironpet_shell_core::background::{BUILT_INS, CUSTOM_ID, DEFAULT_ID};
        let p = ui::palette();
        let current = self.pages.form.text("chat.background").unwrap_or(DEFAULT_ID).to_string();
        let mode = ui::mode();
        let mut tiles: Vec<(String, String)> = vec![(DEFAULT_ID.into(), "Default".into())];
        tiles.extend(BUILT_INS.iter().map(|b| (b.id.to_string(), b.name.to_string())));
        tiles.push((CUSTOM_ID.into(), "Custom image\u{2026}".into()));
        let mut grid = div().flex().flex_wrap().gap_3().py_3().debug_selector(|| "chat-background".to_string());
        for (ix, (tile_id, title)) in tiles.into_iter().enumerate() {
            let selected = current == tile_id;
            let picked = tile_id.clone();
            let swatch = div()
                .relative()
                .w(px(76.0))
                .h(px(52.0))
                .rounded(px(8.0))
                .overflow_hidden()
                .border(px(if selected { 2.5 } else { 1.0 }))
                .border_color(if selected { rgb(p.accent) } else { ui::divider() })
                .bg(crate::ui::field_fill())
                .when(tile_id != CUSTOM_ID && tile_id != DEFAULT_ID, |c| c.child(crate::backdrop::backdrop_scaled(&tile_id, mode, 0.45)))
                .when(tile_id == CUSTOM_ID, |c| {
                    c.flex().items_center().justify_center().child(glyph("icons/image-plus.svg", 18.0, p.muted))
                });
            grid = grid.child(
                div()
                    .id(("background", ix))
                    .flex()
                    .flex_col()
                    .items_center()
                    .gap_1()
                    .cursor_pointer()
                    .on_click(cx.listener(move |this, _, _, cx| this.choose_background(picked.clone(), cx)))
                    .child(swatch)
                    .child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(if selected { p.text } else { p.muted })).child(SharedString::from(title))),
            );
        }
        group(Some("Chat background"), vec![grid], Some(BACKGROUND_NOTE.to_string()))
    }

    /// Who writes reply drafts: the agent chosen, else the chat's. The model menu lists this agent's models.
    fn reply_agent(&self) -> String {
        self.pages.form.text("replyDraft.agent").map_or_else(|| self.chat_agent(), str::to_string)
    }

    /// The agent and model rows and the names field of the reply draft, or the line that says the host is too old.
    fn reply_draft_rows(&self, cx: &mut Context<Self>) -> Vec<Div> {
        if !self.pages.form.has_reply_draft() {
            return vec![muted(REPLY_DRAFT_OLD_HOST).py_2()];
        }
        let agent = self.reply_agent();
        let fetched = self.pages.reply_models.get(&agent).map(Vec::as_slice).unwrap_or_default();
        let saved = self.pages.form.text("replyDraft.model");
        let options = reply_draft_settings::model_options(&agent, fetched, saved);
        let model_field = settings_form::find("replyDraft.model").expect("a key of the table");
        let model = line(
            model_field.label,
            None,
            self.select(id("select", "replyDraft.model"), saved.unwrap_or(""), options, true, cx, |this, value, cx| {
                this.run_pages(cx, move |pages, client| {
                    pages.form.set_text(client, "replyDraft.model", &value);
                    Effect::None
                });
            }),
        );
        vec![self.agent_row("replyDraft.agent", true, cx), model, self.names_row()]
    }

    fn names_row(&self) -> Div {
        let field = settings_form::find("replyDraft.myNames").expect("a key of the table");
        line(field.label, None, div().w(px(200.0)).child(framed(self.inputs.my_names.input.clone())))
    }

    pub(super) fn open_pet(&mut self, id: String, cx: &mut Context<Self>) {
        let Some(record) = self.pages.pets.get(&id).cloned() else { return };
        let name = if record.is_first() {
            self.pages.form.text("pet.name").unwrap_or(&record.name).to_string()
        } else {
            record.name.clone()
        };
        self.inputs.pet_name.update(cx, |i, cx| i.set_text(&name, cx));
        self.inputs.pet_model.update(cx, |i, cx| i.set_text(record.model.as_deref().unwrap_or(""), cx));
        self.inputs.pet_instructions.update(cx, |i, cx| i.set_text(&record.instructions, cx));
        self.pet_open = Some(id);
        self.pet_confirm = None;
        self.local_error = None;
        self.load_gallery(&record, cx);
        cx.notify();
    }

    /// Sends the name, model and instructions of the open pet. A field that did not change sends nothing.
    pub(super) fn save_pet(&mut self, cx: &mut Context<Self>) {
        let Some(id) = self.pet_open.clone() else { return };
        let Some(record) = self.pages.pets.get(&id).cloned() else { return };
        let name = self.inputs.pet_name.read(cx).text().trim().to_string();
        if name.is_empty() {
            self.local_error = Some("A pet needs a name.".into());
            cx.notify();
            return;
        }
        let model = self.inputs.pet_model.read(cx).text().trim().to_string();
        let instructions = self.inputs.pet_instructions.read(cx).text().to_string();
        let shown_name = if record.is_first() {
            self.pages.form.text("pet.name").unwrap_or(&record.name).to_string()
        } else {
            record.name.clone()
        };
        let mut patch = serde_json::Map::new();
        if model != record.model.clone().unwrap_or_default() {
            patch.insert("model".into(), model.into());
        }
        if instructions != record.instructions {
            patch.insert("instructions".into(), instructions.into());
        }
        let rename = name != shown_name;
        if rename && !record.is_first() {
            patch.insert("name".into(), name.clone().into());
        }
        if patch.is_empty() && !rename {
            return;
        }
        self.local_error = None;
        let first = record.is_first();
        self.run_pages(cx, move |pages, client| {
            if rename && first {
                pages.form.set(client, "pet.name", serde_json::Value::String(name));
            }
            if !patch.is_empty() {
                pages.pets.update(client, &id, serde_json::Value::Object(patch));
            }
            Effect::None
        });
    }

    pub(super) fn close_pet(&mut self, cx: &mut Context<Self>) {
        self.save_pet(cx);
        self.pet_open = None;
        cx.notify();
    }

    pub(in crate::settings_view) fn set_pet_field(&mut self, id: String, patch: serde_json::Value, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.pets.update(client, &id, patch);
            Effect::None
        });
    }

    fn add_pet(&mut self, cx: &mut Context<Self>) {
        let harness = self
            .model
            .agents()
            .iter()
            .find(|a| a.current)
            .or_else(|| self.model.agents().first())
            .map(|a| a.id.clone())
            .unwrap_or_else(|| "claude".to_string());
        self.run_pages(cx, move |pages, client| {
            pages.pets.add(client, &harness);
            Effect::None
        });
    }

    /// Opens the "Remove <name>?" dialog for a pet.
    pub(in crate::settings_view) fn ask_remove_pet(&mut self, id: String, cx: &mut Context<Self>) {
        self.pet_confirm = Some(id);
        cx.notify();
    }

    pub(in crate::settings_view) fn remove_pet(&mut self, id: String, cx: &mut Context<Self>) {
        self.pet_confirm = None;
        cx.notify();
        self.run_pages(cx, move |pages, client| {
            pages.pets.remove(client, &id);
            Effect::None
        });
    }

    /// Picks the chat background. "Custom image" asks for a file first.
    pub(in crate::settings_view) fn choose_background(&mut self, id: String, cx: &mut Context<Self>) {
        if id != ironpet_shell_core::background::CUSTOM_ID {
            self.run_pages(cx, move |pages, client| {
                pages.form.set(client, "chat.background", serde_json::Value::String(id));
                Effect::None
            });
            return;
        }
        let hold = crate::ui::DialogHold::new();
        let picked = cx.prompt_for_paths(gpui::PathPromptOptions {
            files: true,
            directories: false,
            multiple: false,
            prompt: Some("Use as background".into()),
        });
        cx.spawn(async move |this, cx| {
            let result = picked.await;
            drop(hold);
            let _ = this.update(cx, |this, cx| {
                match result {
                    Ok(Ok(Some(paths))) => {
                        if let Some(file) = paths.into_iter().next() {
                            this.run_pages(cx, move |pages, client| {
                                let answer = ironpet_shell_core::chat::read_upload_file(&file)
                                    .and_then(|bytes| PagesHost::upload_background(client, &bytes));
                                pages.form.adopt(answer);
                                Effect::None
                            });
                        }
                    }
                    Ok(Err(e)) => this.local_error = Some(format!("Cannot open the file dialog: {e}")),
                    _ => {}
                }
                cx.notify();
            });
        })
        .detach();
    }

    fn open_config(&mut self, cx: &mut Context<Self>) {
        self.run_pages(cx, |pages, client| match PagesHost::settings_file(client) {
            Ok(path) => Effect::OpenPath(path),
            Err(e) => {
                pages.form.adopt(Err(e));
                Effect::None
            }
        });
    }
}
