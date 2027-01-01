//! The Timeline: one card per day from the host's journal, newest first, and an open day with its entry rendered as Markdown. The
//! Mac's Timeline page is the reference. "Summarise" reads the entries of a range and sends them to the chat.

use ironpet_shell_core::client::{host_message, Client};
use ironpet_shell_core::inbox;
use ironpet_shell_core::timeline::{self, Card, Range, TimelineModel};

use gpui::{div, prelude::*, px, rgb, Context, EventEmitter, Entity, FocusHandle, Focusable, SharedString, Window};

use std::collections::HashMap;
use std::sync::Arc;

use gpui::RenderImage;

use crate::chat_view::{blocks_view_sized, styled, Headings, Look};
use ironpet_shell_core::transcript::{Span, Style};
use crate::state::AppState;
use crate::tasks_view::open_in_browser;
use crate::ui;

/// A summary was sent to the chat. The main window shows the Chat screen.
pub struct OpenChat;

pub struct TimelineView {
    state: Entity<AppState>,
    model: TimelineModel,
    focus: FocusHandle,
    /// The Summarise menu is open.
    menu: bool,
    /// The Jump to a day menu is open.
    jump: bool,
    /// The icon of each app the list names, by bundle id. None is an app the host has no icon for, drawn as its initial.
    icons: HashMap<String, Option<Arc<RenderImage>>>,
    /// Seconds since 1970 and the zone, so the previews are the same on every run.
    now: Option<i64>,
    offset_secs: Option<i32>,
}

impl EventEmitter<OpenChat> for TimelineView {}

impl TimelineView {
    pub fn new(state: Entity<AppState>, cx: &mut Context<Self>) -> Self {
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
        let mut view = Self {
            state,
            model: TimelineModel::new(),
            focus: cx.focus_handle(),
            menu: false,
            jump: false,
            icons: HashMap::new(),
            now: None,
            offset_secs: None,
        };
        view.reload(cx);
        view
    }

    /// A view with a list and an open entry set, and a fixed clock, for previews.
    #[cfg(feature = "previews")]
    pub fn for_preview(
        state: Entity<AppState>,
        list: timeline::DayList,
        open: Option<timeline::Day>,
        now: i64,
        cx: &mut Context<Self>,
    ) -> Self {
        let mut view = Self::new(state, cx);
        // Icons as the host would serve them: PNG bytes that go through the same decoder.
        for id in ["com.apple.Safari", "com.apple.dt.Xcode", "com.apple.mail"] {
            let img = sample_app_icon(id);
            let mut png = Vec::new();
            if img.write_to(&mut std::io::Cursor::new(&mut png), image::ImageFormat::Png).is_ok() {
                view.icons.insert(id.to_string(), crate::dashboards_view::decode_picture(&png));
            }
        }
        view.model = TimelineModel::with_list(list);
        if let Some(entry) = open {
            view.model.open(&entry.day);
            let day = entry.day.clone();
            view.model.apply_entry(&day, Ok(entry));
        }
        view.now = Some(now);
        view.offset_secs = Some(0);
        view
    }

    fn offset(&self) -> i32 {
        self.offset_secs.unwrap_or_else(|| {
            use chrono::Offset;
            chrono::Local::now().offset().fix().local_minus_utc()
        })
    }

    fn today(&self) -> String {
        timeline::day_key(self.now.unwrap_or_else(inbox::now), self.offset())
    }

