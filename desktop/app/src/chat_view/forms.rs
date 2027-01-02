//! The question card of the chat: what the agent asked (an ACP elicitation form, such as Claude Code's AskUserQuestion) with its
//! options, an Other box, Submit and Skip, and the read-only record of a form that was answered. The Mac card
//! (`ElicitationCards.swift`) is the reference.

use std::collections::{BTreeMap, HashMap};
use std::rc::Rc;

use gpui::{div, prelude::*, px, rgb, Context, Entity, FontWeight, SharedString, StyledText};
use ironpet_shell_core::forms::{field_title, Pager};
use ironpet_shell_core::models::{Form, FormAnswer, FormField, FormLine};
use ironpet_shell_core::text_selection::{PieceKey, PieceKind};

use super::{bubble_selection_colour, ChatView};
use crate::text_input::TextInput;
use crate::ui;

/// What one card keeps between frames: the page it shows, the text fields and the choices the person made that the host has not
/// echoed yet.
pub(super) struct FormUi {
    pager: Pager,
    inputs: HashMap<String, Entity<TextInput>>,
    /// The person's picks, shown at once. The next read that changes the host's answers replaces them.
    local: BTreeMap<String, Option<FormAnswer>>,
    seen: BTreeMap<String, FormAnswer>,
}

/// True for a field the card draws as a text box: text, a number and a type this app does not know.
fn is_input(field: &FormField) -> bool {
    !matches!(field.kind.as_str(), "single" | "multi" | "boolean")
}

fn options_of(field: &FormField) -> &[ironpet_shell_core::models::FormOption] {
    field.options.as_deref().unwrap_or(&[])
}

/// A square button with an arrow, for the paging of a card.
fn arrow(id: SharedString, icon: &'static str) -> gpui::Stateful<gpui::Div> {
    let p = ui::palette();
    ui::claims_press(div().id(id))
        .flex()
        .items_center()
        .justify_center()
        .w(px(28.0))
        .h(px(26.0))
        .rounded_md()
        .bg(ui::button_fill())
        .cursor_pointer()
        .hover(|s| s.bg(ui::field_hover_fill()))
        .child(gpui::svg().path(icon).size(px(12.0)).text_color(rgb(p.text)))
}

impl FormUi {
    /// The text box of a field.
    #[cfg(test)]
    pub(super) fn input(&self, field: &str) -> Option<&Entity<TextInput>> {
        self.inputs.get(field)
    }

    #[cfg(test)]
    pub(super) fn pager_label(&self) -> String {
        self.pager.label()
    }
}

impl ChatView {
    /// Keeps a card's state for each form that waits, and drops it, with the text typed, when the form leaves the snapshot.
    pub(super) fn sync_forms(&mut self, cx: &mut Context<Self>) {
        let forms: Vec<Form> = self.state.read(cx).chat().forms().to_vec();
        self.forms.retain(|id, _| forms.iter().any(|f| &f.id == id));
        for form in &forms {
            let count = form.pages().len();
            let ui = self.forms.entry(form.id.clone()).or_insert_with(|| FormUi {
                pager: Pager::new(count),
                inputs: HashMap::new(),
                local: BTreeMap::new(),
                seen: form.answers.clone(),
            });
            ui.pager = ui.pager.resized(count);
            if ui.seen != form.answers {
                ui.local.clear();
                ui.seen = form.answers.clone();
            }
            for field in form.fields.iter().filter(|f| is_input(f)) {
                if ui.inputs.contains_key(&field.id) {
                    continue;
                }
                let input = cx.new(|cx| TextInput::new("", cx));
                if let Some(FormAnswer::Text(text)) = form.answers.get(&field.id) {
                    input.update(cx, |input, cx| input.set_text(text, cx));
                }
                cx.observe(&input, |_, _, cx| cx.notify()).detach();
                ui.inputs.insert(field.id.clone(), input);
            }
        }
    }

    #[cfg(feature = "previews")]
    /// Shows page `index` of the first question that waits, for the previews.
    pub fn preview_form_page(&mut self, index: usize, cx: &mut Context<Self>) {
        self.sync_forms(cx);
        for ui in self.forms.values_mut() {
            ui.pager.show(index);
        }
    }

    /// The form with the person's picks laid over the host's answers.
    fn effective(&self, form: &Form) -> Form {
        let mut form = form.clone();
        if let Some(ui) = self.forms.get(&form.id) {
            for (field, value) in &ui.local {
                match value {
                    Some(value) => form.answers.insert(field.clone(), value.clone()),
                    None => form.answers.remove(field),
                };
            }
        }
        form
    }

