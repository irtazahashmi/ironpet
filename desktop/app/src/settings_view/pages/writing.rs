//! Settings, Writing style: the rules for reply drafts and rewrites, and the recent drafts.

use gpui::{div, prelude::*, px, rgb, Context, Div, SharedString};
use ironpet_shell_core::writing_style::website_scope;

use super::{AddScope, Effect, Field, SettingsView, button, framed, glyph, group, group_with, line, muted, pressable, stacked};
use crate::ui;

const WRITING_NOTE: &str = "Reply drafts and rewrites follow the rules for the app or website you are in and the rules for all apps. ironpet adds rules from messages you send and from how you change its drafts. A rule you edit stays as you wrote it, and a rule you delete is not learned again.";

impl SettingsView {
    pub(super) fn save_rule(&mut self, rule_id: &str, cx: &mut Context<Self>) {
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

    pub(super) fn add_rule(&mut self, cx: &mut Context<Self>) {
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

    pub(super) fn writing_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        use ironpet_shell_core::writing_style::{empty_text_for, filter_choices, listed, Filter};
        let p = ui::palette();
        let writing = &self.pages.writing;
        if !writing.loaded() {
            return vec![muted("Loading\u{2026}")];
        }
        let query = self.inputs.rule_query.read(cx).text().to_string();
        let shown = listed(writing.rules(), &self.rule_filter, &query);
        // The first card: the note, the search field and the filter pop-up.
        let mut options: Vec<(String, String)> =
            vec![("every".into(), "Every app and website".into()), ("all".into(), "All apps only".into())];
        options.extend(filter_choices(writing.rules(), &self.rule_filter).into_iter().map(|o| (o.scope, o.name)));
        let chosen = match &self.rule_filter {
            Filter::Every => "every".to_string(),
            Filter::AllApps => "all".to_string(),
            Filter::Scope(scope) => scope.clone(),
        };
        let filter = self.select(SharedString::from("select-rule-filter"), &chosen, options, true, cx, |this, value, cx| {
            this.rule_filter = match value.as_str() {
                "every" => Filter::Every,
                "all" => Filter::AllApps,
                scope => Filter::Scope(scope.to_string()),
            };
            cx.notify();
        });
        let mut sections = vec![group(
            None,
            vec![
                div().py_2().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child(WRITING_NOTE),
                div().py_2().flex().items_center().gap_2().child(framed(self.inputs.rule_query.clone())).child(filter),
            ],
            None,
        )];
        // The count and Add Rule... above the list.
        let count = if shown.len() == 1 { "1 rule".to_string() } else { format!("{} rules", shown.len()) };
        sections.push(
            div()
                .flex()
                .items_center()
                .child(div().flex_1().text_size(crate::ui::tpx(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(count))
                .child(button("add-rule-open", "Add Rule\u{2026}", p.text).on_click(cx.listener(|this, _, _, cx| {
                    this.adding_rule = true;
                    this.add_scope = match this.rule_filter.scope() {
                        scope if scope == "all" => AddScope::All,
                        scope => AddScope::Existing(scope),
                    };
                    cx.notify();
                }))),
        );
        let mut rows: Vec<Div> = Vec::new();
        if shown.is_empty() {
            rows.push(div().py_2().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child(empty_text_for(writing.rules(), &query)));
        }
        for (ix, rule) in shown.iter().enumerate() {
            let Some(synced) = self.inputs.rules.get(&rule.id) else {
                continue;
            };
            let (toggle_id, delete_id) = (rule.id.clone(), rule.id.clone());
            let on = rule.enabled;
            let asked = self.confirm_delete.as_deref() == Some(rule.id.as_str());
            let delete = if asked {
                button(SharedString::from(format!("rule-delete-{ix}")), "Delete rule", p.bad)
            } else {
                // The Mac's trash icon, in the dim colour.
                div()
                    .id(SharedString::from(format!("rule-delete-{ix}")))
                    .px_1()
                    .cursor_pointer()
                    .child(glyph("icons/trash.svg", 13.0, p.muted))
            };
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
                                    .text_size(crate::ui::tpx(13.0))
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
                    .child(delete.on_click(cx.listener(move |this, _, _, cx| this.delete_rule(delete_id.clone(), cx)))),
            );
        }
        sections.push(group(None, rows, None));
        sections.extend(self.recent_drafts(cx));
        sections
    }

    /// The Mac's Recent drafts section: the latest runs of the reply shortcut, and the details of the one that was pressed.
    fn recent_drafts(&self, cx: &mut Context<Self>) -> Vec<Div> {
        let p = ui::palette();
        let writing = &self.pages.writing;
        let now = self.now.unwrap_or_else(ironpet_shell_core::inbox::now);
        let offset = {
            use chrono::Offset;
            chrono::Local::now().offset().fix().local_minus_utc()
        };
        let mut sections = Vec::new();
        if let Some(open) = self.draft_open.and_then(|id| writing.drafts.iter().find(|d| d.id == id)) {
            let block = |title: &'static str, text: String| {
                div()
                    .py_2()
                    .flex()
                    .flex_col()
                    .gap_1p5()
                    .child(div().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(title))
                    .child(
                        div()
                            .p_2()
                            .rounded_md()
                            .bg(crate::ui::field_fill())
                            .text_size(crate::ui::tpx(11.0))
                            .font_family(crate::chat_view::MONO)
                            .whitespace_normal()
                            .child(text),
                    )
            };
            let title = format!(
                "{} \u{b7} {}",
                open.app_name,
                ironpet_shell_core::inbox::long_time(&open.time, offset, false)
            );
            sections.push(group_with(
                Some(SharedString::from(title)),
                vec![
                    block("Prompt", open.prompt.clone()),
                    block("Answer", open.answer_text()),
                    div().py_2().flex().justify_end().child(button("draft-done", "Done", p.text).on_click(cx.listener(
                        |this, _, _, cx| {
                            this.draft_open = None;
                            cx.notify();
                        },
                    ))),
                ],
                None,
            ));
        }
        let mut rows: Vec<Div> = Vec::new();
        if let Some(reason) = &writing.drafts_error {
            rows.push(div().py_2().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child(reason.clone()));
        } else if writing.drafts.is_empty() {
            rows.push(div().py_2().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child(
                "No drafts kept. With screen capture on, each run of the reply shortcut shows up here.",
            ));
        }
        for draft in &writing.drafts {
            let id = draft.id;
            let written = draft.outcome == "written";
            rows.push(
                pressable(
                    SharedString::from(format!("draft-{id}")),
                    div()
                        .py_2()
                        .flex()
                        .items_center()
                        .gap_3()
                        .child(
                            div()
                                .flex_1()
                                .min_w(px(0.0))
                                .flex()
                                .flex_col()
                                .gap_0p5()
                                .child(
                                    div()
                                        .text_size(crate::ui::tpx(13.0))
                                        .text_color(rgb(if written { p.text } else { p.muted }))
                                        .child(draft.summary()),
                                )
                                .child(muted(draft.details(now))),
                        )
                        .child(glyph("icons/chevron-right.svg", 11.0, p.muted)),
                    cx.listener(move |this, _, _, cx| {
                        this.draft_open = Some(id);
                        cx.notify();
                    }),
                ),
            );
        }
        let note = (writing.drafts_error.is_none()).then(|| {
            format!(
                "The latest {} runs, with the prompt ironpet sent and the agent's answer. They are stored on the host with the screen capture data, and follow its retention and Delete all.",
                if writing.drafts_limit > 0 { writing.drafts_limit } else { 50 }
            )
        });
        sections.push(group(Some("Recent drafts"), rows, note));
        sections
    }

    /// The Mac's Add Rule sheet, drawn in a modal overlay by `SettingsView::render`: the text, where it applies, Cancel and Add.
    pub(in crate::settings_view) fn add_rule_card(&self, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let writing = &self.pages.writing;
        let mut options: Vec<(String, String)> = vec![("all".into(), "All apps".into())];
        options.extend(writing.options().into_iter().map(|o| (o.scope, o.name)));
        options.push(("typed".into(), "Another website\u{2026}".into()));
        let chosen = match &self.add_scope {
            AddScope::All => "all".to_string(),
            AddScope::Existing(scope) => scope.clone(),
            AddScope::Website => "typed".to_string(),
        };
        let scope = self.select(SharedString::from("select-add-scope"), &chosen, options, true, cx, |this, value, cx| {
            this.add_scope = match value.as_str() {
                "all" => AddScope::All,
                "typed" => AddScope::Website,
                scope => AddScope::Existing(scope.to_string()),
            };
            cx.notify();
        });
        let mut rows = vec![
            stacked("Rule", None, div().flex().child(framed(self.inputs.rule_text.clone()))),
            line("For", None, scope),
        ];
        if self.add_scope == AddScope::Website {
            rows.push(stacked("Website", None, div().flex().child(framed(self.inputs.rule_site.clone()))));
        }
        if let Some(message) = writing.message() {
            rows.push(div().py_2().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.warn)).child(message.to_string()));
        }
        rows.push(
            div()
                .py_2()
                .flex()
                .justify_end()
                .gap_2()
                .child(button("add-rule-cancel", "Cancel", p.text).on_click(cx.listener(|this, _, _, cx| {
                    this.adding_rule = false;
                    cx.notify();
                })))
                .child(button("add-rule", "Add", p.text).on_click(cx.listener(|this, _, _, cx| this.add_rule(cx)))),
        );
        group(Some("Add Rule"), rows, None)
    }
}