    fn on_host<T: Send + 'static>(
        &mut self,
        cx: &mut Context<Self>,
        work: impl FnOnce(&Client) -> T + Send + 'static,
        done: impl FnOnce(&mut Self, T, &mut Context<Self>) + 'static,
    ) {
        let Some(setup) = self.state.read(cx).setup.clone() else {
            return;
        };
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

    /// Reads the list again, and the open day with it.
    pub fn reload(&mut self, cx: &mut Context<Self>) {
        self.on_host(
            cx,
            |client| client.journal_days().map_err(|e| host_message(&e)),
            |this, list, cx| {
                this.model.apply_list(list);
                this.load_icons(cx);
            },
        );
        if let Some(day) = self.model.open_day().map(str::to_string) {
            self.read_day(day, cx);
        }
    }

    /// Asks the host for the icon of each app the list names that is not loaded yet.
    fn load_icons(&mut self, cx: &mut Context<Self>) {
        let mut wanted: Vec<String> = Vec::new();
        for day in self.model.days() {
            for app in day.top_apps.iter().take(5) {
                if !self.icons.contains_key(&app.bundle_id) && !wanted.contains(&app.bundle_id) {
                    wanted.push(app.bundle_id.clone());
                }
            }
        }
        for id in wanted {
            self.icons.insert(id.clone(), None);
            let key = id.clone();
            self.on_host(
                cx,
                move |client| client.journal_app_icon(&key).ok().and_then(|bytes| crate::dashboards_view::decode_picture(&bytes)),
                move |this, image, _| {
                    this.icons.insert(id, image);
                },
            );
        }
    }

    fn read_day(&mut self, day: String, cx: &mut Context<Self>) {
        let key = day.clone();
        self.on_host(
            cx,
            move |client| client.journal_day(&key).map_err(|e| host_message(&e)),
            move |this, entry, _| this.model.apply_entry(&day, entry),
        );
    }

    fn open_day(&mut self, day: String, cx: &mut Context<Self>) {
        self.menu = false;
        self.jump = false;
        self.model.open(&day);
        self.read_day(day, cx);
    }

    /// "Write again": the host writes the open day's entry again, and the page reads it when that ends.
    fn write_again(&mut self, day: String, cx: &mut Context<Self>) {
        self.model.notice = Some("Writing the entry again".into());
        let key = day.clone();
        self.on_host(
            cx,
            move |client| client.regenerate_journal_day(&key).map_err(|e| host_message(&e)),
            move |this, result, cx| {
                this.model.notice = match result {
                    Ok((outcome, message)) => match outcome.as_str() {
                        "written" => None,
                        "unchanged" => Some("Nothing new since the entry was written.".into()),
                        "empty" => Some("The day holds nothing to write about.".into()),
                        _ => Some(message.unwrap_or_else(|| "The entry could not be written.".into())),
                    },
                    Err(e) => Some(e),
                };
                this.read_day(day, cx);
            },
        );
    }

    /// The Jump to a day button and the menu of the days that have an entry.
    fn jump_menu(&self, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let today = self.today();
        let cards = self.model.cards(&today);
        let trigger = div()
                    .id("jump")
                    .flex()
                    .items_center()
                    .gap_1p5()
                    .h(px(24.0))
                    .px_1p5()
                    .rounded_md()
                    .cursor_pointer()
                    .text_size(crate::ui::tpx(12.0))
                    .text_color(rgb(p.muted))
                    .hover(|s| s.bg(gpui::rgba((p.field_hover << 8) | 0x88)))
                    .child(gpui::svg().path("icons/calendar.svg").size(px(12.0)).text_color(rgb(p.muted)))
                    .child("Jump to a day")
                    .on_click(cx.listener(|this, _, window, cx| {
                        this.jump = !this.jump;
                        this.menu = false;
                        window.focus(&this.focus, cx);
                        cx.notify();
                    }));
        let panel = self.jump.then(|| {
                    div()
                        .debug_selector(|| "timeline-jump".to_string())
                        .w(px(190.0))
                        .max_h(px(280.0))
                        .overflow_hidden()
                        .p_1()
                        .rounded_md()
                        .bg(crate::ui::popover_bg())
                        .border_1()
                        .border_color(crate::ui::popover_edge())
                        .shadow_md()
                        .flex()
                        .flex_col()
                        .children(cards.into_iter().enumerate().map(|(ix, card)| {
                            let day = card.day.clone();
                            div()
                                .id(("jump-day", ix))
                                .px_2()
                                .py_1()
                                .rounded_md()
                                .text_size(crate::ui::tpx(12.0))
                                .cursor_pointer()
                                .hover(|s| s.bg(crate::ui::field_hover_fill()))
                                .child(SharedString::from(format!("{}, {}", card.weekday, card.date)))
                                .on_click(cx.listener(move |this, _, _, cx| this.open_day(day.clone(), cx)))
                        }))
                        .into_any_element()
        });
        let view = cx.entity().downgrade();
        ui::dropdown("jump-overlay", trigger, ui::Edge::Right, panel, move |_, app| {
            let _ = view.update(app, |this, cx| {
                this.jump = false;
                cx.notify();
            });
        })
    }

    fn summarise(&mut self, range: Range, cx: &mut Context<Self>) {
        self.menu = false;
        if self.model.summarising {
            return;
        }
        self.model.summarising = true;
        self.model.notice = None;
        let days = self.model.days().to_vec();
        let today = self.today();
        let label = range.label();
        self.on_host(
            cx,
            move |client| timeline::read_range(client, &days, &range, &today),
            move |this, text, cx| {
                this.model.summarising = false;
                match text {
                    Ok(Some(text)) => {
                        let sent = this.state.update(cx, |state, cx| state.send(&text, vec![], None, cx));
                        if sent {
                            cx.emit(OpenChat);
                        } else {
                            this.model.notice = Some("The chat could not take the message.".into());
                        }
                    }
                    Ok(None) => this.model.notice = Some(format!("No journal entries for {label}.")),
                    Err(e) => this.model.notice = Some(format!("The journal could not be read: {e}")),
                }
            },
        );
    }

    /// Back to the list of days.
    fn go_back(&mut self, cx: &mut Context<Self>) {
        self.model.close();
        self.menu = false;
        cx.notify();
    }

    /// A section of the open day on a bordered panel, as the automation details draw theirs, with its title in small caps above.
    fn panel(title: Option<String>, rows: gpui::Div) -> gpui::Div {
        div().flex_none().flex().flex_col().gap_2().children(title.map(ui::panel_title)).child(ui::panel_card().child(rows))
    }

    fn summarise_menu(&self, day: Option<&str>, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let mut ranges: Vec<Range> = day.map(|d| Range::Day(d.to_string())).into_iter().collect();
        ranges.extend(Range::LIST);
        let busy = self.model.summarising;
        let trigger = div()
                    .id("summarise")
                    .debug_selector(|| "summarise".to_string())
                    .flex()
                    .items_center()
                    .gap_1p5()
                    .h(px(24.0))
                    .px_1p5()
                    .rounded_md()
                    .cursor_pointer()
                    .text_size(crate::ui::tpx(12.0))
                    .font_weight(gpui::FontWeight::SEMIBOLD)
                    .text_color(rgb(if busy { p.muted } else { p.text }))
                    .hover(|s| s.bg(gpui::rgba((p.field_hover << 8) | 0x88)))
                    .child(gpui::svg().path("icons/summarise.svg").size(px(12.0)).text_color(rgb(p.muted)))
                    .child(if busy { "Summarising" } else { "Summarise" })
                    .child(gpui::svg().path("icons/chevron-down.svg").size(px(9.0)).text_color(rgb(p.muted)))
                    .on_click(cx.listener(move |this, _, window, cx| {
                        if !this.model.summarising {
                            window.focus(&this.focus, cx);
                            this.menu = !this.menu;
                            cx.notify();
                        }
                    }));
        let panel = self.menu.then(|| {
                    div()
                        .debug_selector(|| "timeline-summarise".to_string())
                        .w(px(150.0))
                        .p_1()
                        .rounded_md()
                        .bg(crate::ui::popover_bg())
                        .border_1()
                        .border_color(crate::ui::popover_edge())
                        .shadow_md()
                        .flex()
                        .flex_col()
                        .children(ranges.into_iter().enumerate().map(|(ix, range)| {
                            let label = range.menu_label();
                            div()
                                .id(("range", ix))
                                .px_2()
                                .py_1()
                                .rounded_md()
                                .text_sm()
                                .cursor_pointer()
                                .hover(|s| s.bg(crate::ui::field_hover_fill()))
                                .child(label)
                                .on_click(cx.listener(move |this, _, _, cx| this.summarise(range.clone(), cx)))
                        }))
                        .into_any_element()
        });
        let view = cx.entity().downgrade();
        ui::dropdown("summarise-overlay", trigger, ui::Edge::Right, panel, move |_, app| {
            let _ = view.update(app, |this, cx| {
                this.menu = false;
                cx.notify();
            });
        })
    }

    fn card_view(&self, ix: usize, card: Card, window: &Window, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let day = card.day.clone();
        let status = if card.live {
            Some("Updating")
        } else {
            None
        };
        div()
            .id(("day", ix))
            .flex_none()
            .flex()
            .flex_col()
            .gap_1()
            .px_3()
            .py_2()
            .rounded(px(8.0))
            .bg(crate::ui::card_fill())
            .cursor_pointer()
            .hover(|s| s.bg(crate::ui::card_hover_fill()))
            .on_click(cx.listener(move |this, _, _, cx| this.open_day(day.clone(), cx)))
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .child(div().text_size(crate::ui::tpx(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(SharedString::from(card.weekday)))
                    .child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(SharedString::from(card.date)))
                    .when_some(status, |row, text| row.child(div().text_size(crate::ui::tpx(10.0)).text_color(rgb(p.muted)).child(text)))
                    .child(div().flex_1())
                    .child(div().flex().gap_1().children(card.apps.iter().zip(&card.app_ids).map(|(name, id)| app_badge(name, self.icons.get(id).and_then(Option::as_ref))))),
            )
            .children(card.bullets.iter().map(|pieces| {
                let spans: Vec<Span> = pieces
                    .iter()
                    .map(|(text, link)| Span::new(text, if *link { Style::link("") } else { Style::plain() }))
                    .collect();
                let base = window.text_style().font();
                div()
                    .flex()
                    .gap_2()
                    .text_size(crate::ui::tpx(12.0))
                    .line_height(crate::ui::tpx(20.0))
                    .child(div().flex_none().text_color(rgb(p.muted)).child("\u{2022}"))
                    .child(div().flex_1().min_w_0().whitespace_normal().child(styled(&spans, &base, gpui::Hsla::from(rgb(p.text)), false)))
                    .into_any_element()
            }))
            .when(card.more > 0, |col| {
                col.child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(SharedString::from(format!("{} more", card.more))))
            })
            .when(card.bullets.is_empty() && !card.time_spent.is_empty(), |col| {
                col.child(div().text_xs().text_color(rgb(p.muted)).whitespace_normal().child(SharedString::from(card.time_spent.clone())))
            })
    }
}

