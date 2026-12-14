//! The Memory list's page and Clean up sheet: a page with its facts (pin, add), its links to other pages, and the sheet of what the
//! cleanup proposes. The Mac's Memory section is the reference.

use ironpet_shell_core::memory::{self, CleanupRun, Page};

use gpui::{div, prelude::*, px, rgb, Context, SharedString, Window};

use super::BrowseView;
use crate::text_input::{InputEvent, TextInput};
use crate::ui;

/// The Clean up sheet.
pub(super) struct Cleanup {
    pub(super) running: bool,
    pub(super) run: Option<CleanupRun>,
    pub(super) message: Option<String>,
}

fn tag(label: String) -> gpui::Div {
    let p = ui::palette();
    div()
        .px_1p5()
        .h(px(16.0))
        .flex()
        .items_center()
        .rounded_md()
        .bg(gpui::rgba((p.accent << 8) | 0x2e))
        .text_size(px(10.0))
        .font_weight(gpui::FontWeight::SEMIBOLD)
        .text_color(rgb(p.accent))
        .child(SharedString::from(label))
}

fn mono_chip(text: String) -> gpui::Div {
    let p = ui::palette();
    div()
        .px_1p5()
        .h(px(18.0))
        .flex()
        .items_center()
        .rounded_md()
        .bg(rgb(p.field_bg))
        .font_family(crate::chat_view::MONO)
        .text_size(px(11.0))
        .child(SharedString::from(text))
}

fn source_icon(label: &str) -> &'static str {
    match label {
        "Chat" => "icons/bubble.svg",
        "Screen review" => "icons/screen.svg",
        "Task" => "icons/check.svg",
        "Meeting" => "icons/transcripts.svg",
        "Automation" => "icons/clock.svg",
        "You" => "icons/person.svg",
        _ => "icons/sparkle.svg",
    }
}

fn icon_button(id: impl Into<gpui::ElementId>, icon: &'static str) -> gpui::Stateful<gpui::Div> {
    let p = ui::palette();
    div()
        .id(id)
        .size(px(24.0))
        .flex()
        .items_center()
        .justify_center()
        .rounded_md()
        .cursor_pointer()
        .hover(|s| s.bg(gpui::rgba((p.field_hover << 8) | 0x88)))
        .child(gpui::svg().path(icon).size(px(14.0)).text_color(rgb(p.muted)))
}

impl BrowseView {
    /// Opens a page of the list, or a page a link names. The trail above the page keeps the way back.
    pub(super) fn open_page(&mut self, id: String, title: String, cx: &mut Context<Self>) {
        self.trail.push((id.clone(), title));
        self.show_page(id, cx);
    }

    fn show_page(&mut self, id: String, cx: &mut Context<Self>) {
        self.page = None;
        self.adding = None;
        self.confirm_forget = false;
        self.on_host(
            cx,
            move |client| client.memory_page(&id).map_err(|e| e.to_string()),
            |this, page, _| this.page = Some(page),
        );
        cx.notify();
    }

    /// Back to the trail entry at `index`, or to the list when `index` is None.
    pub(super) fn pop_to(&mut self, index: Option<usize>, cx: &mut Context<Self>) {
        match index {
            None => {
                self.trail.clear();
                self.page = None;
                self.reload(cx);
            }
            Some(i) => {
                self.trail.truncate(i + 1);
                if let Some((id, _)) = self.trail.last().cloned() {
                    self.show_page(id, cx);
                }
            }
        }
        cx.notify();
    }

    fn pin(&mut self, fact: String, pinned: bool, cx: &mut Context<Self>) {
        let Some((id, _)) = self.trail.last().cloned() else { return };
        self.on_host(
            cx,
            move |client| {
                client.pin_fact(&fact, pinned).map_err(|e| e.to_string())?;
                client.memory_page(&id).map_err(|e| e.to_string())
            },
            |this, page, _| this.page = Some(page),
        );
    }

    fn forget_page(&mut self, id: String, cx: &mut Context<Self>) {
        if !self.confirm_forget {
            self.confirm_forget = true;
            cx.notify();
            return;
        }
        self.confirm_forget = false;
        self.on_host(
            cx,
            move |client| client.forget_memory_page(&id).map_err(|e| e.to_string()),
            |this, result, cx| match result {
                Ok(()) => this.pop_to(None, cx),
                Err(e) => this.rows = Some(Err(e)),
            },
        );
    }

