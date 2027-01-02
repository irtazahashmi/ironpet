//! Settings, Memory: the sources, the stored data and its export, cleanup and deletion buttons.

use gpui::{div, prelude::*, rgb, Context, Div, SharedString, Stateful};
use ironpet_shell_core::data_actions::{self, Action, ExportFile, Note};
use ironpet_shell_core::host_parts::Control;

use super::{Effect, OpenMemory, SettingsView, button, group, line, muted};
use crate::ui;

/// What the Memory page's source switches do, as the Mac words it.
const MEMORY_NOTE: &str = "Chats covers your chats and automation answers, meetings the meeting summaries, and the screen the text of screen captures. Once an hour, PET sends what is new from each source that is on to the pet that already had it, which names the facts worth keeping. Each pass uses that pet's quota and shows as Memory in the Usage tab.";
const MEMORY_DATA_NOTE: &str = "Stored on the host in ironpet.db. Export saves a Markdown copy of each page to the folder you pick; ironpet does not read it back.";

impl SettingsView {
    /// The button of a data action, or the reason this host cannot do it.
    pub(super) fn data_button(&self, action: Action, colour: u32, cx: &mut Context<Self>) -> Result<Stateful<Div>, String> {
        let parts = self.pages.form.host_parts();
        let reason = action
            .control()
            .and_then(|c| parts.reason(c))
            .map(str::to_string)
            .or_else(|| self.pages.data.unavailable(action).map(str::to_string));
        if let Some(reason) = reason {
            return Err(reason);
        }
        let id = SharedString::from(format!("data-{action:?}"));
        Ok(button(id, action.label(), colour).on_click(cx.listener(move |this, _, _, cx| this.press_data(action, cx))))
    }

    /// The question of a destructive action that was pressed once, and what the last press of the action ended with.
    pub(super) fn data_followups(&self, action: Action, cx: &mut Context<Self>) -> Vec<Div> {
        let p = ui::palette();
        let data = &self.pages.data;
        let mut rows = Vec::new();
        if self.confirm.open() == Some(action) {
            if let Some(ask) = action.confirmation(&self.pet_name()) {
                rows.push(
                    div()
                        .flex()
                        .flex_col()
                        .gap_1p5()
                        .py_2()
                        .child(div().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(ask.title))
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
            Some(Note::Done(text)) => rows.push(div().py_1().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.good)).child(text.clone())),
            Some(Note::Failed(text)) => rows.push(div().py_1().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.bad)).child(text.clone())),
            _ => {}
        }
        rows
    }

    /// A press of a data button. A destructive one asks first, and the second press calls the host.
    pub(in crate::settings_view) fn press_data(&mut self, action: Action, cx: &mut Context<Self>) {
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
    pub(in crate::settings_view) fn choose_export_folder(&mut self, files: Vec<ExportFile>, cx: &mut Context<Self>) {
        let hold = crate::ui::DialogHold::new();
        let picked = cx.prompt_for_paths(gpui::PathPromptOptions {
            files: false,
            directories: true,
            multiple: false,
            prompt: Some("Export here".into()),
        });
        cx.spawn(async move |this, cx| {
            let result = picked.await;
            drop(hold);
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

    pub(super) fn memory_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        if let Some(wait) = self.waiting() {
            return wait;
        }
        let form = &self.pages.form;
        // Read-only text, as on the Mac: the model follows the harness.
        let model: Div = line("Model", None, muted("Haiku for Claude Code, each harness's default for the others"));
        let note = MEMORY_NOTE.replace("PET", &self.pet_name());
        let parts = form.host_parts();
        let mut data_rows = Vec::new();
        if let Some(reason) = parts.reason(Control::MemoryExport) {
            data_rows.push(muted(reason).py_2());
        } else {
            let summary = self.pages.memory_summary.clone().unwrap_or_default();
            let export = self.data_button(Action::ExportMemory, ui::palette().text, cx);
            let forget = self.data_button(Action::ForgetMemory, ui::palette().text, cx);
            let mut buttons = div().flex().gap_2();
            for press in [export, forget].into_iter().flatten() {
                buttons = buttons.child(press);
            }
            data_rows.push(line(summary, None, buttons));
            data_rows.extend(self.data_followups(Action::ExportMemory, cx));
            data_rows.extend(self.data_followups(Action::ForgetMemory, cx));
        }
        let open_memory = line(
            format!("Browse and search what {} knows", self.pet_name()),
            None,
            div().flex().items_center().gap_1p5().child(
                button("open-memory", "Open Memory", ui::palette().text)
                    .on_click(cx.listener(|_, _, _, cx| cx.emit(OpenMemory))),
            ),
        );
        let mut learning = vec![
            self.toggle_row("memory.reflect", cx),
            self.toggle_row("memory.learnFromMeetings", cx),
            self.agent_row("memory.reflectAgent", true, cx),
            model,
            self.stepper_row("memory.digestMinutes", cx),
            self.toggle_row("memory.learnFromScreen", cx),
        ];
        if let Some(failure) = self.pages.form.memory_failure() {
            learning.push(div().py_2().text_size(crate::ui::tpx(11.0)).text_color(rgb(ui::palette().warn)).child(failure));
        }
        vec![group(None, vec![open_memory], None), group(
            Some("Learning"),
            learning,
            Some(note),
        ),
        group(Some("Data"), data_rows, Some(MEMORY_DATA_NOTE.to_string()))]
    }
}
