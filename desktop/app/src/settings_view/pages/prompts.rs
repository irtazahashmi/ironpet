//! Settings, Prompts: the text PET tells the pet on its own, with Reset and Keep.

use gpui::{div, prelude::*, px, rgb, Context, Div, SharedString};
use ironpet_shell_core::prompts::PromptState;

use super::{Effect, SettingsView, button, group, group_with, line, muted};
use crate::ui;

const PROMPTS_NOTE: &str = "What PET tells the pet on its own. Changes apply to the next run. Words in braces, such as {name}, are filled in on each run.";

impl SettingsView {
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

    pub(super) fn prompts_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        let p = ui::palette();
        let prompts = &self.pages.prompts;
        if !prompts.loaded() {
            return vec![muted("Loading\u{2026}")];
        }
        // The Mac's first card: the note and a pop-up menu of the prompts, titles only.
        let options: Vec<(String, String)> =
            prompts.prompts().iter().map(|prompt| (prompt.id.clone(), prompt.title.clone())).collect();
        let picker = self.select(
            SharedString::from("select-prompt"),
            prompts.selected().unwrap_or(""),
            options,
            true,
            cx,
            |this, prompt_id, cx| this.select_prompt(prompt_id, cx),
        );
        let mut sections = vec![group(
            None,
            vec![
                div()
                    .py_2()
                    .text_size(crate::ui::tpx(12.0))
                    .text_color(rgb(p.muted))
                    .child(PROMPTS_NOTE.replace("PET", &self.pet_name())),
                line("Prompt", None, picker),
            ],
            None,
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
                        .text_size(crate::ui::tpx(11.0))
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
                        .child(div().text_size(crate::ui::tpx(12.0)).child(format!(
                            "{}'s default for this prompt changed in an update. Your text is kept until you choose.",
                            self.pet_name()
                        )))
                        .child(div().flex().flex_col().gap_0p5().font_family(crate::chat_view::MONO).children(lines))
                        .child(
                            div()
                                .flex()
                                .justify_end()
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
                .min_h(px(180.0))
                .rounded_md()
                .bg(crate::ui::field_fill())
                .text_size(crate::ui::tpx(12.0))
                .font_family(crate::chat_view::MONO)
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
                        .text_size(crate::ui::tpx(11.0))
                        .text_color(rgb(state_colour))
                        .child(prompt.state.label()),
                )
                .child(reset)
                .child(save),
        );
        sections.push(group_with(Some(SharedString::from(prompt.title.clone())), vec![editor], None));
        sections
    }
}