    fn start_adding(&mut self, cx: &mut Context<Self>) {
        let input = cx.new(|cx| TextInput::new("Write the fact", cx));
        cx.subscribe(&input, |this, _, event: &InputEvent, cx| {
            if matches!(event, InputEvent::Submit) {
                this.submit_fact(cx);
            }
        })
        .detach();
        self.adding = Some(input);
        cx.notify();
    }

    fn submit_fact(&mut self, cx: &mut Context<Self>) {
        let (Some(input), Some((id, _))) = (self.adding.clone(), self.trail.last().cloned()) else { return };
        let text = input.read(cx).text().trim().to_string();
        if text.is_empty() {
            return;
        }
        self.adding = None;
        self.on_host(
            cx,
            move |client| {
                client.add_fact(&id, &text).map_err(|e| e.to_string())?;
                client.memory_page(&id).map_err(|e| e.to_string())
            },
            |this, page, _| this.page = Some(page),
        );
        cx.notify();
    }

    /// The Clean up sheet opens and runs the cleanup, which only proposes.
    pub(super) fn start_cleanup(&mut self, cx: &mut Context<Self>) {
        self.cleanup = Some(Cleanup { running: true, run: None, message: None });
        self.on_host(
            cx,
            |client| client.memory_cleanup().map_err(|e| e.to_string()),
            |this, run, _| {
                if let Some(sheet) = &mut this.cleanup {
                    sheet.running = false;
                    match run {
                        Ok(run) => {
                            sheet.message = if run.model_failed {
                                Some("The agent did not answer, so only the checks that need no agent ran.".into())
                            } else if run.proposals.is_empty() {
                                Some("Nothing to clean up.".into())
                            } else {
                                None
                            };
                            sheet.run = Some(run);
                        }
                        Err(e) => sheet.message = Some(e),
                    }
                }
            },
        );
        cx.notify();
    }

    fn answer_proposal(&mut self, id: String, apply: bool, cx: &mut Context<Self>) {
        let key = id.clone();
        self.on_host(
            cx,
            move |client| client.memory_cleanup_answer(&key, apply).map_err(|e| e.to_string()),
            move |this, result, cx| {
                if let Some(sheet) = &mut this.cleanup {
                    if let Some(run) = &mut sheet.run {
                        run.proposals.retain(|p| p.id != id);
                    }
                    sheet.message = match result {
                        Ok(text) if apply && !text.is_empty() => Some(text),
                        Ok(_) => None,
                        Err(e) => Some(e),
                    };
                }
                if apply {
                    this.reload(cx);
                }
            },
        );
    }

    /// The trail in the header: a back arrow, "Memory" and each page opened, the last one in the text colour.
    fn trail_header(&self, cx: &mut Context<Self>) -> gpui::Div {
        let p = ui::palette();
        let mut row = ui::view_header("").gap_2().child(
            div()
                .id("memory-back")
                .size(px(22.0))
                .flex()
                .items_center()
                .justify_center()
                .cursor_pointer()
                .child(gpui::svg().path("icons/chevron-left.svg").size(px(12.0)).text_color(rgb(p.muted)))
                .on_click(cx.listener(|this, _, _, cx| {
                    let up = this.trail.len().checked_sub(2);
                    this.pop_to(up, cx);
                })),
        );
        row = row.child(
            div()
                .id("memory-root")
                .text_size(px(15.0))
                .font_weight(gpui::FontWeight::MEDIUM)
                .text_color(rgb(p.accent))
                .cursor_pointer()
                .child("Memory")
                .on_click(cx.listener(|this, _, _, cx| this.pop_to(None, cx))),
        );
        let last = self.trail.len().saturating_sub(1);
        for (i, (_, title)) in self.trail.iter().enumerate() {
            row = row.child(gpui::svg().path("icons/chevron-right.svg").size(px(9.0)).text_color(rgb(p.muted)));
            row = if i == last {
                row.child(div().text_size(px(15.0)).font_weight(gpui::FontWeight::BOLD).child(SharedString::from(title.clone())))
            } else {
                row.child(
                    div()
                        .id(("trail", i))
                        .text_size(px(15.0))
                        .font_weight(gpui::FontWeight::MEDIUM)
                        .text_color(rgb(p.accent))
                        .cursor_pointer()
                        .child(SharedString::from(title.clone()))
                        .on_click(cx.listener(move |this, _, _, cx| this.pop_to(Some(i), cx))),
                )
            };
        }
        row
    }

