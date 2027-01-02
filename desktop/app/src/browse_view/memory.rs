//! The Memory list's page and Clean up sheet: a page with its facts (pin, add), its links to other pages, and the sheet of what the
//! cleanup proposes. The Mac's Memory section is the reference.

use ironpet_shell_core::memory::{self, CleanupRun, Details, Fact, Page};
use ironpet_shell_core::nav::NavItem;

use gpui::{div, prelude::*, px, rgb, Context, Entity, SharedString, Window};

use super::{BrowseView, OpenSection};
use crate::host_view::HostView;
use crate::text_input::{InputEvent, TextInput};
use crate::ui;

/// The Clean up sheet.
pub(super) struct Cleanup {
    pub(super) running: bool,
    pub(super) run: Option<CleanupRun>,
    pub(super) message: Option<String>,
}

/// The merge picker: pages of the same kind, with a filter, and the ones ticked.
pub(super) struct Merge {
    filter: Entity<TextInput>,
    selected: Vec<String>,
}

/// What is open on the page: the editors, the toggles and the extra data the page shows.
#[derive(Default)]
pub(super) struct PageUi {
    pub(super) details: Option<Details>,
    pub(super) adding: Option<Entity<TextInput>>,
    add_error: Option<String>,
    editing: Option<(String, Entity<TextInput>)>,
    edit_error: Option<String>,
    renaming: Option<Entity<TextInput>>,
    rename_error: Option<String>,
    pub(super) confirm_forget: bool,
    confirm_forget_fact: Option<String>,
    show_all: bool,
    show_earlier: bool,
    banner_dismissed: bool,
    confirm_merge: bool,
    merge: Option<Merge>,
    copied: bool,
    note: Option<String>,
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
        .text_size(crate::ui::tpx(10.0))
        .font_weight(gpui::FontWeight::SEMIBOLD)
        .text_color(rgb(p.accent))
        .child(SharedString::from(label))
}

