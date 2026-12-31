//! Settings, Models: every on-device model grouped by use, with download, cancel, retry, use and delete, as on the Mac. What each
//! row says and which buttons it has is decided in `ironpet_shell_core::models_page`.

use gpui::{div, prelude::*, px, rgb, Context, Div, SharedString, Stateful};
use ironpet_shell_core::models_page::{self as mp, PageRow, RowAction};
use ironpet_shell_core::onboarding_shell::Place;
use ironpet_shell_core::setup::{Platform, SettingsTab};

use super::{button, group_with, id, muted, SettingsView};
use crate::ui;

impl SettingsView {
    pub(super) fn models_tab_page(&self, cx: &mut Context<Self>) -> Vec<Div> {
        let p = ui::palette();
        let model = &self.pages.models_page;
        let (platform, place) = self.models_place(cx);
        if model.unavailable {
            return vec![
                group_with(
                    None,
                    vec![
                        div().py_2().text_size(crate::ui::tpx(12.0)).child(mp::unavailable_text(platform, &place)),
                        div().py_2().child(
                            div()
                                .id("models-open-voice")
                                .text_size(crate::ui::tpx(12.0))
                                .text_color(rgb(p.accent))
                                .cursor_pointer()
                                .child("Open Voice settings")
                                .on_click(cx.listener(|this, _, _, cx| this.open_tab(SettingsTab::Voice, cx))),
                        ),
                    ],
                    None,
                ),
            ];
        }
        let Some(state) = model.state.clone() else {
            let text = model.error.clone().unwrap_or_else(|| "Loading\u{2026}".into());
            return vec![muted(text)];
        };
        let mut sections = vec![muted(mp::computer_line(platform, &place))];
        if let Some(error) = &model.error {
            sections.push(div().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.bad)).child(error.clone()));
        }
        if !state.supported {
            sections.push(div().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.warn)).child(state.message.clone().unwrap_or_default()));
        }
        for g in &state.groups {
            let mut rows: Vec<Div> = Vec::new();
            if let Some(text) = &g.in_use_text {
                rows.push(muted(text.clone()).py_2());
            }
            let use_tip = g.use_tooltip(platform, &place);
            rows.extend(g.rows.iter().map(|row| self.model_row(row, &use_tip, cx)));
            let note = (!g.footer.is_empty()).then(|| g.footer.clone());
            sections.push(group_with(Some(SharedString::from(g.title.clone())), rows, note));
        }
        if state.preparing {
            sections.push(muted("Preparing Whisper for this device\u{2026}"));
        }
        if model.legacy {
            sections.push(muted(mp::OLD_SERVER_NOTE));
        }
        sections
    }

    /// The row of the Voice page that opens this page. The models are downloaded, chosen and deleted here.
    pub(super) fn manage_models_row(&self, cx: &mut Context<Self>) -> Div {
        let link = div()
            .id("manage-models")
            .text_size(crate::ui::tpx(12.0))
            .text_color(rgb(ui::palette().accent))
            .cursor_pointer()
            .child("Manage models")
            .on_click(cx.listener(|this, _, _, cx| this.open_tab(SettingsTab::Models, cx)));
        super::line("Models", None, link)
    }

    /// The computer the models are on: the server's, which is this one when the server runs here.
    pub(in crate::settings_view) fn models_place(&self, cx: &mut Context<Self>) -> (Platform, Place) {
        let place = match &self.state.read(cx).setup {
            Some(setup) => Place::of(setup.same_computer(), &setup.host_name),
            None => Place::ThisComputer,
        };
        (Platform::current(), place)
    }

    fn model_row(&self, row: &PageRow, use_tip: &str, cx: &mut Context<Self>) -> Div {
        let p = ui::palette();
        let small = |text: String, colour: u32| div().text_size(crate::ui::tpx(11.0)).text_color(rgb(colour)).child(text);
        let mut body = div().flex().flex_col().gap_0p5().py_2();
        if !row.detail.is_empty() {
            body = body.child(small(row.detail.clone(), p.muted));
        }
        if let Some(ratings) = mp::ratings_text(row) {
            body = body.child(small(ratings, p.muted));
        }
        let mut facts = vec![mp::size_line(row)];
        if row.memory_text.is_some() {
            facts.push(mp::speed_text(row));
        }
        if let Some(memory) = &row.memory_text {
            facts.push(format!("Memory: {memory}"));
        }
        body = body.child(small(facts.join(" \u{b7} "), p.muted));
        if let Some(line) = &row.in_use_text {
            body = body.child(small(line.clone(), p.good).id(id("models-inuse", &row.id)));
        }
        if let Some(message) = &row.message {
            body = body.child(small(message.clone(), p.bad));
        }
        let colour = if row.state == "failed" { p.bad } else { p.muted };
        let mut right = div().flex_none().flex().items_center().gap_2().child(small(mp::state_text(row), colour));
        for action in mp::row_actions(row) {
            right = right.child(self.model_button(&action, &row.id, use_tip, cx));
        }
        let head = div()
            .flex()
            .items_center()
            .gap_3()
            .child(div().flex_1().min_w(px(0.0)).text_size(crate::ui::tpx(12.0)).child(row.name.clone()))
            .child(right);
        div().flex().flex_col().gap_1().py_2().child(head).child(body)
    }

    /// An icon button with a tooltip for every action. Use says what it is for in its group (`use_tip`). The trash is red.
    fn model_button(&self, action: &RowAction, row_id: &str, use_tip: &str, cx: &mut Context<Self>) -> gpui::AnyElement {
        let p = ui::palette();
        let (kind, action, row_id) = (action.verb(), action.clone(), row_id.to_string());
        let key = id(&format!("models-{kind}"), &row_id);
        let run = cx.listener({
            let (action, row_id) = (action.clone(), row_id.clone());
            move |this, _, _, cx| this.models_run(action.clone(), row_id.clone(), cx)
        });
        let tip = if action == RowAction::Use { Some(use_tip.to_string()) } else { action.tooltip() };
        let (Some(icon), Some(tip)) = (action.icon(), tip) else {
            return button(key, action.label(), p.text).on_click(run).into_any_element();
        };
        let colour = if action == RowAction::Delete { p.bad } else { p.text };
        div()
            .id(key)
            .flex()
            .flex_none()
            .items_center()
            .justify_center()
            .size(px(24.0))
            .rounded_md()
            .cursor_pointer()
            .hover(|s| s.bg(ui::field_hover_fill()))
            .role(gpui::Role::Button)
            .aria_label(tip.clone())
            .tooltip(ui::tooltip(tip))
            .child(gpui::svg().path(icon).size(px(14.0)).flex_none().text_color(rgb(colour)))
            .on_click(run)
            .into_any_element()
    }

    /// Runs a button of a row.
    fn models_run(&mut self, action: RowAction, row_id: String, cx: &mut Context<Self>) {
        self.run_pages(cx, move |pages, client| {
            pages.models_run(client, &action, &row_id);
            super::Effect::None
        });
    }

    /// The sheet that asks before a model in use is deleted: what stops working, and Cancel or Delete.
    pub(in crate::settings_view) fn delete_model_sheet(&self, cx: &mut Context<Self>) -> Option<Stateful<Div>> {
        let ask = self.pages.models_page.confirm.clone()?;
        let p = ui::palette();
        let card = div()
            .flex()
            .flex_col()
            .gap_3()
            .child(div().text_size(crate::ui::tpx(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(format!("Delete {}?", ask.name)))
            .child(div().text_size(crate::ui::tpx(12.0)).child(ask.text))
            .child(
                div()
                    .flex()
                    .justify_end()
                    .gap_2()
                    .child(button("models-delete-cancel", "Cancel", p.text).on_click(cx.listener(|this, _, _, cx| {
                        this.pages.models_page.cancel_delete();
                        cx.notify();
                    })))
                    .child(button("models-delete-confirm", format!("Delete {}", ask.name), p.bad).on_click(cx.listener(|this, _, _, cx| {
                        this.run_pages(cx, |pages, client| {
                            pages.models_page.confirm_delete(client);
                            super::Effect::None
                        });
                    }))),
            );
        Some(
            ui::dialog_scrim()
                .id("models-delete-sheet")
                .child(ui::dialog_card(420.0).child(card)),
        )
    }
}