    /// The page opened from the list.
    pub(super) fn render_page(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> gpui::AnyElement {
        let p = ui::palette();
        let offset = 0;
        let body = match &self.page {
            None => div().px_4().text_size(px(12.0)).text_color(rgb(p.muted)).child("Loading").into_any_element(),
            Some(Err(e)) => div().px_4().text_size(px(12.0)).text_color(rgb(p.bad)).child(SharedString::from(e.clone())).into_any_element(),
            Some(Ok(page)) => {
                let page = page.clone();
                self.page_body(&page, offset, cx)
            }
        };
        div()
            .id("memory-page")
            .track_focus(&self.focus)
            .size_full()
            .flex()
            .flex_col()
            .text_color(rgb(p.text))
            .child(self.trail_header(cx))
            .child(div().id("memory-body").flex_1().min_h_0().overflow_y_scroll().child(body))
            .into_any_element()
    }

    fn page_body(&mut self, page: &Page, offset: i32, cx: &mut Context<Self>) -> gpui::AnyElement {
        let p = ui::palette();
        let page_id = page.id.clone();
        let copy_text = memory::page_text(page);
        let forget_id = page.id.clone();
        let confirming = self.confirm_forget;
        let mut identity = div().flex().flex_wrap().gap_1p5();
        for value in page.aliases.iter().chain(page.identifiers.iter()) {
            identity = identity.child(mono_chip(value.clone()));
        }
        let header = div()
            .mx_4()
            .mt_3()
            .p_3()
            .rounded(px(10.0))
            .bg(ui::card_fill())
            .flex()
            .flex_col()
            .gap_1p5()
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .child(div().text_size(px(15.0)).font_weight(gpui::FontWeight::BOLD).child(SharedString::from(page.title.clone())))
                    .child(tag(page.type_label.clone()))
                    .child(div().flex_1())
                    .child(icon_button("page-copy", "icons/copy.svg").on_click(cx.listener(move |_, _, _, cx| {
                        cx.write_to_clipboard(gpui::ClipboardItem::new_string(copy_text.clone()));
                    })))
                    .child(
                        icon_button("page-forget", "icons/trash.svg")
                            .when(confirming, |b| b.w_auto().px_2().bg(gpui::rgba((p.bad << 8) | 0x33)))
                            .when(confirming, |b| b.child(div().text_size(px(11.0)).text_color(rgb(p.bad)).child("Press again to forget")))
                            .on_click(cx.listener(move |this, _, _, cx| this.forget_page(forget_id.clone(), cx))),
                    ),
            )
            .when(!page.aliases.is_empty() || !page.identifiers.is_empty(), |c| c.child(identity))
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .text_size(px(11.0))
                    .text_color(rgb(p.muted))
                    .child(SharedString::from(memory::meta_line(page, offset)))
                    .child(mono_chip(page_id.clone())),
            );
        let section = |label: String, count: usize| {
            div()
                .mx_4()
                .mt_3()
                .px_2()
                .h(px(22.0))
                .flex()
                .items_center()
                .rounded_md()
                .bg(gpui::rgba((p.field_bg << 8) | 0x99))
                .text_size(px(10.0))
                .font_weight(gpui::FontWeight::MEDIUM)
                .text_color(gpui::rgba((p.muted << 8) | 0xcc))
                .child(SharedString::from(format!("{}  {count}", label.to_uppercase())))
        };
        let mut facts = div().mx_4().mt_1().rounded(px(10.0)).bg(ui::card_fill()).flex().flex_col();
        for (ix, fact) in page.facts.iter().enumerate() {
            let (fid, pinned) = (fact.id.clone(), fact.pinned);
            let date = memory::fact_date(&fact.date);
            let chips = memory::source_chips(&fact.sources);
            facts = facts.child(
                div()
                    .flex_none()
                    .flex()
                    .gap_3()
                    .px_3()
                    .py_2()
                    .when(ix > 0, |r| r.border_t_1().border_color(ui::divider()))
                    .when(pinned, |r| r.bg(gpui::rgba((p.accent << 8) | 0x1f)))
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .flex()
                            .flex_col()
                            .gap_1()
                            .child(div().text_size(px(13.0)).whitespace_normal().child(SharedString::from(fact.text.clone())))
                            .child(
                                div()
                                    .flex()
                                    .items_center()
                                    .gap_2()
                                    .text_size(px(10.0))
                                    .text_color(rgb(p.muted))
                                    .child(SharedString::from(if pinned && !date.is_empty() { format!("Pinned \u{b7} {date}") } else if pinned { "Pinned".to_string() } else { date }))
                                    .children(chips.into_iter().map(|label| {
                                        div()
                                            .h(px(18.0))
                                            .px_1p5()
                                            .flex()
                                            .items_center()
                                            .gap_1()
                                            .rounded_md()
                                            .bg(gpui::rgba((p.accent << 8) | 0x24))
                                            .text_color(rgb(p.accent))
                                            .child(gpui::svg().path(source_icon(label)).size(px(10.0)).text_color(rgb(p.accent)))
                                            .child(label)
                                    })),
                            ),
                    )
                    .child(
                        icon_button(("pin", ix), if pinned { "icons/pin-fill.svg" } else { "icons/pin.svg" })
                            .on_click(cx.listener(move |this, _, _, cx| this.pin(fid.clone(), !pinned, cx))),
                    ),
            );
        }
        let adding = self.adding.clone();
        let add_row = div()
            .mx_4()
            .mt_1()
            .flex()
            .items_center()
            .gap_2()
            .children(adding.map(|input| {
                div()
                    .flex_1()
                    .flex()
                    .items_center()
                    .gap_2()
                    .child(div().flex_1().flex().child(ui::framed(input)))
                    .child(
                        div()
                            .id("add-fact-cancel")
                            .text_size(px(11.0))
                            .text_color(rgb(p.muted))
                            .cursor_pointer()
                            .child("Cancel")
                            .on_click(cx.listener(|this, _, _, cx| {
                                this.adding = None;
                                cx.notify();
                            })),
                    )
            }));
        let mut col = div()
            .pb_4()
            .flex()
            .flex_col()
            .child(header)
            .child(
                section("Facts".into(), page.facts.len()).child(div().flex_1()).child(
                    div()
                        .id("add-fact")
                        .flex()
                        .items_center()
                        .gap_1()
                        .text_size(px(11.0))
                        .text_color(rgb(p.accent))
                        .cursor_pointer()
                        .child(gpui::svg().path("icons/plus.svg").size(px(10.0)).text_color(rgb(p.accent)))
                        .child("Add fact")
                        .on_click(cx.listener(|this, _, _, cx| this.start_adding(cx))),
                ),
            )
            .child(add_row)
            .child(facts);
        if !page.earlier.is_empty() {
            let mut earlier = div().mx_4().mt_1().rounded(px(10.0)).bg(ui::card_fill()).flex().flex_col();
            for fact in &page.earlier {
                earlier = earlier.child(
                    div()
                        .px_3()
                        .py_1p5()
                        .text_size(px(12.0))
                        .text_color(rgb(p.muted))
                        .child(SharedString::from(fact.text.clone())),
                );
            }
            col = col.child(section("Earlier".into(), page.earlier.len())).child(earlier);
        }
        let links: usize = page.link_groups.iter().map(|g| g.links.len()).sum();
        if links > 0 {
            col = col.child(section("Links".into(), links));
            for (gi, group) in page.link_groups.iter().enumerate() {
                let mut card = div().mx_4().mt_1().rounded(px(10.0)).bg(ui::card_fill()).flex().flex_col().px_3().py_2().gap_1p5().child(
                    div().text_size(px(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).text_color(rgb(p.muted)).child(SharedString::from(group.title.clone())),
                );
                for (li, link) in group.links.iter().enumerate() {
                    let (id, name) = (link.id.clone(), link.name.clone());
                    let seen = memory_seen(&link.last_seen, self.now(), offset);
                    card = card.child(
                        div()
                            .id(("link", gi * 100 + li))
                            .flex()
                            .items_center()
                            .gap_2()
                            .cursor_pointer()
                            .child(
                                gpui::svg()
                                    .path(if link.kind == "project" { "icons/folder.svg" } else { "icons/person.svg" })
                                    .size(px(13.0))
                                    .text_color(rgb(p.accent)),
                            )
                            .child(div().text_size(px(13.0)).text_color(rgb(p.accent)).child(SharedString::from(link.name.clone())))
                            .child(tag(link.type_label.clone()))
                            .child(div().flex_1())
                            .child(
                                div()
                                    .text_size(px(10.0))
                                    .text_color(rgb(p.muted))
                                    .child(SharedString::from(format!("{} \u{b7} last seen {seen}", memory::mentions_text(link.mentions)))),
                            )
                            .child(gpui::svg().path("icons/chevron-right.svg").size(px(9.0)).text_color(rgb(p.muted)))
                            .on_click(cx.listener(move |this, _, _, cx| this.open_page(id.clone(), name.clone(), cx))),
                    );
                }
                col = col.child(card);
            }
        }
        col.into_any_element()
    }

    /// The sheet over the list: what the cleanup proposes, each with Approve and Skip.
    pub(super) fn cleanup_sheet(&mut self, cx: &mut Context<Self>) -> Option<gpui::AnyElement> {
        let p = ui::palette();
        let sheet = self.cleanup.as_ref()?;
        let running = sheet.running;
        let message = sheet.message.clone();
        let proposals = sheet.run.as_ref().map(|r| r.proposals.clone()).unwrap_or_default();
        let mut list = div().id("cleanup-list").flex_1().min_h_0().overflow_y_scroll().flex().flex_col().gap_2();
        for (ix, proposal) in proposals.into_iter().enumerate() {
            let (apply_id, skip_id) = (proposal.id.clone(), proposal.id.clone());
            list = list.child(
                div()
                    .flex_none()
                    .p_2()
                    .rounded(px(8.0))
                    .bg(rgb(p.field_bg))
                    .flex()
                    .flex_col()
                    .gap_1()
                    .child(div().text_size(px(12.5)).font_weight(gpui::FontWeight::MEDIUM).whitespace_normal().child(SharedString::from(proposal.title)))
                    .child(div().text_size(px(11.0)).text_color(rgb(p.muted)).whitespace_normal().child(SharedString::from(proposal.detail)))
                    .child(
                        div()
                            .flex()
                            .gap_1p5()
                            .child(small("approve", ix, "Approve", p.text).on_click(cx.listener(move |this, _, _, cx| this.answer_proposal(apply_id.clone(), true, cx))))
                            .child(small("skip", ix, "Skip", p.text).on_click(cx.listener(move |this, _, _, cx| this.answer_proposal(skip_id.clone(), false, cx)))),
                    ),
            );
        }
        Some(
            div()
                .absolute()
                .size_full()
                .occlude()
                .flex()
                .items_center()
                .justify_center()
                .bg(gpui::rgba(0x00000066))
                .child(
                    div()
                        .w(px(460.0))
                        .h(px(400.0))
                        .p_4()
                        .rounded(px(12.0))
                        .bg(rgb(p.content_bg))
                        .border_1()
                        .border_color(rgb(p.field_hover))
                        .flex()
                        .flex_col()
                        .gap_2()
                        .child(
                            div()
                                .flex()
                                .items_center()
                                .child(div().flex_1().text_size(px(15.0)).font_weight(gpui::FontWeight::BOLD).child("Clean up memory"))
                                .child(small("cleanup-done", 0, "Done", p.text).on_click(cx.listener(|this, _, _, cx| {
                                    this.cleanup = None;
                                    cx.notify();
                                }))),
                        )
                        .child(div().text_size(px(11.0)).text_color(rgb(p.muted)).child(if running {
                            "Looking for notes on the wrong page and duplicate pages".to_string()
                        } else {
                            message.unwrap_or_default()
                        }))
                        .child(list)
                        .child(div().flex().child(small("cleanup-again", 0, "Run again", p.text).on_click(cx.listener(|this, _, _, cx| {
                            if !this.cleanup.as_ref().is_some_and(|c| c.running) {
                                this.start_cleanup(cx);
                            }
                        })))),
                )
                .into_any_element(),
        )
    }
}

fn small(id: &'static str, ix: usize, label: &'static str, colour: u32) -> gpui::Stateful<gpui::Div> {
    let p = ui::palette();
    div()
        .id((id, ix))
        .h(px(20.0))
        .px_2()
        .flex()
        .items_center()
        .rounded_md()
        .bg(gpui::rgba((p.field_hover << 8) | 0xaa))
        .text_size(px(11.0))
        .text_color(rgb(colour))
        .cursor_pointer()
        .child(label)
}

/// "today", "yesterday" or "10. Dec" for the day a link was last seen.
fn memory_seen(iso: &str, now: i64, offset: i32) -> String {
    ironpet_shell_core::browse::memory_date(iso, now, offset).map(|d| d.to_lowercase().replace("dec", "Dec")).unwrap_or_default()
}