    /// The text of every box of the form.
    fn typed(&self, form: &Form, cx: &gpui::App) -> HashMap<String, String> {
        self.forms
            .get(&form.id)
            .map(|ui| ui.inputs.iter().map(|(field, input)| (field.clone(), input.read(cx).text().to_string())).collect())
            .unwrap_or_default()
    }

    /// The boxes whose text differs from what the host holds, as answers to send. An emptied box clears its answer.
    fn unsent(&self, form: &Form, only: Option<&[&FormField]>, cx: &gpui::App) -> Vec<(String, Option<FormAnswer>)> {
        let Some(ui) = self.forms.get(&form.id) else { return Vec::new() };
        let mut out = Vec::new();
        for field in form.fields.iter().filter(|f| only.is_none_or(|page| page.iter().any(|p| p.id == f.id))) {
            let Some(input) = ui.inputs.get(&field.id) else { continue };
            let text = input.read(cx).text().to_string();
            let held = match form.answers.get(&field.id) {
                Some(FormAnswer::Text(held)) => held.as_str(),
                _ => "",
            };
            if text != held {
                out.push((field.id.clone(), (!text.is_empty()).then(|| FormAnswer::Text(text))));
            }
        }
        out
    }

    fn set_pick(&mut self, form: &str, field: &str, value: Option<FormAnswer>, cx: &mut Context<Self>) {
        if let Some(ui) = self.forms.get_mut(form) {
            ui.local.insert(field.to_string(), value.clone());
        }
        self.state.read(cx).answer_form(form, vec![(field.to_string(), value)]);
        cx.notify();
    }

    fn move_page(&mut self, form: &Form, change: impl FnOnce(&mut Pager), cx: &mut Context<Self>) {
        let page = self.forms.get(&form.id).map(|ui| ui.pager.index()).unwrap_or(0);
        let pages = form.pages();
        let unsent = self.unsent(form, pages.get(page).map(Vec::as_slice), cx);
        if !unsent.is_empty() {
            self.state.read(cx).answer_form(&form.id, unsent);
        }
        if let Some(ui) = self.forms.get_mut(&form.id) {
            change(&mut ui.pager);
        }
        cx.notify();
    }

    /// Whether Submit works. A form of one page needs every required field answered. A paged form always takes the press, which
    /// jumps to the first question that still needs an answer.
    fn can_submit(&self, form: &Form, cx: &gpui::App) -> bool {
        let dirty = self.forms.get(&form.id).is_some_and(|ui| !ui.local.is_empty()) || !self.unsent(form, None, cx).is_empty();
        if dirty {
            self.effective(form).first_incomplete_page(&self.typed(form, cx)).is_none()
        } else {
            form.can_submit
        }
    }

    fn submit_form(&mut self, form: &Form, cx: &mut Context<Self>) {
        let paged = form.pages().len() > 1;
        let effective = self.effective(form);
        if let Some(page) = effective.first_incomplete_page(&self.typed(form, cx)) {
            if paged {
                if let Some(ui) = self.forms.get_mut(&form.id) {
                    ui.pager.show(page);
                }
                cx.notify();
                return;
            }
            if !self.can_submit(form, cx) {
                return;
            }
        }
        let unsent = self.unsent(form, None, cx);
        self.state.read(cx).submit_form(&form.id, unsent);
    }