/// A 64 px stand-in for an app icon, in the look of the system one: Safari a blue disc with a compass needle, Xcode a light
/// rounded square with a hammer, Mail a blue rounded square with an envelope. The preview feeds these through the real decoder.
#[cfg(feature = "previews")]
fn sample_app_icon(id: &str) -> image::RgbaImage {
    const N: u32 = 64;
    let mut img = image::RgbaImage::new(N, N);
    let c = (N as f32 - 1.0) / 2.0;
    for (x, y, px) in img.enumerate_pixels_mut() {
        let (fx, fy) = (x as f32, y as f32);
        let (dx, dy) = (fx - c, fy - c);
        let t = fy / N as f32;
        let mix = |top: [f32; 3], bottom: [f32; 3]| -> [u8; 4] {
            [(top[0] + (bottom[0] - top[0]) * t) as u8, (top[1] + (bottom[1] - top[1]) * t) as u8, (top[2] + (bottom[2] - top[2]) * t) as u8, 255]
        };
        // Distance to a rounded square of half-size 29 and corner radius 13.
        let (qx, qy) = (dx.abs() - 16.0, dy.abs() - 16.0);
        let round = (qx.max(0.0).powi(2) + qy.max(0.0).powi(2)).sqrt() + qx.max(qy).min(0.0) - 13.0;
        let colour = match id {
            "com.apple.Safari" => {
                if (dx * dx + dy * dy).sqrt() > 29.0 {
                    [0, 0, 0, 0]
                } else {
                    // The needle: a thin diamond along the diagonal, red at the tip and white at the tail.
                    let along = (dx - dy) / 1.414;
                    let across = (dx + dy).abs() / 1.414;
                    if across < 5.5 * (1.0 - along.abs() / 22.0).max(0.0) {
                        if along < 0.0 { [236, 64, 56, 255] } else { [250, 250, 250, 255] }
                    } else if (dx * dx + dy * dy).sqrt() > 25.0 {
                        [235, 240, 250, 255]
                    } else {
                        mix([70.0, 190.0, 255.0], [10.0, 90.0, 230.0])
                    }
                }
            }
            "com.apple.dt.Xcode" => {
                if round > 0.0 {
                    [0, 0, 0, 0]
                } else {
                    // A hammer: a diagonal handle and a head across its top end.
                    let along = (dx + dy) / 1.414;
                    let across = (dx - dy) / 1.414;
                    let handle = across.abs() < 4.0 && along.abs() < 22.0;
                    let head = (along + 14.0).abs() < 5.0 && across.abs() < 15.0;
                    if handle || head { [34, 110, 220, 255] } else { mix([225.0, 240.0, 255.0], [150.0, 195.0, 250.0]) }
                }
            }
            _ => {
                if round > 0.0 {
                    [0, 0, 0, 0]
                } else {
                    // An envelope: a white body with a flap that meets at the middle.
                    let inside = dx.abs() < 20.0 && dy > -13.0 && dy < 13.0;
                    let flap = dy < -13.0 + (20.0 - dx.abs()) * 0.8 && dy > -13.0 && inside && dy < 1.0;
                    if flap { [196, 222, 252, 255] } else if inside { [250, 252, 255, 255] } else { mix([90.0, 195.0, 255.0], [20.0, 110.0, 240.0]) }
                }
            }
        };
        *px = image::Rgba(colour);
    }
    img
}

