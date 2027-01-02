//! The Notifications screen: everything the pet showed in a bubble, newest first, with the Type and Source menus, the mark-all-read
//! icon, search, and one notification in full with its links. The Mac's `NotificationsSection` is the reference.

use std::time::Duration;

use ironpet_shell_core::client::{host_message, Client};
use ironpet_shell_core::notifications::{self as model, Detail, List};
use ironpet_shell_core::transcript;

use gpui::{div, prelude::*, px, rgb, rgba, AnyElement, Context, Entity, EventEmitter, FocusHandle, Focusable, SharedString, Window};

use crate::browse_view::OpenSection;
use crate::state::AppState;
use crate::tasks_view::open_in_browser;
use crate::text_input::TextInput;
use crate::ui;

/// Which of the two menus is open.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Menu {
    Type,
    Source,
}

pub struct NotificationsView {
    state: Entity<AppState>,
    list: Option<Result<List, String>>,
    search: Entity<TextInput>,
    focus: FocusHandle,
    kind: Option<String>,
    source: Option<String>,
    menu: Option<Menu>,
    open: Option<(String, Option<Result<Detail, String>>)>,
    now: Option<i64>,
}

impl EventEmitter<OpenSection> for NotificationsView {}

impl Focusable for NotificationsView {
    fn focus_handle(&self, _: &gpui::App) -> FocusHandle {
        self.focus.clone()
    }
}

impl NotificationsView {
    pub fn new(state: Entity<AppState>, cx: &mut Context<Self>) -> Self {
        let search = cx.new(|cx| TextInput::new("Search", cx));
        cx.observe(&search, |_, _, cx| cx.notify()).detach();
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
        let mut view = Self {
            state,
            list: None,
            search,
            focus: cx.focus_handle(),
            kind: None,
            source: None,
            menu: None,
            open: None,
            now: None,
        };
        view.reload(cx);
        // A bubble that shows while this page is open appears without leaving and coming back.
        cx.spawn(async move |this, cx| loop {
            cx.background_executor().timer(Duration::from_secs(5)).await;
            if this.update(cx, |this, cx| this.reload(cx)).is_err() {
                break;
            }
        })
        .detach();
        view
    }

    /// A view with a list read before, for previews.
    #[cfg(feature = "previews")]
    pub fn for_preview(state: Entity<AppState>, list: List, open: Option<(String, Detail)>, menu: u8, cx: &mut Context<Self>) -> Self {
        let mut view = Self::new(state, cx);
        view.now = ironpet_shell_core::inbox::epoch("2026-12-14T09:44:00Z");
        view.list = Some(Ok(list));
        view.open = open.map(|(id, detail)| (id, Some(Ok(detail))));
        view.menu = match menu {
            1 => Some(Menu::Type),
            2 => Some(Menu::Source),
            _ => None,
        };
        view
    }

    fn on_host<T: Send + 'static>(
        &mut self,
        cx: &mut Context<Self>,
        work: impl FnOnce(&Client) -> T + Send + 'static,
        done: impl FnOnce(&mut Self, T, &mut Context<Self>) + 'static,
    ) {
        let Some(setup) = self.state.read(cx).setup.clone() else { return };
        let task = cx.background_spawn(async move { work(&setup.client) });
        cx.spawn(async move |this, cx| {
            let value = task.await;
            let _ = this.update(cx, |this, cx| {
                done(this, value, cx);
                cx.notify();
            });
        })
        .detach();
    }

    pub fn reload(&mut self, cx: &mut Context<Self>) {
        if self.now.is_some() {
            return;
        }
        let (kind, source) = (self.kind.clone(), self.source.clone());
        let (asked_kind, asked_source) = (kind.clone(), source.clone());
        self.on_host(
            cx,
            move |c| c.notifications(kind.as_deref(), source.as_deref()).map_err(|e| host_message(&e)),
            move |this, list, cx| {
                // An answer for a filter the person has since changed is dropped.
                if this.kind != asked_kind || this.source != asked_source {
                    return;
                }
                if let Ok(l) = &list {
                    let unread = l.unread;
                    this.state.update(cx, |s, cx| {
                        s.counts.notifications = unread;
                        cx.notify();
                    });
                }
                this.list = Some(list);
            },
        );
    }

    /// Opens one notification, as a click on its toast does. The filters are cleared first so it is in the list.
    pub fn show(&mut self, id: String, cx: &mut Context<Self>) {
        self.kind = None;
        self.source = None;
        self.select(id, cx);
    }

    fn select(&mut self, id: String, cx: &mut Context<Self>) {
        self.open = Some((id.clone(), None));
        let key = id.clone();
        self.on_host(
            cx,
            move |c| {
                // Opening a row marks it read, as on the Mac.
                let _ = c.mark_notification_read(&key);
                c.notification(&key).map_err(|e| host_message(&e))
            },
            move |this, detail, cx| {
                if this.open.as_ref().is_some_and(|(open, _)| *open == id) {
                    this.open = Some((id, Some(detail)));
                }
                this.reload(cx);
            },
        );
        cx.notify();
    }

    fn mark_all_read(&mut self, cx: &mut Context<Self>) {
        self.on_host(cx, |c| c.mark_all_notifications_read().map_err(|e| host_message(&e)), |this, _, cx| this.reload(cx));
    }

    fn set_filter(&mut self, kind: Option<Option<String>>, source: Option<Option<String>>, cx: &mut Context<Self>) {
        if let Some(k) = kind {
            self.kind = k;
        }
        if let Some(s) = source {
            self.source = s;
        }
        self.menu = None;
        self.reload(cx);
        cx.notify();
    }

    fn open_link(&mut self, link: &model::Link, cx: &mut Context<Self>) {
        if let Some(section) = link.section() {
            cx.emit(OpenSection(section));
            return;
        }
        match link.kind.as_str() {
            "url" => {
                if link.reference.starts_with("http://") || link.reference.starts_with("https://") {
                    open_in_browser(&link.reference);
                }
            }
            // A script or an agent wrote the path, so it is shown in the file manager and never opened.
            "file" => self.state.update(cx, |state, cx| state.open_server_path(&link.reference, true, cx)),
            _ => {}
        }
    }
}