    pub(super) fn form_card(&self, ix: usize, form: &Form, shows_agent: bool, cx: &mut Context<Self>) -> gpui::Div {
        let p = ui::palette();
        let Some(ui_state) = self.forms.get(&form.id) else { return div() };
        let pager = ui_state.pager;
        let pages = form.pages();
        let shown: Vec<&FormField> = if pager.is_paged() { pages[pager.index().min(pages.len() - 1)].clone() } else { form.fields.iter().collect() };
        let effective = self.effective(form);
        let can_submit = self.can_submit(form, cx);
        let id = form.id.clone();

        let mut nav = div().flex().items_center().gap_2();
        if pager.is_paged() {
            let back = form.clone();
            let next = form.clone();
            nav = nav
                .child(
                    arrow(SharedString::from(format!("form-back-{ix}")), "icons/chevron-left.svg")
                        .debug_selector(|| "form-back".to_string())
                        .when(!pager.can_go_back(), |b| b.opacity(0.4))
                        .when(pager.can_go_back(), |b| b.on_click(cx.listener(move |this, _, _, cx| this.move_page(&back, Pager::back, cx)))),
                )
                .child(div().id(SharedString::from(format!("form-page-{ix}"))).debug_selector(|| "form-page".to_string()).text_xs().text_color(rgb(p.muted)).child(SharedString::from(pager.label())));
            if !pager.is_last() {
                nav = nav.child(
                    arrow(SharedString::from(format!("form-next-{ix}")), "icons/chevron-right.svg")
                        .debug_selector(|| "form-next".to_string())
                        .on_click(cx.listener(move |this, _, _, cx| this.move_page(&next, Pager::forward, cx))),
                );
            }
        }
        if !pager.is_paged() || pager.is_last() {
            let target = form.clone();
            let enabled = pager.is_paged() || can_submit;
            nav = nav.child(
                ui::primary_button(SharedString::from(format!("form-submit-{ix}")), "Submit")
                    .debug_selector(|| "form-submit".to_string())
                    .when(!enabled, |b| b.opacity(0.4).cursor_default())
                    .when(enabled, |b| b.on_click(cx.listener(move |this, _, _, cx| this.submit_form(&target, cx)))),
            );
        }
        let skip_id = id.clone();
        nav = nav.child(
            ui::button(SharedString::from(format!("form-skip-{ix}")), "Skip", p.text)
                .debug_selector(|| "form-skip".to_string())
                .on_click(cx.listener(move |this, _, _, cx| this.state.read(cx).skip_form(&skip_id))),
        );

        div()
            .flex_none()
            .flex()
            .flex_col()
            .gap_2()
            .p_3()
            .rounded(px(10.0))
            .border_1()
            .border_color(rgb(p.warn))
            .bg(gpui::rgba((p.warn << 8) | 0x1f))
            .debug_selector(|| "form-card".to_string())
            .child(
                div()
                    .flex()
                    .items_start()
                    .gap_2()
                    .child(gpui::svg().path("icons/circle-help.svg").flex_none().mt(px(2.0)).size(px(14.0)).text_color(rgb(p.warn)))
                    .child(
                        div()
                            .debug_selector(|| "form-heading".to_string())
                            .min_w_0()
                            .text_sm()
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(rgb(p.warn))
                            .whitespace_normal()
                            .child(SharedString::from(form.heading(shows_agent))),
                    ),
            )
            .children(shown.into_iter().map(|field| self.form_field(form, &effective, field, cx)))
            .child(nav)
    }