/// A small coloured square with the first letter of an app's name, in place of the app's icon, which the host does not send.
fn app_badge(name: &str, icon: Option<&Arc<RenderImage>>) -> gpui::AnyElement {
    if let Some(icon) = icon {
        return gpui::img(icon.clone()).size(px(14.0)).flex_none().into_any_element();
    }
    let hue = name.bytes().fold(7u32, |h, b| h.wrapping_mul(31).wrapping_add(u32::from(b))) % 360;
    let colour = gpui::hsla(hue as f32 / 360.0, 0.55, 0.45, 1.0);
    div()
        .size(px(14.0))
        .flex()
        .items_center()
        .justify_center()
        .rounded(px(3.0))
        .bg(colour)
        .text_size(crate::ui::tpx(8.0))
        .font_weight(gpui::FontWeight::BOLD)
        .text_color(gpui::white())
        .child(SharedString::from(name.chars().next().map(|c| c.to_uppercase().to_string()).unwrap_or_default()))
        .into_any_element()
}

impl Focusable for TimelineView {
    fn focus_handle(&self, _cx: &gpui::App) -> FocusHandle {
        self.focus.clone()
    }
}

impl Render for TimelineView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let notice: SharedString = self.state.read(cx).connection_notice().unwrap_or_default().into();
        let status = self
            .model
            .error()
            .map(str::to_string)
            .or_else(|| self.model.notice.clone())
            .unwrap_or_else(|| notice.to_string());
        let is_error = self.model.error().is_some();
        let today = self.today();
        let open = self.model.detail(self.offset());

        let body = if let Some((title, entry)) = open {
            let day = self.model.open_day().map(str::to_string);
            let mut page = div()
                .id("timeline-day")
                .flex_1()
                .overflow_y_scroll()
                .px(ui::gutter(12.0))
                .flex()
                .flex_col()
                .gap_2()
                .pt(ui::under_header(0.0));
            let write_day = day.clone();
            let write_again = div()
                .id("write-again")
                .debug_selector(|| "write-again".to_string())
                .flex()
                .items_center()
                .gap_1p5()
                .h(px(24.0))
                .px_1p5()
                .rounded_md()
                .cursor_pointer()
                .text_size(crate::ui::tpx(12.0))
                .text_color(rgb(p.muted))
                .hover(|s| s.bg(gpui::rgba((p.field_hover << 8) | 0x88)))
                .child(gpui::svg().path("icons/refresh.svg").size(px(12.0)).text_color(rgb(p.muted)))
                .child("Write again")
                .on_click(cx.listener(move |this, _, _, cx| {
                    if let Some(day) = write_day.clone() {
                        this.write_again(day, cx);
                    }
                }));
            let header = ui::detail_header(
                "Timeline",
                cx.listener(|this, _, _, cx| this.go_back(cx)),
                vec![self.summarise_menu(day.as_deref(), cx).into_any_element(), write_again.into_any_element()],
            );
            page = page.child(div().text_size(crate::ui::tpx(20.0)).font_weight(gpui::FontWeight::BOLD).child(SharedString::from(title)));
            match entry {
                Err(reason) => {
                    let text = if self.model.loading_detail() { "Loading".to_string() } else { reason };
                    page = page.child(div().text_sm().text_color(rgb(p.muted)).child(SharedString::from(text)));
                }
                Ok(detail) => {
                    for (ix, section) in timeline::sections(&detail.blocks).into_iter().enumerate() {
                        let body = blocks_view_sized(&section.blocks, window, &format!("day-{}-{ix}", detail.day), Look { base: 13.0, headings: Headings::Flat(13.0) }).gap_2();
                        page = page.child(Self::panel(section.title, div().px_3().py_2().child(body)).debug_selector(move || format!("timeline-panel-{ix}")));
                    }
                    if !detail.times.is_empty() {
                        page = page.child(
                            Self::panel(
                                Some("Time per project".into()),
                                div().px_3().py_2().text_sm().whitespace_normal().child(SharedString::from(detail.times.join(" \u{b7} "))),
                            )
                            .debug_selector(|| "timeline-times".to_string()),
                        );
                    }
                    if !detail.links.is_empty() {
                        let mut links = div().flex().flex_col().gap_1().px_3().py_2();
                        for (ix, link) in detail.links.iter().enumerate() {
                            let url = link.url.clone();
                            links = links.child(
                                div()
                                    .id(("link", ix))
                                    .text_sm()
                                    .text_color(rgb(p.accent))
                                    .cursor_pointer()
                                    .on_click(move |_, _, _| open_in_browser(&url))
                                    .child(SharedString::from(format!("{}  {}", link.title, link.host))),
                            );
                        }
                        page = page.child(Self::panel(Some("Links".into()), links));
                    }
                    page = page.child(
                        div().pt_2().text_xs().text_color(rgb(p.muted)).child(SharedString::from(detail.footer)),
                    );
                }
            }
            div()
                .relative()
                .flex_1()
                .min_h_0()
                .flex()
                .flex_col()
                .child(page)
                .child(ui::pinned(header))
                .into_any_element()
        } else {
            let cards = self.model.cards(&today);
            let _count = cards.len();
            let mut list = div()
                .id("timeline-list")
                .flex_1()
                .overflow_y_scroll()
                .pt(ui::under_header(12.0))
                .pb_3()
                .px(ui::gutter(12.0))
                .flex()
                .flex_col()
                .gap_2();
            if let Some(empty) = self.model.empty(&self.state.read(cx).chrome.pet_name) {
                list = list.child(
                    div()
                        .flex_1()
                        .flex()
                        .flex_col()
                        .items_center()
                        .justify_center()
                        .gap_1()
                        .child(gpui::svg().path("icons/timeline.svg").size(px(22.0)).text_color(rgb(p.muted)))
                        .child(div().text_size(crate::ui::tpx(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(empty.title))
                        .child(
                            div()
                                .text_sm()
                                .text_color(rgb(p.muted))
                                .whitespace_normal()
                                .child(SharedString::from(empty.detail)),
                        ),
                );
            } else if !self.model.loaded() {
                list = list.child(div().text_sm().text_color(rgb(p.muted)).child("Loading"));
            }
            for (ix, card) in cards.into_iter().enumerate() {
                list = list.child(self.card_view(ix, card, window, cx));
            }
            div()
                .relative()
                .flex_1()
                .min_h_0()
                .flex()
                .flex_col()
                .child(list)
                .child(ui::pinned(
                    ui::view_header("Timeline")
                        .child(div().flex_1())
                        .child(self.jump_menu(cx))
                        .child(self.summarise_menu(None, cx)),
                ))
                .into_any_element()
        };

        div()
            .id("timeline")
            .track_focus(&self.focus)
            .on_key_down(cx.listener(|this, event: &gpui::KeyDownEvent, _, cx| {
                // Esc closes an open menu and nothing else.
                if event.keystroke.key == "escape" && (std::mem::take(&mut this.jump) || std::mem::take(&mut this.menu)) {
                    cx.stop_propagation();
                    cx.notify();
                } else if ui::is_escape(event) && this.model.open_day().is_some() {
                    // With no menu open, Esc goes back to the list of days.
                    this.go_back(cx);
                    cx.stop_propagation();
                }
            }))
            .size_full()
            .flex()
            .flex_col()
            .text_color(rgb(p.text))
            .relative()
            .child(body)
            .children((!status.is_empty()).then(|| {
                div()
                    .absolute()
                    .bottom_0()
                    .left_0()
                    .w_full()
                    .px(ui::gutter(12.0))
                    .py_1()
                    .text_xs()
                    .text_color(rgb(if is_error { p.bad } else { p.muted }))
                    .child(SharedString::from(status))
            }))
    }
}