fn chip(text: String, colour: u32) -> gpui::Div {
    div()
        .px_2()
        .h(px(20.0))
        .flex()
        .items_center()
        .rounded_full()
        .bg(rgba((colour << 8) | 0x2e))
        .text_size(crate::ui::tpx(11.0))
        .font_weight(gpui::FontWeight::SEMIBOLD)
        .text_color(rgb(colour))
        .child(SharedString::from(text))
}

impl NotificationsView {
    fn menu_button(&self, id: &'static str, icon: &'static str, label: String, on: Menu, cx: &mut Context<Self>) -> gpui::Stateful<gpui::Div> {
        let p = ui::palette();
        div()
            .id(id)
            .h(px(24.0))
            .px_1p5()
            .flex()
            .items_center()
            .gap_1p5()
            .rounded_md()
            .cursor_pointer()
            .text_size(crate::ui::tpx(12.0))
            .hover(|s| s.bg(crate::ui::hover_fill()))
            .child(gpui::svg().path(icon).size(px(12.0)).text_color(rgb(p.text)))
            .child(SharedString::from(label))
            .child(gpui::svg().path("icons/chevron-down.svg").size(px(9.0)).text_color(rgb(p.muted)))
            .on_click(cx.listener(move |this, _, window, cx| {
                this.menu = if this.menu == Some(on) { None } else { Some(on) };
                window.focus(&this.focus, cx);
                cx.notify();
            }))
    }