    fn form_field(&self, form: &Form, effective: &Form, field: &FormField, cx: &mut Context<Self>) -> gpui::Div {
        let p = ui::palette();
        let answer = effective.answers.get(&field.id);
        let mut column = div().flex().flex_col().gap_1();
        if !field.title.is_empty() || !field.detail.is_empty() {
            column = column.child(
                div()
                    .flex()
                    .flex_col()
                    .gap(px(1.0))
                    .when(!field.title.is_empty(), |d| {
                        d.child(div().text_size(ui::tpx(12.0)).font_weight(FontWeight::SEMIBOLD).whitespace_normal().child(SharedString::from(field_title(field))))
                    })
                    .when(!field.detail.is_empty(), |d| {
                        d.child(div().text_size(ui::tpx(11.5)).text_color(rgb(p.muted)).whitespace_normal().child(SharedString::from(field.detail.clone())))
                    }),
            );
        }
        match field.kind.as_str() {
            "single" | "multi" => {
                let multi = field.kind == "multi";
                let picked: Vec<String> = match answer {
                    Some(FormAnswer::Text(one)) => vec![one.clone()],
                    Some(FormAnswer::List(many)) => many.clone(),
                    _ => Vec::new(),
                };
                for option in options_of(field) {
                    let selected = picked.contains(&option.value);
                    let (form_id, field_id, value) = (form.id.clone(), field.id.clone(), option.value.clone());
                    let current = picked.clone();
                    let selector = format!("form-option-{}-{}", field.id, option.value);
                    let icon = match (multi, selected) {
                        (false, false) => "icons/circle.svg",
                        (false, true) => "icons/sym-dot-circle.svg",
                        (true, false) => "icons/square.svg",
                        (true, true) => "icons/square-check.svg",
                    };
                    column = column.child(
                        div()
                            .id(SharedString::from(format!("{}-{}-{}", form.id, field.id, option.value)))
                            .debug_selector(move || selector)
                            .flex()
                            .items_start()
                            .gap_2()
                            .cursor_pointer()
                            .child(gpui::svg().path(icon).flex_none().mt(px(1.0)).size(px(15.0)).text_color(rgb(if selected { p.accent } else { p.muted })))
                            .child(
                                div()
                                    .flex()
                                    .flex_col()
                                    .gap(px(1.0))
                                    .min_w_0()
                                    .child(div().text_size(ui::tpx(12.5)).whitespace_normal().child(SharedString::from(option.title.clone())))
                                    .when(!option.detail.is_empty(), |d| {
                                        d.child(div().text_size(ui::tpx(11.0)).text_color(rgb(p.muted)).whitespace_normal().child(SharedString::from(option.detail.clone())))
                                    }),
                            )
                            .on_click(cx.listener(move |this, _, _, cx| {
                                let next = if multi {
                                    let mut list = current.clone();
                                    match list.iter().position(|v| *v == value) {
                                        Some(at) => {
                                            list.remove(at);
                                        }
                                        None => list.push(value.clone()),
                                    }
                                    (!list.is_empty()).then_some(FormAnswer::List(list))
                                } else if current.contains(&value) {
                                    None
                                } else {
                                    Some(FormAnswer::Text(value.clone()))
                                };
                                this.set_pick(&form_id, &field_id, next, cx);
                            })),
                    );
                }
            }
            "boolean" => {
                let on = matches!(answer, Some(FormAnswer::Flag(true)));
                let (form_id, field_id) = (form.id.clone(), field.id.clone());
                let selector = format!("form-switch-{}", field.id);
                column = column.child(
                    ui::switch(SharedString::from(format!("{}-{}-switch", form.id, field.id)), on, true)
                        .debug_selector(move || selector)
                        .on_click(cx.listener(move |this, _, _, cx| this.set_pick(&form_id, &field_id, Some(FormAnswer::Flag(!on)), cx))),
                );
            }
            _ => {
                if let Some(input) = self.forms.get(&form.id).and_then(|ui| ui.inputs.get(&field.id)) {
                    let selector = format!("form-input-{}", field.id);
                    column = column.child(div().debug_selector(move || selector).flex().child(ui::framed(input.clone())));
                }
            }
        }
        column
    }

    /// The read-only record of a form that was answered or skipped, in the transcript.
    pub(super) fn form_record(&self, id: &str, message: &str, skipped: bool, lines: &[FormLine]) -> gpui::Stateful<gpui::Div> {
        let p = ui::palette();
        let heading = if message.trim().is_empty() { "Question".to_string() } else { message.to_string() };
        let icon = if skipped { "icons/minus-circle.svg" } else { "icons/check-circle.svg" };
        div()
            .id(SharedString::from(format!("row-{id}")))
            .debug_selector({
                let selector = format!("form-record-{id}");
                move || selector
            })
            .flex_none()
            .w_full()
            .flex()
            .flex_col()
            .gap_1p5()
            .p_3()
            .rounded(px(12.0))
            .bg(ui::field_fill())
            .child(
                div()
                    .flex()
                    .items_start()
                    .gap_2()
                    .child(gpui::svg().path(icon).flex_none().mt(px(2.0)).size(px(14.0)).text_color(rgb(p.muted)))
                    .child(div().min_w_0().text_size(ui::tpx(12.5)).font_weight(FontWeight::SEMIBOLD).text_color(rgb(p.muted)).whitespace_normal().child(SharedString::from(heading))),
            )
            .when(skipped, |d| d.child(div().text_size(ui::tpx(12.0)).text_color(rgb(p.muted)).child("Skipped")))
            .children(lines.iter().enumerate().map(|(n, line)| {
                let answer = SharedString::from(line.answer.clone());
                div()
                    .flex()
                    .flex_col()
                    .gap(px(1.0))
                    .child(div().text_size(ui::tpx(11.0)).text_color(rgb(p.muted)).whitespace_normal().child(SharedString::from(line.question.clone())))
                    .child(
                        div().text_size(ui::tpx(12.5)).whitespace_normal().child(super::SelectableText::new(
                            format!("chat-{id}-answer-{n}"),
                            StyledText::new(answer.clone()),
                            answer,
                            Rc::new(Vec::new()),
                            PieceKey::new(id, &[n as u32]),
                            PieceKind::Text,
                            self.select.clone(),
                            bubble_selection_colour(),
                        )),
                    )
            }))
    }
}