#[cfg(test)]
mod tests {
    use std::sync::mpsc::channel;

    use gpui::TestAppContext;
    use ironpet_shell_core::timeline::{Day, DayList, TimelineModel};

    use super::*;

    #[gpui::test]
    fn an_open_day_has_its_back_arrow_and_actions_in_the_title_bar_and_its_sections_in_panels(cx: &mut TestAppContext) {
        let (tx, _rx) = channel();
        let state = cx.new(|_| AppState::new(tx));
        let day = Day {
            day: "2026-12-03".into(),
            body: "**IronPet**\n\n- Fixed the picker\n\n**Herdr**\n\nPaired on the plan\n".into(),
            times: vec![ironpet_shell_core::timeline::Time { name: "ironpet".into(), minutes: 130, label: "2 h 10 m".into() }],
            ..Day::default()
        };
        let (view, vcx) = cx.add_window_view(|_, cx| {
            let mut view = TimelineView::new(state.clone(), cx);
            view.model = TimelineModel::with_list(DayList { enabled: true, days: vec![] });
            view.model.open("2026-12-03");
            view.model.apply_entry("2026-12-03", Ok(day));
            view.offset_secs = Some(0);
            view
        });
        crate::ui::set_content_width(1000.0);
        vcx.simulate_resize(gpui::size(px(1000.0), px(700.0)));
        vcx.run_until_parked();
        ui::assert_detail_header(vcx, &["summarise", "write-again"]);
        // Each project section and Time per project are panels, one under the other.
        let (first, second, times) = (
            vcx.debug_bounds("timeline-panel-0").expect("IronPet is a panel"),
            vcx.debug_bounds("timeline-panel-1").expect("Herdr is a panel"),
            vcx.debug_bounds("timeline-times").expect("Time per project is a panel"),
        );
        assert!(vcx.debug_bounds("timeline-panel-2").is_none(), "two headings, two panels");
        assert!(first.bottom() < second.top() && second.bottom() < times.top(), "the panels stack in order");
        assert_eq!(first.size.width, second.size.width, "and are as wide as each other");
        // Esc goes back to the list.
        let focus = view.read_with(vcx, |view, _| view.focus.clone());
        vcx.update(|window, cx| window.focus(&focus, cx));
        vcx.simulate_keystrokes("escape");
        assert!(view.read_with(vcx, |view, _| view.model.open_day().is_none()), "Esc went back");
        crate::ui::set_content_width(0.0);
    }
}