    /// The dropdown of the open menu: "All types" or "All sources", a rule, then one entry each with a check on the chosen one.
    fn menu_popover(&self, list: &List, menu: Menu, cx: &mut Context<Self>) -> Option<AnyElement> {
        let p = ui::palette();
        let (all, current, entries): (&str, Option<&String>, Vec<(String, String)>) = match menu {
            Menu::Type => ("All types", self.kind.as_ref(), list.types.iter().map(|t| (t.id.clone(), t.title.clone())).collect()),
            Menu::Source => ("All sources", self.source.as_ref(), list.sources.iter().map(|s| (s.clone(), model::source_title(s))).collect()),
        };
        let row = |id: (&'static str, usize), label: String, chosen: bool| {
            div()
                .id(id)
                .h(px(26.0))
                .px_2()
                .flex()
                .items_center()
                .gap_2()
                .rounded_md()
                .text_size(crate::ui::tpx(13.0))
                .cursor_pointer()
                .hover(|s| s.bg(crate::ui::hover_fill()))
                .child(div().w(px(12.0)).when(chosen, |c| c.child(gpui::svg().path("icons/check.svg").size(px(11.0)).text_color(rgb(p.text)))))
                .child(SharedString::from(label))
        };
        let tag = if menu == Menu::Type { "type" } else { "source" };
        let ids: [&'static str; 2] = if menu == Menu::Type { ["type-all", "type-item"] } else { ["source-all", "source-item"] };
        let mut column = div()
            .debug_selector(|| "notifications-menu".to_string())
            .min_w(px(160.0))
            .p_1()
            .rounded(px(8.0))
            .bg(ui::popover_bg())
            .border_1()
            .border_color(ui::popover_edge())
            .shadow_md()
            .flex()
            .flex_col()
            .child(row((ids[0], 0), all.to_string(), current.is_none()).on_click(cx.listener(move |this, _, _, cx| {
                if tag == "type" {
                    this.set_filter(Some(None), None, cx);
                } else {
                    this.set_filter(None, Some(None), cx);
                }
            })))
            .child(div().my_1().h(px(1.0)).bg(ui::divider()));
        for (ix, (id, label)) in entries.into_iter().enumerate() {
            let chosen = current == Some(&id);
            column = column.child(row((ids[1], ix), label, chosen).on_click(cx.listener(move |this, _, _, cx| {
                if tag == "type" {
                    this.set_filter(Some(Some(id.clone())), None, cx);
                } else {
                    this.set_filter(None, Some(Some(id.clone())), cx);
                }
            })));
        }
        Some(column.into_any_element())
    }

    /// A filter button with its list under it while its menu is open.
    fn menu_control(&self, id: &'static str, icon: &'static str, label: String, on: Menu, cx: &mut Context<Self>) -> gpui::Div {
        let button = self.menu_button(id, icon, label, on, cx);
        let panel = match &self.list {
            Some(Ok(l)) if self.menu == Some(on) => self.menu_popover(l, on, cx),
            _ => None,
        };
        let view = cx.entity().downgrade();
        ui::dropdown((id, 1usize), button, ui::Edge::Right, panel, move |_, app| {
            let _ = view.update(app, |this, cx| {
                this.menu = None;
                cx.notify();
            });
        })
        .flex_none()
    }

    fn render_list(&mut self, cx: &mut Context<Self>) -> AnyElement {
        let p = ui::palette();
        let query = self.search.read(cx).text().to_string();
        let now = self.now.unwrap_or_else(ironpet_shell_core::inbox::now);
        let (unread, type_label, source_label) = match &self.list {
            Some(Ok(l)) => (
                l.unread,
                self.kind.as_deref().map(|k| model::type_title(k, &l.types)).unwrap_or_else(|| "Type".into()),
                self.source.as_deref().map(model::source_title).unwrap_or_else(|| "Source".into()),
            ),
            _ => (0, "Type".into(), "Source".into()),
        };
        let header = ui::view_header("Notifications")
            .child(div().flex_1())
            .child(self.menu_control("type-menu", "icons/filter.svg", type_label, Menu::Type, cx))
            .child(self.menu_control("source-menu", "icons/person-circle.svg", source_label, Menu::Source, cx))
            .child(
                div()
                    .id("mark-all-read")
                    .size(px(24.0))
                    .flex()
                    .items_center()
                    .justify_center()
                    .rounded_md()
                    .when(unread > 0, |b| b.cursor_pointer().hover(|s| s.bg(crate::ui::hover_fill())))
                    .opacity(if unread > 0 { 1.0 } else { 0.4 })
                    .child(gpui::svg().path("icons/envelope-open.svg").size(px(14.0)).text_color(rgb(p.muted)))
                    .on_click(cx.listener(move |this, _, _, cx| {
                        if unread > 0 {
                            this.mark_all_read(cx);
                        }
                    })),
            )
            .child(ui::search_box(self.search.clone()));
        let mut waiting = crate::waiting_view::group(self.state.read(cx), &self.state);
        let body: AnyElement = match &self.list {
            None => div().flex_1().flex().items_center().justify_center().child(ui::muted("Loading")).into_any_element(),
            Some(Err(e)) => div().p_4().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.bad)).child(SharedString::from(e.clone())).into_any_element(),
            Some(Ok(l)) if l.notifications.is_empty() => {
                let (title, detail) = model::empty_state(self.kind.is_some(), self.source.is_some(), &self.state.read(cx).chrome.pet_name);
                div()
                    .flex_1()
                    .flex()
                    .flex_col()
                    .items_center()
                    .justify_center()
                    .gap_1()
                    .child(gpui::svg().path("icons/tray.svg").size(px(24.0)).text_color(rgb(p.muted)))
                    .child(div().text_size(crate::ui::tpx(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(title))
                    .child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(SharedString::from(detail)))
                    .into_any_element()
            }
            Some(Ok(l)) => {
                let shown = model::filter(&l.notifications, &query);
                let mut rows = div().id("notification-list").flex_1().min_h_0().overflow_y_scroll().px(ui::gutter(16.0)).pt(ui::under_header(12.0)).pb_3().flex().flex_col().gap_2();
                // The waiting bubbles scroll with the list, so the list runs under the title bar.
                rows = rows.children(waiting.take());
                if shown.is_empty() {
                    rows = rows.child(ui::muted("No matches"));
                }
                for (ix, item) in shown.into_iter().enumerate() {
                    let id = item.id.clone();
                    let unread = !item.read;
                    rows = rows.child(
                        div()
                            .id(("notification", ix))
                            .flex_none()
                            .flex()
                            .gap_3()
                            .px_3()
                            .py_2()
                            .rounded(px(8.0))
                            .bg(ui::card_fill())
                            .cursor_pointer()
                            .hover(|s| s.bg(crate::ui::card_hover_fill()))
                            .child(
                                div()
                                    .flex()
                                    .items_start()
                                    .gap_1p5()
                                    .pt_0p5()
                                    .child(div().mt(px(4.0)).size(px(7.0)).rounded_full().when(unread, |d| d.bg(rgb(p.accent))))
                                    .child(gpui::svg().path(model::type_icon(&item.kind)).size(px(14.0)).flex_none().text_color(rgb(p.muted))),
                            )
                            .child(
                                div()
                                    .flex_1()
                                    .min_w_0()
                                    .flex()
                                    .flex_col()
                                    .gap_0p5()
                                    .child(
                                        div()
                                            .text_size(crate::ui::tpx(13.0))
                                            .font_weight(if unread { gpui::FontWeight::BOLD } else { gpui::FontWeight::NORMAL })
                                            .child(SharedString::from(item.title.clone())),
                                    )
                                    .when(!item.summary.is_empty(), |c| c.child(ui::muted(item.summary.clone()).text_size(crate::ui::tpx(11.0)).whitespace_normal()))
                                    .child(div().text_size(crate::ui::tpx(10.0)).text_color(rgba((p.muted << 8) | 0x99)).child(SharedString::from(model::row_note(item, &l.types)))),
                            )
                            .child(div().text_size(crate::ui::tpx(10.0)).text_color(rgb(p.muted)).child(SharedString::from(model::when(&item.created, now))))
                            .on_click(cx.listener(move |this, _, _, cx| this.select(id.clone(), cx))),
                    );
                }
                rows.into_any_element()
            }
        };
        div()
            .size_full()
            .relative()
            .flex()
            .flex_col()
            .children(waiting.map(|group| div().px(ui::gutter(16.0)).pt(ui::under_header(0.0)).child(group)))
            .child(body)
            .child(ui::pinned(header))
            .into_any_element()
    }