fn mono_chip(text: String) -> gpui::Div {
    div()
        .px_1p5()
        .h(px(18.0))
        .flex()
        .items_center()
        .rounded_md()
        .bg(crate::ui::field_fill())
        .font_family(crate::chat_view::MONO)
        .text_size(crate::ui::tpx(11.0))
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

    /// Reads the page and what the Mac shows beside it.
    fn show_page(&mut self, id: String, cx: &mut Context<Self>) {
        self.page = None;
        self.ui = PageUi::default();
        self.fetch_page(id, cx);
        cx.notify();
    }

    fn fetch_page(&mut self, id: String, cx: &mut Context<Self>) {
        self.on_host(
            cx,
            move |client| (client.memory_page(&id).map_err(|e| e.to_string()), client.memory_details(&id).ok()),
            |this, (page, details), _| {
                this.page = Some(page);
                this.ui.details = details;
            },
        );
    }

    fn refresh(&mut self, cx: &mut Context<Self>) {
        if let Some((id, _)) = self.trail.last().cloned() {
            self.fetch_page(id, cx);
        }
    }

    /// Back to the trail entry at `index`, or to the list when `index` is None.
    pub(super) fn pop_to(&mut self, index: Option<usize>, cx: &mut Context<Self>) {
        match index {
            None => {
                self.trail.clear();
                self.page = None;
                self.ui = PageUi::default();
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

    /// Runs a change on the host, then reads the page again. A refusal shows through `fail`.
    fn change(
        &mut self,
        cx: &mut Context<Self>,
        work: impl FnOnce(&ironpet_shell_core::client::Client) -> Result<(), String> + Send + 'static,
        ok: impl FnOnce(&mut Self) + 'static,
        fail: impl FnOnce(&mut Self, String) + 'static,
    ) {
        self.on_host(cx, work, move |this, result, cx| match result {
            Ok(()) => {
                ok(this);
                this.refresh(cx);
            }
            Err(e) => fail(this, e),
        });
    }

    fn pin(&mut self, fact: String, pinned: bool, cx: &mut Context<Self>) {
        self.change(cx, move |c| c.pin_fact(&fact, pinned).map_err(|e| e.to_string()), |_| {}, |t, e| t.ui.note = Some(e));
    }

    fn forget_page(&mut self, id: String, cx: &mut Context<Self>) {
        if !self.ui.confirm_forget {
            self.ui.confirm_forget = true;
            cx.notify();
            return;
        }
        self.ui.confirm_forget = false;
        self.on_host(
            cx,
            move |client| client.forget_memory_page(&id).map_err(|e| e.to_string()),
            |this, result, cx| match result {
                Ok(()) => this.pop_to(None, cx),
                Err(e) => this.ui.note = Some(e),
            },
        );
    }

    fn forget_fact(&mut self, fact: String, cx: &mut Context<Self>) {
        if self.ui.confirm_forget_fact.as_deref() != Some(fact.as_str()) {
            self.ui.confirm_forget_fact = Some(fact);
            cx.notify();
            return;
        }
        self.ui.confirm_forget_fact = None;
        self.change(cx, move |c| c.forget_fact(&fact).map_err(|e| e.to_string()), |_| {}, |t, e| t.ui.note = Some(e));
    }

    fn start_adding(&mut self, cx: &mut Context<Self>) {
        let input = cx.new(|cx| TextInput::multiline("Add a fact...", cx));
        self.ui.renaming = None;
        self.ui.editing = None;
        self.ui.add_error = None;
        self.ui.adding = Some(input);
        cx.notify();
    }

    fn submit_fact(&mut self, cx: &mut Context<Self>) {
        let (Some(input), Some((id, _))) = (self.ui.adding.clone(), self.trail.last().cloned()) else { return };
        let text = input.read(cx).text().trim().to_string();
        if text.is_empty() {
            return;
        }
        self.change(
            cx,
            move |c| c.add_fact(&id, &text).map(|_| ()).map_err(|e| e.to_string()),
            |t| t.ui.adding = None,
            |t, e| t.ui.add_error = Some(e),
        );
    }

    fn start_editing(&mut self, fact: &Fact, cx: &mut Context<Self>) {
        let text = fact.text.clone();
        let input = cx.new(|cx| {
            let mut i = TextInput::multiline("Fact", cx);
            i.set_text(&text, cx);
            i
        });
        self.ui.adding = None;
        self.ui.renaming = None;
        self.ui.edit_error = None;
        self.ui.editing = Some((fact.id.clone(), input));
        cx.notify();
    }

    fn submit_edit(&mut self, cx: &mut Context<Self>) {
        let Some((id, input)) = self.ui.editing.clone() else { return };
        let text = input.read(cx).text().trim().to_string();
        if text.is_empty() {
            return;
        }
        self.change(
            cx,
            move |c| c.edit_fact(&id, &text).map_err(|e| e.to_string()),
            |t| t.ui.editing = None,
            |t, e| t.ui.edit_error = Some(e),
        );
    }

    fn start_renaming(&mut self, current: String, cx: &mut Context<Self>) {
        let input = cx.new(|cx| {
            let mut i = TextInput::new("Page name", cx);
            i.set_text(&current, cx);
            i
        });
        cx.subscribe(&input, |this, _, event: &InputEvent, cx| {
            if matches!(event, InputEvent::Submit) {
                this.submit_rename(cx);
            }
        })
        .detach();
        self.ui.adding = None;
        self.ui.editing = None;
        self.ui.rename_error = None;
        self.ui.renaming = Some(input);
        cx.notify();
    }

    fn submit_rename(&mut self, cx: &mut Context<Self>) {
        let (Some(input), Some((id, _))) = (self.ui.renaming.clone(), self.trail.last().cloned()) else { return };
        let name = input.read(cx).text().trim().to_string();
        let is_me = matches!(&self.page, Some(Ok(p)) if p.kind == "me");
        if name.is_empty() && !is_me {
            return;
        }
        let shown = name.clone();
        self.change(
            cx,
            move |c| c.rename_memory_page(&id, &name).map_err(|e| e.to_string()),
            move |t| {
                t.ui.renaming = None;
                if !is_me {
                    if let Some(last) = t.trail.last_mut() {
                        last.1 = shown;
                    }
                }
            },
            |t, e| t.ui.rename_error = Some(e),
        );
    }

    fn remove_alias(&mut self, value: String, cx: &mut Context<Self>) {
        self.change(cx, move |c| c.remove_from_user(&value).map_err(|e| e.to_string()), |_| {}, |t, e| t.ui.note = Some(e));
    }

    /// Export page: the host sends the Markdown, and a save dialog asks where it goes.
    fn export_page(&mut self, cx: &mut Context<Self>) {
        let Some(details) = self.ui.details.clone() else { return };
        let dir = std::env::var_os("HOME").or_else(|| std::env::var_os("USERPROFILE")).map(std::path::PathBuf::from).unwrap_or_default();
        let hold = crate::ui::DialogHold::new();
        let picked = cx.prompt_for_new_path(&dir, Some(&memory::export_name(&details.name)));
        cx.spawn(async move |this, cx| {
            let result = picked.await;
            drop(hold);
            let _ = this.update(cx, |this, cx| {
                match result {
                    Ok(Ok(Some(path))) => {
                        this.ui.note = std::fs::write(&path, details.markdown.as_bytes()).err().map(|e| format!("Cannot save the page: {e}"));
                    }
                    Ok(Err(e)) => this.ui.note = Some(format!("Cannot open the save dialog: {e}")),
                    _ => {}
                }
                cx.notify();
            });
        })
        .detach();
    }

    fn open_merge(&mut self, cx: &mut Context<Self>) {
        let filter = cx.new(|cx| TextInput::new("Filter pages", cx));
        cx.observe(&filter, |_, _, cx| cx.notify()).detach();
        self.ui.merge = Some(Merge { filter, selected: Vec::new() });
        cx.notify();
    }

    fn do_merge(&mut self, pages: Vec<String>, cx: &mut Context<Self>) {
        let Some((id, _)) = self.trail.last().cloned() else { return };
        self.ui.merge = None;
        self.ui.confirm_merge = false;
        self.ui.banner_dismissed = true;
        self.change(cx, move |c| c.merge_memory_pages(&id, &pages).map_err(|e| e.to_string()), |_| {}, |t, e| t.ui.note = Some(e));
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
                .debug_selector(|| "memory-back".to_string())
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
                .text_size(crate::ui::tpx(15.0))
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
                row.child(div().text_size(crate::ui::tpx(15.0)).font_weight(gpui::FontWeight::BOLD).child(SharedString::from(title.clone())))
            } else {
                row.child(
                    div()
                        .id(("trail", i))
                        .text_size(crate::ui::tpx(15.0))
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
            None => div().px_4().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child("Loading").into_any_element(),
            Some(Err(e)) => div().px_4().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.bad)).child(SharedString::from(e.clone())).into_any_element(),
            Some(Ok(page)) => {
                let page = page.clone();
                self.page_body(&page, offset, cx)
            }
        };
        let merge = self.merge_sheet(cx);
        div()
            .id("memory-page")
            .track_focus(&self.focus)
            .on_key_down(cx.listener(|this, event: &gpui::KeyDownEvent, _, cx| {
                // Esc closes the merge sheet, then goes up one page of the trail, as the Mac's `.cancelAction`.
                if ui::is_escape(event) {
                    if this.ui.merge.take().is_none() {
                        let up = this.trail.len().checked_sub(2);
                        this.pop_to(up, cx);
                    }
                    cx.stop_propagation();
                    cx.notify();
                }
            }))
            .relative()
            .size_full()
            .flex()
            .flex_col()
            .text_color(rgb(p.text))
            .child(div().id("memory-body").flex_1().min_h_0().overflow_y_scroll().pt(ui::under_header(0.0)).px(ui::gutter(0.0)).child(body))
            .child(ui::pinned(self.trail_header(cx)))
            .children(merge)
            .into_any_element()
    }

    fn page_body(&mut self, page: &Page, offset: i32, cx: &mut Context<Self>) -> gpui::AnyElement {
        let p = ui::palette();
        let details = self.ui.details.clone().unwrap_or_default();
        let is_me = page.kind == "me";
        let copy_id = page.id.clone();
        let forget_id = page.id.clone();
        let rename_from = if is_me { details.user_name.clone().unwrap_or_default() } else { page.title.clone() };
        let confirming = self.ui.confirm_forget;
        let can_merge = !is_me && !memory::merge_candidates(self.rows.as_ref().and_then(|r| r.as_ref().ok()).map_or(&[][..], |r| r.as_slice()), &page.kind, &page.id).is_empty();

        let mut header = div().mx_4().mt_3().p_3().rounded(px(10.0)).bg(ui::card_fill()).flex().flex_col().gap_1p5().child(
            div()
                .flex()
                .items_center()
                .gap_2()
                .child(div().text_size(crate::ui::tpx(15.0)).font_weight(gpui::FontWeight::BOLD).child(SharedString::from(page.title.clone())))
                .child(tag(page.type_label.clone()))
                .child(div().flex_1())
                .child(icon_button("page-rename", "icons/pencil.svg").on_click(cx.listener(move |this, _, _, cx| this.start_renaming(rename_from.clone(), cx))))
                .when(can_merge, |r| r.child(icon_button("page-merge", "icons/merge.svg").on_click(cx.listener(|this, _, _, cx| this.open_merge(cx)))))
                .child(icon_button("page-copy", "icons/copy.svg").on_click(cx.listener(move |this, _, _, cx| {
                    cx.write_to_clipboard(gpui::ClipboardItem::new_string(copy_id.clone()));
                    this.ui.copied = true;
                    cx.notify();
                })))
                .child(icon_button("page-export", "icons/share.svg").on_click(cx.listener(|this, _, _, cx| this.export_page(cx))))
                .child(
                    icon_button("page-forget", "icons/trash.svg")
                        .when(confirming, |b| b.w_auto().px_2().bg(gpui::rgba((p.bad << 8) | 0x33)))
                        .when(confirming, |b| b.child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.bad)).child("Press again to forget")))
                        .on_click(cx.listener(move |this, _, _, cx| this.forget_page(forget_id.clone(), cx))),
                ),
        );
        if let Some(input) = self.ui.renaming.clone() {
            let hint = if let Some(e) = &self.ui.rename_error {
                (e.clone(), p.bad)
            } else if is_me {
                (format!("{} learns your name from your mail accounts and chats. Leave it empty to clear it.", ironpet_shell_core::background::sentence_name(&self.state.read(cx).chrome.pet_name)), p.muted)
            } else {
                (format!("Keeps \"{}\" as an alias and updates mentions in this page's facts.", page.title), p.muted)
            };
            header = header.child(
                div()
                    .flex()
                    .flex_col()
                    .gap_1()
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap_2()
                            .child(div().flex_1().flex().child(ui::framed(input)))
                            .child(small("rename-cancel", 0, "Cancel", p.text).on_click(cx.listener(|this, _, _, cx| {
                                this.ui.renaming = None;
                                cx.notify();
                            })))
                            .child(primary("rename-save", if is_me { "Save" } else { "Rename" }).on_click(cx.listener(|this, _, _, cx| this.submit_rename(cx)))),
                    )
                    .child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(hint.1)).child(SharedString::from(hint.0))),
            );
        }
        if let Some(relation) = details.relation.clone() {
            header = header.child(div().text_size(crate::ui::tpx(13.0)).text_color(rgb(p.muted)).child(SharedString::from(relation)));
        }
        if is_me {
            let name = details.user_name.clone();
            header = header.child(
                div()
                    .flex()
                    .gap_1p5()
                    .text_size(crate::ui::tpx(13.0))
                    .child(div().text_color(rgb(p.muted)).child("Name:"))
                    .child(match name {
                        Some(n) => div().child(SharedString::from(n)),
                        None => div().text_color(gpui::rgba((p.muted << 8) | 0x99)).child("not known yet"),
                    }),
            );
            let mut chips = div().flex().flex_wrap().gap_1p5();
            let values: Vec<(String, bool)> = page.aliases.iter().map(|v| (v.clone(), false)).chain(page.identifiers.iter().map(|v| (v.clone(), true))).collect();
            let any = !values.is_empty();
            for (i, (value, mono)) in values.into_iter().enumerate() {
                let remove = value.clone();
                let chip = div()
                    .h(px(20.0))
                    .px_1p5()
                    .flex()
                    .items_center()
                    .gap_1()
                    .rounded_md()
                    .bg(crate::ui::field_fill())
                    .text_size(crate::ui::tpx(12.0))
                    .when(mono, |c| c.font_family(crate::chat_view::MONO))
                    .child(SharedString::from(value))
                    .child(
                        div()
                            .id(("alias-x", i))
                            .cursor_pointer()
                            .child(gpui::svg().path("icons/x.svg").size(px(8.0)).text_color(rgb(p.muted)))
                            .on_click(cx.listener(move |this, _, _, cx| this.remove_alias(remove.clone(), cx))),
                    );
                chips = chips.child(chip);
            }
            if any {
                header = header.child(chips);
            }
        } else {
            if !page.aliases.is_empty() {
                header = header.child(
                    div()
                        .flex()
                        .gap_1p5()
                        .text_size(crate::ui::tpx(13.0))
                        .child(div().text_color(rgb(p.muted)).child(if page.aliases.len() == 1 { "Alias:" } else { "Aliases:" }))
                        .child(SharedString::from(page.aliases.join(", "))),
                );
            }
            if !page.identifiers.is_empty() {
                let mut ids = div().flex().flex_wrap().gap_1p5();
                for v in &page.identifiers {
                    ids = ids.child(mono_chip(v.clone()));
                }
                header = header.child(ids);
            }
        }
        header = header.child(
            div()
                .flex()
                .items_center()
                .gap_1()
                .text_size(crate::ui::tpx(11.0))
                .text_color(rgb(p.muted))
                .child(SharedString::from(format!("{} \u{b7}", memory::meta_line(page, offset))))
                .child(mono_chip(page.id.clone())),
        );
        if let Some(note) = self.ui.note.clone() {
            header = header.child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.bad)).child(SharedString::from(note)));
        }

        let section = |label: &str, count: usize| {
            div()
                .mx_4()
                .mt_3()
                .px_2()
                .h(px(22.0))
                .flex()
                .items_center()
                .rounded_md()
                .bg(gpui::rgba((p.field_bg << 8) | 0x99))
                .text_size(crate::ui::tpx(10.0))
                .font_weight(gpui::FontWeight::MEDIUM)
                .text_color(gpui::rgba((p.muted << 8) | 0xcc))
                .child(SharedString::from(format!("{}  {count}", label.to_uppercase())))
        };
        let mut col = div().pb_4().flex().flex_col().child(header);

        if !details.duplicates.is_empty() && !self.ui.banner_dismissed {
            let ids: Vec<String> = details.duplicates.iter().map(|d| d.id.clone()).collect();
            let confirm = self.ui.confirm_merge;
            col = col.child(
                div()
                    .mx_4()
                    .mt_2()
                    .px_3()
                    .py_2()
                    .rounded(px(10.0))
                    .bg(gpui::rgba((p.accent << 8) | 0x24))
                    .flex()
                    .items_center()
                    .gap_2()
                    .text_size(crate::ui::tpx(12.0))
                    .child(gpui::svg().path("icons/merge.svg").size(px(13.0)).text_color(rgb(p.accent)))
                    .child(
                        div()
                            .flex_1()
                            .flex()
                            .flex_wrap()
                            .items_center()
                            .child(SharedString::from(memory::duplicates_lead(&page.kind, details.duplicates.len())))
                            .children(details.duplicates.iter().enumerate().map(|(i, d)| {
                                let (open_id, open_name) = (d.id.clone(), d.name.clone());
                                div()
                                    .flex()
                                    .child(
                                        div()
                                            .id(("banner-link", i))
                                            .text_color(rgb(p.accent))
                                            .cursor_pointer()
                                            .child(SharedString::from(d.name.clone()))
                                            .on_click(cx.listener(move |this, _, _, cx| this.open_page(open_id.clone(), open_name.clone(), cx))),
                                    )
                                    .child(SharedString::from(format!(
                                        " ({}){}",
                                        memory::facts_text(d.facts.max(0) as usize),
                                        if i + 1 == details.duplicates.len() { "." } else { memory::duplicates_gap(i, details.duplicates.len()) }
                                    )))
                            })),
                    )
                    .child(
                        icon_button("banner-merge", "icons/merge.svg")
                            .when(confirm, |b| b.w_auto().px_2().bg(gpui::rgba((p.accent << 8) | 0x33)))
                            .when(confirm, |b| b.child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.accent)).child("Press again to merge")))
                            .on_click(cx.listener(move |this, _, _, cx| {
                                if this.ui.confirm_merge {
                                    this.do_merge(ids.clone(), cx);
                                } else {
                                    this.ui.confirm_merge = true;
                                    cx.notify();
                                }
                            })),
                    )
                    .child(
                        icon_button("banner-dismiss", "icons/x.svg").on_click(cx.listener(|this, _, _, cx| {
                            this.ui.banner_dismissed = true;
                            cx.notify();
                        })),
                    ),
            );
        }

        // Facts.
        col = col.child(
            section("Facts", page.facts.len()).child(div().flex_1()).child(
                div()
                    .id("add-fact")
                    .flex()
                    .items_center()
                    .gap_1()
                    .text_size(crate::ui::tpx(11.0))
                    .text_color(rgb(p.accent))
                    .cursor_pointer()
                    .child(gpui::svg().path("icons/plus.svg").size(px(10.0)).text_color(rgb(p.accent)))
                    .child("Add fact")
                    .on_click(cx.listener(|this, _, _, cx| this.start_adding(cx))),
            ),
        );
        let mut facts = div().mx_4().mt_1().rounded(px(10.0)).bg(ui::card_fill()).flex().flex_col();
        if let Some(input) = self.ui.adding.clone() {
            facts = facts.child(
                div().px_3().py_2().flex().flex_col().gap_2().child(ui::framed(input)).children(self.ui.add_error.clone().map(|e| div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.bad)).child(SharedString::from(e)))).child(
                    div()
                        .flex()
                        .justify_end()
                        .gap_2()
                        .child(small("add-cancel", 0, "Cancel", p.text).on_click(cx.listener(|this, _, _, cx| {
                            this.ui.adding = None;
                            cx.notify();
                        })))
                        .child(primary("add-save", "Save").on_click(cx.listener(|this, _, _, cx| this.submit_fact(cx)))),
                ),
            );
        }
        if page.facts.is_empty() && self.ui.adding.is_none() {
            facts = facts.child(div().p_3().text_size(crate::ui::tpx(13.0)).text_color(rgb(p.muted)).child("Nothing on this page yet."));
        }
        let shown = if self.ui.show_all { page.facts.len() } else { page.facts.len().min(memory::COLLAPSED_FACTS) };
        for (ix, fact) in page.facts.iter().take(shown).enumerate() {
            facts = facts.child(self.fact_row(ix, fact, cx));
        }
        if page.facts.len() > memory::COLLAPSED_FACTS {
            let all = self.ui.show_all;
            facts = facts.child(
                div()
                    .id("more-facts")
                    .h(px(34.0))
                    .px_3()
                    .flex()
                    .items_center()
                    .gap_2()
                    .border_t_1()
                    .border_color(ui::divider())
                    .text_size(crate::ui::tpx(12.0))
                    .text_color(rgb(p.muted))
                    .cursor_pointer()
                    .child(gpui::svg().path(if all { "icons/chevron-down.svg" } else { "icons/chevron-right.svg" }).size(px(9.0)).text_color(rgb(p.muted)))
                    .child(SharedString::from(memory::more_facts_text(page.facts.len(), all)))
                    .on_click(cx.listener(|this, _, _, cx| {
                        this.ui.show_all = !this.ui.show_all;
                        cx.notify();
                    })),
            );
        }
        col = col.child(facts);

        // Earlier.
        if !page.earlier.is_empty() {
            let open = self.ui.show_earlier;
            let mut earlier = div().mx_4().mt_1().rounded(px(10.0)).bg(ui::card_fill()).flex().flex_col().child(
                div()
                    .id("earlier-toggle")
                    .min_h(px(34.0))
                    .px_3()
                    .flex()
                    .items_center()
                    .gap_2()
                    .text_size(crate::ui::tpx(12.0))
                    .text_color(rgb(p.muted))
                    .cursor_pointer()
                    .child(gpui::svg().path(if open { "icons/chevron-down.svg" } else { "icons/chevron-right.svg" }).size(px(9.0)).text_color(rgb(p.muted)))
                    .child(SharedString::from(if open {
                        "Replaced facts, newest first".to_string()
                    } else if page.earlier.len() > 1 {
                        format!("Replaced facts, newest first: {} and {} more", page.earlier[0].text, page.earlier.len() - 1)
                    } else {
                        format!("Replaced facts, newest first: {}", page.earlier[0].text)
                    }))
                    .on_click(cx.listener(|this, _, _, cx| {
                        this.ui.show_earlier = !this.ui.show_earlier;
                        cx.notify();
                    })),
            );
            if open {
                for fact in &page.earlier {
                    earlier = earlier.child(
                        div()
                            .px_3()
                            .py_2()
                            .border_t_1()
                            .border_color(ui::divider())
                            .flex()
                            .flex_col()
                            .gap_1()
                            .child(div().text_size(crate::ui::tpx(13.0)).text_color(rgb(p.muted)).line_through().whitespace_normal().child(SharedString::from(fact.text.clone())))
                            .child(
                                div()
                                    .flex()
                                    .items_center()
                                    .gap_2()
                                    .text_size(crate::ui::tpx(10.0))
                                    .text_color(rgb(p.muted))
                                    .child(SharedString::from(memory::fact_date(&fact.date)))
                                    .children(self.source_chips(fact, cx)),
                            ),
                    );
                }
            }
            col = col.child(section("Earlier", page.earlier.len())).child(earlier);
        }

        // Inbox items that name the page.
        if !page.inbox.is_empty() {
            col = col.child(section("Inbox", page.inbox.len()));
            let mut card = div().mx_4().mt_1().rounded(px(10.0)).bg(ui::card_fill()).flex().flex_col();
            for (i, item) in page.inbox.iter().enumerate() {
                card = card.child(
                    div()
                        .id(("inbox", i))
                        .h(px(34.0))
                        .px_3()
                        .flex()
                        .items_center()
                        .gap_2()
                        .cursor_pointer()
                        .when(i > 0, |r| r.border_t_1().border_color(ui::divider()))
                        .child(gpui::svg().path("icons/check.svg").size(px(13.0)).text_color(rgb(p.muted)))
                        .child(div().flex_1().text_size(crate::ui::tpx(13.0)).child(SharedString::from(item.title.clone())))
                        .child(gpui::svg().path("icons/chevron-right.svg").size(px(9.0)).text_color(rgb(p.muted)))
                        .on_click(cx.listener(|_, _, _, cx| cx.emit(OpenSection(NavItem::Actions)))),
                );
            }
            col = col.child(card);
        }

        // Links.
        let links: usize = page.link_groups.iter().map(|g| g.links.len()).sum();
        if links > 0 {
            col = col.child(section("Links", links));
            let mut card = div().mx_4().mt_1().rounded(px(10.0)).bg(ui::card_fill()).flex().flex_col().px_3().py_2().gap_1p5();
            for (gi, group) in page.link_groups.iter().enumerate() {
                card = card.child(div().text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).text_color(rgb(p.muted)).child(SharedString::from(group.title.clone())));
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
                            .child(gpui::svg().path(if link.kind == "project" { "icons/folder.svg" } else { "icons/person.svg" }).size(px(13.0)).text_color(rgb(p.accent)))
                            .child(div().text_size(crate::ui::tpx(13.0)).text_color(rgb(p.accent)).child(SharedString::from(link.name.clone())))
                            .child(tag(link.type_label.clone()))
                            .child(div().flex_1())
                            .child(div().text_size(crate::ui::tpx(10.0)).text_color(rgb(p.muted)).child(SharedString::from(format!("{} \u{b7} last seen {seen}", memory::mentions_text(link.mentions)))))
                            .child(gpui::svg().path("icons/chevron-right.svg").size(px(9.0)).text_color(rgb(p.muted)))
                            .on_click(cx.listener(move |this, _, _, cx| this.open_page(id.clone(), name.clone(), cx))),
                    );
                }
            }
            col = col.child(card);
        }
        col.into_any_element()
    }

    /// The source chips under a fact. One opens the section it names.
    fn source_chips(&self, fact: &Fact, cx: &mut Context<Self>) -> Vec<gpui::AnyElement> {
        let p = ui::palette();
        let mut out = Vec::new();
        for (ci, label) in memory::source_chips(&fact.sources).into_iter().enumerate() {
            let target = memory::source_nav(label);
            let id = gpui::ElementId::from(SharedString::from(format!("src-{}-{ci}", fact.id)));
            out.push(
                div()
                    .id(id)
                    .h(px(18.0))
                    .px_1p5()
                    .flex()
                    .items_center()
                    .gap_1()
                    .rounded_md()
                    .bg(gpui::rgba((p.accent << 8) | 0x24))
                    .text_color(rgb(p.accent))
                    .when(target.is_some(), |c| c.cursor_pointer())
                    .child(gpui::svg().path(source_icon(label)).size(px(10.0)).text_color(rgb(p.accent)))
                    .child(label)
                    .when_some(target, |c, nav| c.on_click(cx.listener(move |_, _, _, cx| cx.emit(OpenSection(nav)))))
                    .into_any_element(),
            );
        }
        out
    }

    /// One fact: the text, the day and sources, hover edit and forget, the pin, or its editor.
    fn fact_row(&mut self, ix: usize, fact: &Fact, cx: &mut Context<Self>) -> gpui::AnyElement {
        let p = ui::palette();
        let pinned = fact.pinned;
        let tint = |r: gpui::Div| r.when(pinned, |r| r.bg(gpui::rgba((p.accent << 8) | 0x1f)));
        if let Some((id, input)) = self.ui.editing.clone() {
            if id == fact.id {
                return tint(div().flex_none().px_3().py_2().flex().flex_col().gap_2().when(ix > 0, |r| r.border_t_1().border_color(ui::divider())))
                    .child(ui::framed(input))
                    .children(self.ui.edit_error.clone().map(|e| div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.bad)).child(SharedString::from(e))))
                    .child(
                        div()
                            .flex()
                            .justify_end()
                            .gap_2()
                            .child(small("edit-cancel", ix, "Cancel", p.text).on_click(cx.listener(|this, _, _, cx| {
                                this.ui.editing = None;
                                cx.notify();
                            })))
                            .child(primary("edit-save", "Save").on_click(cx.listener(|this, _, _, cx| this.submit_edit(cx)))),
                    )
                    .into_any_element();
            }
        }
        let date = memory::fact_date(&fact.date);
        let group = SharedString::from(format!("fact-{ix}"));
        let (pin_id, edit_fact, forget_id) = (fact.id.clone(), fact.clone(), fact.id.clone());
        let forgetting = self.ui.confirm_forget_fact.as_deref() == Some(fact.id.as_str());
        let chips = self.source_chips(fact, cx);
        tint(div().flex_none().group(group.clone()).flex().gap_3().px_3().py_2().when(ix > 0, |r| r.border_t_1().border_color(ui::divider())))
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .flex_col()
                    .gap_1()
                    .child(div().text_size(crate::ui::tpx(13.0)).whitespace_normal().child(SharedString::from(fact.text.clone())))
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap_2()
                            .text_size(crate::ui::tpx(10.0))
                            .text_color(rgb(p.muted))
                            .child(SharedString::from(if pinned && !date.is_empty() { format!("Pinned \u{b7} {date}") } else if pinned { "Pinned".to_string() } else { date }))
                            .children(chips),
                    ),
            )
            .child(
                div()
                    .flex()
                    .items_start()
                    .child(
                        div()
                            .flex()
                            .when(!forgetting, |d| d.invisible().group_hover(group, |s| s.visible()))
                            .child(icon_button(("fact-edit", ix), "icons/pencil.svg").on_click(cx.listener(move |this, _, _, cx| this.start_editing(&edit_fact, cx))))
                            .child(
                                icon_button(("fact-forget", ix), "icons/trash.svg")
                                    .when(forgetting, |b| b.w_auto().px_2().bg(gpui::rgba((p.bad << 8) | 0x33)))
                                    .when(forgetting, |b| b.child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.bad)).child("Press again to forget")))
                                    .on_click(cx.listener(move |this, _, _, cx| this.forget_fact(forget_id.clone(), cx))),
                            ),
                    )
                    .child(
                        icon_button(("pin", ix), if pinned { "icons/pin-fill.svg" } else { "icons/pin.svg" })
                            .on_click(cx.listener(move |this, _, _, cx| this.pin(pin_id.clone(), !pinned, cx))),
                    ),
            )
            .into_any_element()
    }

    /// The merge picker over a page: pages of the same kind with a filter and ticks.
    pub(super) fn merge_sheet(&mut self, cx: &mut Context<Self>) -> Option<gpui::AnyElement> {
        let p = ui::palette();
        let merge = self.ui.merge.as_ref()?;
        let Some(Ok(page)) = &self.page else { return None };
        let rows: Vec<ironpet_shell_core::browse::Row> = self.rows.as_ref().and_then(|r| r.as_ref().ok()).cloned().unwrap_or_default();
        let needle = merge.filter.read(cx).text().trim().to_lowercase();
        let selected = merge.selected.clone();
        let filter = merge.filter.clone();
        let title = page.title.clone();
        let kind_label = page.type_label.to_lowercase();
        let candidates: Vec<_> = memory::merge_candidates(&rows, &page.kind, &page.id)
            .into_iter()
            .filter(|r| needle.is_empty() || r.title.to_lowercase().contains(&needle) || r.subtitle.to_lowercase().contains(&needle))
            .cloned()
            .collect();
        let mut list = div().id("merge-list").flex_1().min_h_0().overflow_y_scroll().flex().flex_col().gap_1p5();
        if candidates.is_empty() {
            list = list.child(div().py_2().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child("No matching pages."));
        }
        for (i, row) in candidates.into_iter().enumerate() {
            let picked = selected.contains(&row.id);
            let id = row.id.clone();
            list = list.child(
                div()
                    .id(("merge-row", i))
                    .flex_none()
                    .px_2p5()
                    .py_1p5()
                    .rounded(px(8.0))
                    .bg(if picked { gpui::rgba((p.accent << 8) | 0x1f) } else { gpui::rgba((p.field_bg << 8) | 0xff) })
                    .flex()
                    .items_center()
                    .gap_2()
                    .cursor_pointer()
                    .child(gpui::svg().path(if picked { "icons/check-circle.svg" } else { "icons/circle.svg" }).size(px(14.0)).text_color(rgb(if picked { p.accent } else { p.muted })))
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .flex()
                            .flex_col()
                            .child(div().text_size(crate::ui::tpx(13.0)).font_weight(gpui::FontWeight::MEDIUM).child(SharedString::from(row.title.clone())))
                            .child(div().text_size(crate::ui::tpx(10.0)).text_color(rgb(p.muted)).child(SharedString::from(row.subtitle.clone()))),
                    )
                    .child(div().text_size(crate::ui::tpx(10.0)).text_color(rgb(p.muted)).child(SharedString::from(row.count_label.clone().unwrap_or_default())))
                    .on_click(cx.listener(move |this, _, _, cx| {
                        if let Some(m) = &mut this.ui.merge {
                            if let Some(at) = m.selected.iter().position(|s| *s == id) {
                                m.selected.remove(at);
                            } else {
                                m.selected.push(id.clone());
                            }
                        }
                        cx.notify();
                    })),
            );
        }
        let count = selected.len();
        let chosen = selected.clone();
        Some(ui::dialog(
            div()
                .flex()
                .items_center()
                .child(div().flex_1().text_size(crate::ui::tpx(15.0)).font_weight(gpui::FontWeight::BOLD).child(SharedString::from(format!("Merge into {title}"))))
                .child(ui::dialog_button_view(("merge-cancel", 0usize), "Cancel").on_click(cx.listener(|this, _, _, cx| {
                    this.ui.merge = None;
                    cx.notify();
                })))
                .into_any_element(),
            vec![
                ui::framed(filter).flex_none().into_any_element(),
                list.into_any_element(),
                div()
                    .text_size(crate::ui::tpx(10.0))
                    .text_color(rgb(p.muted))
                    .whitespace_normal()
                    .child(SharedString::from(format!("Moves facts and links onto {title}, keeps their names as aliases, and deletes the merged pages. This cannot be undone. Only {kind_label} pages are listed.")))
                    .into_any_element(),
                div()
                    .flex()
                    .justify_end()
                    .child(
                        primary("merge-go", "Merge")
                            .when(count == 0, |b| b.opacity(0.4))
                            .child(SharedString::from(if count == 1 { " 1 page".to_string() } else { format!(" {count} pages") }))
                            .on_click(cx.listener(move |this, _, _, cx| {
                                if !chosen.is_empty() {
                                    this.do_merge(chosen.clone(), cx);
                                }
                            })),
                    )
                    .into_any_element(),
            ],
        ))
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
                    .bg(crate::ui::field_fill())
                    .flex()
                    .flex_col()
                    .gap_1()
                    .child(div().text_size(crate::ui::tpx(12.5)).font_weight(gpui::FontWeight::MEDIUM).whitespace_normal().child(SharedString::from(proposal.title)))
                    .child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).whitespace_normal().child(SharedString::from(proposal.detail)))
                    .child(
                        div()
                            .flex()
                            .gap_1p5()
                            .child(ui::dialog_button_view(("approve", ix), "Approve").on_click(cx.listener(move |this, _, _, cx| this.answer_proposal(apply_id.clone(), true, cx))))
                            .child(ui::dialog_button_view(("skip", ix), "Skip").on_click(cx.listener(move |this, _, _, cx| this.answer_proposal(skip_id.clone(), false, cx)))),
                    ),
            );
        }
        Some(
            ui::dialog_scrim()
                .child(
                    ui::dialog_card(460.0)
                        .h(px(400.0))
                        .flex()
                        .flex_col()
                        .gap_2()
                        .child(
                            div()
                                .flex()
                                .items_center()
                                .child(div().flex_1().text_size(crate::ui::tpx(15.0)).font_weight(gpui::FontWeight::BOLD).child("Clean up memory"))
                                .child(ui::dialog_button_view(("cleanup-done", 0usize), "Done").on_click(cx.listener(|this, _, _, cx| {
                                    this.cleanup = None;
                                    cx.notify();
                                }))),
                        )
                        .child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(if running {
                            "Looking for notes on the wrong page and duplicate pages".to_string()
                        } else {
                            message.unwrap_or_default()
                        }))
                        .child(list)
                        .child(div().flex().child(ui::dialog_button_view(("cleanup-again", 0usize), "Run again").on_click(cx.listener(|this, _, _, cx| {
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
    div()
        .id((id, ix))
        .h(px(20.0))
        .px_2()
        .flex()
        .items_center()
        .rounded_md()
        .bg(crate::ui::quiet_fill())
        .text_size(crate::ui::tpx(11.0))
        .text_color(rgb(colour))
        .cursor_pointer()
        .child(label)
}

/// "today", "yesterday" or "10. Dec" for the day a link was last seen.
fn memory_seen(iso: &str, now: i64, offset: i32) -> String {
    ironpet_shell_core::browse::memory_date(iso, now, offset).map(|d| d.to_lowercase().replace("dec", "Dec")).unwrap_or_default()
}


fn primary(id: &'static str, label: &'static str) -> gpui::Stateful<gpui::Div> {
    let p = ui::palette();
    div()
        .id(id)
        .h(px(20.0))
        .px_2()
        .flex()
        .items_center()
        .rounded_md()
        .bg(rgb(p.accent))
        .text_size(crate::ui::tpx(11.0))
        .font_weight(gpui::FontWeight::SEMIBOLD)
        .text_color(gpui::white())
        .cursor_pointer()
        .child(label)
}

#[cfg(test)]
mod tests {
    use std::sync::mpsc::channel;

    use gpui::TestAppContext;

    use super::*;
    use crate::browse_view::Kind;

    #[gpui::test]
    fn a_memory_page_has_its_back_arrow_in_the_title_bar_and_esc_goes_up_the_trail(cx: &mut TestAppContext) {
        let (tx, _rx) = channel();
        let state = cx.new(|_| crate::state::AppState::new(tx));
        let page: ironpet_shell_core::memory::Page = serde_json::from_str(r#"{"id":"p1","type":"person","title":"Maya Chen"}"#).unwrap();
        let (view, vcx) = cx.add_window_view(|window, cx| {
            let mut view = BrowseView::new(state.clone(), Kind::Memory, window, cx);
            view.trail = vec![("p1".into(), "Maya Chen".into())];
            view.page = Some(Ok(page));
            view
        });
        ui::set_content_width(1000.0);
        vcx.simulate_resize(gpui::size(px(1000.0), px(700.0)));
        vcx.run_until_parked();
        let (bar, back) = (vcx.debug_bounds("title-bar").expect("the bar"), vcx.debug_bounds("memory-back").expect("the back arrow"));
        assert!(bar.contains(&back.origin) && bar.contains(&back.bottom_right()), "the back arrow is in the bar");
        assert!(back.left() < bar.left() + px(40.0), "at its left edge");
        let focus = view.read_with(vcx, |view, _| view.focus.clone());
        vcx.update(|window, cx| window.focus(&focus, cx));
        vcx.simulate_keystrokes("escape");
        assert!(view.read_with(vcx, |view, _| view.trail.is_empty()), "Esc went up to the list");
        ui::set_content_width(0.0);
    }
}