    fn render_detail(&mut self, window: &Window, cx: &mut Context<Self>) -> AnyElement {
        let p = ui::palette();
        let types = match &self.list {
            Some(Ok(l)) => l.types.clone(),
            _ => vec![],
        };
        let back = ui::detail_header(
            "Notifications",
            cx.listener(|this, _, _, cx| {
                this.open = None;
                cx.notify();
            }),
            Vec::new(),
        );
        let offset = {
            use chrono::Offset;
            if self.now.is_some() { 0 } else { chrono::Local::now().offset().fix().local_minus_utc() }
        };
        let mut page = div().id("notification-detail").flex_1().min_h_0().overflow_y_scroll().px(ui::gutter(16.0)).pt(ui::under_header(12.0)).pb_3().flex().flex_col().gap_3();
        match self.open.as_ref().and_then(|(_, d)| d.as_ref()) {
            None => page = page.child(ui::muted("Loading")),
            Some(Err(e)) => page = page.child(div().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.bad)).child(SharedString::from(e.clone()))),
            Some(Ok(detail)) => {
                let n = &detail.notification;
                let sections = n.sections();
                let card = || div().rounded(px(10.0)).bg(ui::card_fill());
                let titled = |title: &str, body: AnyElement| {
                    div().flex().flex_col().gap_1().child(ui::group_title(title.to_string())).child(card().child(body))
                };
                page = page.child(
                    card()
                        .p(px(14.0))
                        .flex()
                        .flex_col()
                        .gap_2()
                        .child(
                            div()
                                .flex()
                                .gap_2()
                                .child(chip(model::type_title(&n.kind, &types), 0xaf52de))
                                .child(chip(model::source_title(&n.source), 0x8e8e93)),
                        )
                        .child(div().text_size(crate::ui::tpx(24.0)).font_weight(gpui::FontWeight::BOLD).whitespace_normal().child(SharedString::from(n.title.clone())))
                        .child(
                            div()
                                .flex()
                                .items_center()
                                .gap_1p5()
                                .text_size(crate::ui::tpx(12.0))
                                .text_color(rgb(p.muted))
                                .child(gpui::svg().path(model::type_icon(&n.kind)).size(px(12.0)).text_color(rgb(p.muted)))
                                .child(SharedString::from(ironpet_shell_core::transcripts::date_label(&n.created, offset))),
                        )
                        .children(detail.reference.clone().map(|r| {
                            div().flex().child(
                                div()
                                    .px_1p5()
                                    .h(px(18.0))
                                    .flex()
                                    .items_center()
                                    .rounded_md()
                                    .bg(crate::ui::field_fill())
                                    .font_family(crate::chat_view::MONO)
                                    .text_size(crate::ui::tpx(11.0))
                                    .child(SharedString::from(r)),
                            )
                        })),
                );
                if sections.contains(&"Summary") {
                    page = page.child(titled("Summary", div().p(px(14.0)).text_size(crate::ui::tpx(13.0)).whitespace_normal().child(SharedString::from(n.summary.clone())).into_any_element()));
                }
                if sections.contains(&"Details") {
                    let blocks = transcript::markdown(&n.description);
                    page = page.child(titled("Details", div().p(px(14.0)).child(crate::chat_view::blocks_view(&blocks, window, &format!("note-{}", n.id)).text_size(crate::ui::tpx(13.0))).into_any_element()));
                }
                if sections.contains(&"Links") {
                    let mut links = div().flex().flex_col();
                    for (ix, link) in n.links.iter().enumerate() {
                        let target = link.clone();
                        links = links
                            .when(ix > 0, |c| c.child(div().h(px(1.0)).bg(ui::divider())))
                            .child(
                                div()
                                    .id(("link", ix))
                                    .min_h(px(36.0))
                                    .px(px(14.0))
                                    .flex()
                                    .items_center()
                                    .gap_2()
                                    .cursor_pointer()
                                    .text_size(crate::ui::tpx(12.5))
                                    .text_color(rgb(p.accent))
                                    .child(gpui::svg().path(link.icon()).size(px(13.0)).text_color(rgb(p.accent)))
                                    .child(div().min_w_0().overflow_hidden().child(SharedString::from(link.title().to_string())))
                                    .on_click(cx.listener(move |this, _, _, cx| this.open_link(&target, cx))),
                            );
                    }
                    page = page.child(titled("Links", links.into_any_element()));
                }
            }
        }
        div().size_full().relative().flex().flex_col().child(page).child(ui::pinned(back)).into_any_element()
    }
}

impl gpui::Render for NotificationsView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let body = if self.open.is_some() { self.render_detail(window, cx) } else { self.render_list(cx) };
        div()
            .id("notifications")
            .track_focus(&self.focus)
            .on_key_down(cx.listener(|this, event: &gpui::KeyDownEvent, _, cx| {
                // Esc closes an open filter list and nothing else.
                if ui::is_escape(event) && this.menu.take().is_some() {
                    cx.stop_propagation();
                    cx.notify();
                } else if ui::is_escape(event) && this.open.is_some() {
                    // On a notification, Esc goes back to the list.
                    this.open = None;
                    cx.stop_propagation();
                    cx.notify();
                }
            }))
            .size_full().text_color(rgb(p.text)).child(body)
    }
}

#[cfg(test)]
mod tests {
    use std::sync::mpsc::channel;

    use gpui::TestAppContext;

    use super::*;

    #[gpui::test]
    fn an_open_notification_has_a_pinned_header_with_a_back_arrow_and_esc_goes_back(cx: &mut TestAppContext) {
        let (tx, _rx) = channel();
        let state = cx.new(|_| AppState::new(tx));
        let detail: Detail = serde_json::from_str(r#"{"notification":{"id":"n1","title":"Build finished","type":"bubble","source":"agent","created":"2026-12-14T09:00:00Z"}}"#).unwrap();
        let (view, vcx) = cx.add_window_view(|_, cx| {
            let mut view = NotificationsView::new(state.clone(), cx);
            view.open = Some(("n1".into(), Some(Ok(detail))));
            view
        });
        crate::ui::set_content_width(1000.0);
        vcx.simulate_resize(gpui::size(px(1000.0), px(700.0)));
        vcx.run_until_parked();
        ui::assert_detail_header(vcx, &[]);
        let focus = view.read_with(vcx, |view, _| view.focus.clone());
        vcx.update(|window, cx| window.focus(&focus, cx));
        vcx.simulate_keystrokes("escape");
        assert!(view.read_with(vcx, |view, _| view.open.is_none()), "Esc went back to the list");
        crate::ui::set_content_width(0.0);
    }
}
