//! Dashboards: the list of the host's dashboards, and one open dashboard drawn from the tree of nodes the host sends. The Mac's
//! `DashboardNodeView` and the iPhone's Dashboards screen are the reference. The desktop never runs a script. A click, a change of a
//! field or a control goes to the host, and the view is read again after it and every 3 seconds while the dashboard is open.
//!
//! What the desktop cannot draw is said in the view: an `image` with an http or https `url` is downloaded off the UI thread and
//! drawn, and shows its alt text while it loads or when it cannot load, a `web` node and a `terminal` node point to the host, and a SF Symbol is shown as the first letter of the title or not at all.

use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::time::Duration;

use ironpet_shell_core::client::{host_message, Client};
use ironpet_shell_core::dashboards::{
    self, approval_card, child_path, color_rgb, fields, first_sheet, format_number, number_of, slider_fraction,
    slider_step, stepped, DashboardView, DashboardsModel, Effect, InputEcho, Node, Outgoing, Tone,
};
use ironpet_shell_core::{timeline, transcript};

use gpui::{
    canvas, div, fill, img, prelude::*, px, relative, rgb, rgba, AnyElement, Context, Entity, EventEmitter, FocusHandle,
    Focusable, PathBuilder, RenderImage, SharedString, Subscription, Window,
};

use crate::chat_view::{blocks_view, MONO};
use crate::state::AppState;
use crate::tasks_view::open_in_browser;
use crate::text_input::{InputEvent, TextInput};
use crate::timeline_view::OpenChat;
use crate::ui;

/// How often an open dashboard is read again.
const POLL: Duration = Duration::from_secs(3);

/// A text field or search box of the open view.
struct Field {
    input: Entity<TextInput>,
    echo: InputEcho,
    /// The text last seen, so a redraw of the field that changed nothing sends nothing.
    last: String,
    action: Option<String>,
    submit: Option<String>,
    _watch: Subscription,
    _submit: Subscription,
}

pub struct DashboardsView {
    state: Entity<AppState>,
    model: DashboardsModel,
    focus: FocusHandle,
    fields: HashMap<String, Field>,
    /// Bumped when a dashboard is opened or left, so the timer of an earlier one stops.
    epoch: u64,
    /// Approve or Deny is on its way.
    deciding: bool,
    /// The pictures of the open dashboard by address.
    pictures: HashMap<String, Picture>,
    /// The "..." menu of the header is open.
    menu: bool,
    /// The "Edit dashboard" popup.
    editor: Option<Editor>,
    /// Counts saved edits, so a list asked for before one is not applied after it.
    saved: u64,
    /// Keeps Enter in the name field saving.
    submit_watch: Option<Subscription>,
    /// The name field takes the keyboard on the next draw.
    focus_name: bool,
    /// The capabilities sheet.
    capabilities: bool,
    /// The sheets that asked for approval already, by what they asked for, so each opens once.
    asked: HashSet<String>,
    delete_asked: bool,
    /// What the menu's actions said went wrong.
    problem: Option<String>,
    /// Seconds since 1970 for the "Updated" label, fixed in previews.
    now: Option<i64>,
}

/// The "Edit dashboard" popup: name, icon and colour. Nothing is applied or sent until Done.
struct Editor {
    /// The dashboard the popup was opened on.
    id: String,
    name: Entity<TextInput>,
    search: Entity<TextInput>,
    form: dashboards::EditForm,
    /// Done is on its way to the host.
    saving: bool,
    /// What the host said when it refused the edit.
    error: Option<String>,
    _watch: [Subscription; 2],
}

/// A dashboard was deleted from its menu, so the main window leaves it.
pub struct Deleted;

impl EventEmitter<Deleted> for DashboardsView {}

/// What the sidebar shows for a dashboard.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SidebarItem {
    pub id: String,
    pub title: String,
    pub icon: &'static str,
    pub color: u32,
    pub count: Option<i64>,
    pub pending: bool,
}

/// Where a picture is.
enum Picture {
    Loading,
    Ready(Arc<RenderImage>),
    /// The alt text stands in.
    Failed,
}

/// Decodes the bytes of a picture into what GPUI draws. A picture with more pixels than the limit fails instead of filling memory.
pub(crate) fn decode_picture(bytes: &[u8]) -> Option<Arc<RenderImage>> {
    decode_picture_to(bytes, None)
}

/// The picture, made smaller when a side is longer than `longest`, so a chat full of screenshots stays small in memory.
pub(crate) fn decode_picture_to(bytes: &[u8], longest: Option<u32>) -> Option<Arc<RenderImage>> {
    let mut reader = image::ImageReader::new(std::io::Cursor::new(bytes)).with_guessed_format().ok()?;
    let mut limits = image::Limits::default();
    limits.max_image_width = Some(8192);
    limits.max_image_height = Some(8192);
    limits.max_alloc = Some(256 * 1024 * 1024);
    reader.limits(limits);
    let mut picture = reader.decode().ok()?;
    if let Some(side) = longest.filter(|s| picture.width().max(picture.height()) > *s) {
        picture = picture.resize(side, side, image::imageops::FilterType::Triangle);
    }
    let mut rgba = picture.into_rgba8();
    for pixel in rgba.pixels_mut() {
        pixel.0.swap(0, 2);
    }
    Some(Arc::new(RenderImage::new(vec![image::Frame::new(rgba)])))
}

impl EventEmitter<OpenChat> for DashboardsView {}

fn tone_colour(tone: Tone) -> u32 {
    let p = ui::palette();
    match tone {
        Tone::Neutral => p.text,
        Tone::Good => p.good,
        Tone::Warn => p.warn,
        Tone::Bad => p.bad,
        Tone::Info => p.accent,
    }
}

impl DashboardsView {
    pub fn new(state: Entity<AppState>, cx: &mut Context<Self>) -> Self {
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
        let mut view = Self {
            state,
            model: DashboardsModel::new(),
            focus: cx.focus_handle(),
            fields: HashMap::new(),
            epoch: 0,
            deciding: false,
            pictures: HashMap::new(),
            menu: false,
            editor: None,
            saved: 0,
            submit_watch: None,
            focus_name: false,
            capabilities: false,
            asked: HashSet::new(),
            delete_asked: false,
            problem: None,
            now: None,
        };
        view.reload(cx);
        // A dashboard the pet adds or removes shows in the sidebar without a visit to this page.
        cx.spawn(async move |this, cx| loop {
            cx.background_executor().timer(Duration::from_secs(5)).await;
            if this.update(cx, |this, cx| this.refresh_list(cx)).is_err() {
                break;
            }
        })
        .detach();
        view
    }

    /// The dashboards as the sidebar lists them.
    pub fn sidebar_items(&self) -> Vec<SidebarItem> {
        self.model
            .dashboards()
            .iter()
            .map(|d| SidebarItem {
                id: d.id.clone(),
                title: d.title.clone(),
                icon: dashboards::symbol_icon(&d.icon),
                color: color_rgb(&d.color),
                count: if d.shows_count { d.count } else { None },
                pending: d.pending(),
            })
            .collect()
    }

    pub fn open_id(&self) -> Option<&str> {
        self.model.open_id()
    }

    /// Opens a dashboard, as a click on its sidebar item does.
    pub fn show(&mut self, id: &str, cx: &mut Context<Self>) {
        if self.model.open_id() != Some(id) {
            if self.model.open_id().is_some() {
                self.leave(cx);
            }
            self.open_dashboard(id.to_string(), cx);
        }
    }

    fn refresh_list(&mut self, cx: &mut Context<Self>) {
        let asked_at = self.saved;
        self.on_host(cx, |client| client.dashboards().map_err(|e| host_message(&e)), move |this, list, _| {
            // The popup keeps its own copy of the fields, so a list is fine while it is open. One that was asked for before
            // a save finished would show the old name, so it is dropped.
            if this.saved == asked_at && !this.editor.as_ref().is_some_and(|e| e.saving) {
                this.model.apply_list(list);
            }
        });
    }

    /// A view with a list, and a dashboard open with the view the host sent, for previews.
    #[cfg(feature = "previews")]
    pub fn for_preview(
        state: Entity<AppState>,
        list: Vec<dashboards::Dashboard>,
        open: Option<(&str, DashboardView)>,
        cx: &mut Context<Self>,
    ) -> Self {
        let mut view = Self::new(state, cx);
        view.now = ironpet_shell_core::inbox::epoch("2026-12-14T09:44:00Z");
        view.model = DashboardsModel::with_list(list);
        if let Some((id, shown)) = open {
            view.model.open(id);
            view.model.apply_view(id, Ok(shown));
            view.sync_fields(cx);
        }
        view
    }

    /// The header menu (1) or the edit popup (2) open, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_popover(&mut self, kind: u8, cx: &mut Context<Self>) {
        match kind {
            1 => self.menu = true,
            _ => self.open_editor(cx),
        }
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

    /// Reads the list again, and the open dashboard with it.
    pub fn reload(&mut self, cx: &mut Context<Self>) {
        self.on_host(
            cx,
            |client| client.dashboards().map_err(|e| host_message(&e)),
            |this, list, _| this.model.apply_list(list),
        );
        if self.model.open_id().is_some() {
            self.fetch_view(cx);
        }
    }

    /// Starts the download of each picture of the open view that is not loaded yet. The bytes and the decoding both run off the UI
    /// thread. One that fails stays failed until the dashboard is opened again.
    fn sync_images(&mut self, cx: &mut Context<Self>) {
        let wanted = match self.model.current().and_then(|o| o.view.as_ref()) {
            Some(Ok(DashboardView { root: Some(root), .. })) => dashboards::image_urls(root),
            _ => vec![],
        };
        self.pictures.retain(|url, _| wanted.contains(url));
        for url in wanted {
            if self.pictures.contains_key(&url) {
                continue;
            }
            self.pictures.insert(url.clone(), Picture::Loading);
            let source = url.clone();
            let task = cx.background_spawn(async move {
                dashboards::fetch_image(&source).ok().and_then(|bytes| decode_picture(&bytes))
            });
            cx.spawn(async move |this, cx| {
                let picture = task.await;
                let _ = this.update(cx, |this, cx| {
                    if let Some(slot) = this.pictures.get_mut(&url) {
                        *slot = picture.map(Picture::Ready).unwrap_or(Picture::Failed);
                    }
                    cx.notify();
                });
            })
            .detach();
        }
    }

    fn fetch_view(&mut self, cx: &mut Context<Self>) {
        let Some(id) = self.model.open_id().map(str::to_string) else { return };
        let key = id.clone();
        self.on_host(
            cx,
            move |client| client.dashboard_view(&key).map_err(|e| host_message(&e)),
            move |this, view, cx| {
                this.model.apply_view(&id, view);
                this.ask_once();
                this.sync_fields(cx);
                this.sync_images(cx);
            },
        );
    }

    /// A dashboard that asks for something is shown the sheet once, as the Mac does the first time it is opened or after an edit adds a request.
    fn ask_once(&mut self) {
        let Some(Ok(view)) = self.model.current().and_then(|o| o.view.as_ref()) else { return };
        let d = &view.dashboard;
        if !d.pending() {
            self.capabilities = false;
            return;
        }
        let signature = format!(
            "{}|{}|{}",
            d.id,
            d.capabilities.iter().filter(|c| c.is_new).map(|c| c.kind.as_str()).collect::<Vec<_>>().join(","),
            d.capabilities.iter().map(|c| c.kind.as_str()).collect::<Vec<_>>().join(",")
        );
        if self.asked.insert(signature) {
            self.capabilities = true;
        }
    }

    fn open_dashboard(&mut self, id: String, cx: &mut Context<Self>) {
        self.menu = false;
        self.editor = None;
        self.capabilities = false;
        self.delete_asked = false;
        self.problem = None;
        self.fields.clear();
        self.pictures.clear();
        self.model.open(&id);
        self.deciding = false;
        self.fetch_view(cx);
        self.epoch += 1;
        let epoch = self.epoch;
        cx.spawn(async move |this, cx| loop {
            cx.background_executor().timer(POLL).await;
            let keep = this.update(cx, |this, cx| {
                if this.epoch != epoch || this.model.open_id().is_none() {
                    return false;
                }
                // A read now could bring a view older than what the host is about to do with the click in flight.
                if !this.model.current().is_some_and(|o| o.queue.busy()) {
                    this.fetch_view(cx);
                }
                true
            });
            if !matches!(keep, Ok(true)) {
                break;
            }
        })
        .detach();
        cx.notify();
    }

    /// Leaves the open dashboard, as the sidebar does when another item is picked. The host stops its instance and timers.
    pub fn leave(&mut self, cx: &mut Context<Self>) {
        self.epoch += 1;
        self.fields.clear();
        self.pictures.clear();
        if let Some(id) = self.model.close() {
            self.on_host(cx, move |client| client.dashboard_close(&id), |_, _, _| {});
        }
        cx.notify();
    }

    fn back(&mut self, cx: &mut Context<Self>) {
        if !self.model.can_go_back() {
            self.leave(cx);
            self.reload(cx);
            return;
        }
        let Some(id) = self.model.open_id().map(str::to_string) else { return };
        self.on_host(
            cx,
            move |client| client.dashboard_back(&id).map_err(|e| host_message(&e)),
            |this, result, cx| {
                let effects = this.model.apply_click(result);
                this.run_effects(effects, cx);
                this.fetch_view(cx);
            },
        );
    }

    fn run_effects(&mut self, effects: Vec<Effect>, cx: &mut Context<Self>) {
        for effect in effects {
            match (effect.kind.as_str(), effect.value) {
                ("open", Some(url)) => open_in_browser(&url),
                ("chat", _) => cx.emit(OpenChat),
                // A file is on the host's disk.
                _ => {}
            }
        }
    }

    /// Queues what the person did. The queue sends one at a time in order, and the view is read again when it is empty.
    fn enqueue(&mut self, event: Outgoing, cx: &mut Context<Self>) {
        // A read-only view sends nothing and queues nothing.
        if !self.model.send(event) {
            return;
        }
        self.pump(cx);
    }

    fn pump(&mut self, cx: &mut Context<Self>) {
        let Some(open) = self.model.current_mut() else { return };
        let Some(event) = open.queue.take_next() else { return };
        let id = open.id.clone();
        let sent_to = id.clone();
        self.on_host(
            cx,
            move |client| client.dashboard_click(&id, &event.handler, event.value.as_deref()).map_err(|e| host_message(&e)),
            move |this, result, cx| {
                // The person may have left, or opened another dashboard, while this was on its way.
                if this.model.open_id() != Some(sent_to.as_str()) {
                    return;
                }
                if let Some(open) = this.model.current_mut() {
                    open.queue.finished();
                }
                let effects = this.model.apply_click(result);
                this.run_effects(effects, cx);
                if this.model.current().is_some_and(|o| o.queue.busy()) {
                    this.pump(cx);
                } else {
                    this.fetch_view(cx);
                }
            },
        );
    }

    fn answer(&mut self, yes: bool, cx: &mut Context<Self>) {
        let (Some(id), Some(question)) = (self.model.open_id().map(str::to_string), self.model.confirm().cloned()) else {
            return;
        };
        self.model.answered();
        self.on_host(
            cx,
            move |client| client.dashboard_answer(&id, &question.id, yes).map_err(|e| host_message(&e)),
            |this, _, cx| this.fetch_view(cx),
        );
    }

    fn decide(&mut self, allow: bool, cx: &mut Context<Self>) {
        let Some((id, tokens)) = self.model.decision() else { return };
        if self.deciding {
            return;
        }
        self.deciding = true;
        self.on_host(
            cx,
            move |client| client.dashboard_decide(&id, allow, &tokens).map_err(|e| dashboards::decision_error(&e)),
            |this, result, cx| {
                this.deciding = false;
                this.model.apply_decision(result);
                this.fetch_view(cx);
            },
        );
    }

    /// Makes the text fields match the view that came. A field the script set takes the new text unless it is an echo of what the
    /// person typed.
    fn sync_fields(&mut self, cx: &mut Context<Self>) {
        let wanted: Vec<(String, Node)> = match self.model.current().and_then(|o| o.view.as_ref()) {
            Some(Ok(DashboardView { root: Some(root), .. })) => fields(root).into_iter().map(|(p, n)| (p, n.clone())).collect(),
            _ => vec![],
        };
        self.fields.retain(|path, _| wanted.iter().any(|(p, _)| p == path));
        for (path, node) in wanted {
            let shown = node.value.clone().unwrap_or_default();
            if let Some(field) = self.fields.get_mut(&path) {
                field.action = node.action.clone();
                field.submit = node.submit.clone();
                let current = field.input.read(cx).text().to_string();
                if let Some(text) = field.echo.shown(&shown, &current) {
                    field.last = text.clone();
                    field.input.update(cx, |input, cx| input.set_text(&text, cx));
                }
                continue;
            }
            let placeholder = node.placeholder.clone().unwrap_or_default();
            let input = cx.new(|cx| {
                let mut input = TextInput::new(placeholder, cx);
                input.set_text(&shown, cx);
                input
            });
            let key = path.clone();
            let watch = cx.observe(&input, move |this, input, cx| {
                let text = input.read(cx).text().to_string();
                let Some(field) = this.fields.get_mut(&key) else { return };
                // The field redraws for the caret as well. Only a change of the text is sent.
                if field.last == text {
                    return;
                }
                field.last = text.clone();
                // A read-only view keeps the text on screen and sends none of it.
                if this.model.read_only().is_some() {
                    return;
                }
                let send = field.echo.typed(&text);
                if let (true, Some(action)) = (send, field.action.clone()) {
                    this.enqueue(Outgoing::change(&action, &text), cx);
                }
            });
            let key = path.clone();
            let submit = cx.subscribe(&input, move |this, input, _: &InputEvent, cx| {
                let text = input.read(cx).text().to_string();
                let Some(handler) = this.fields.get(&key).and_then(|f| f.submit.clone()) else { return };
                this.enqueue(Outgoing::submit(&handler, &text), cx);
            });
            self.fields.insert(
                path,
                Field {
                    input,
                    echo: InputEcho::default(),
                    last: shown,
                    action: node.action,
                    submit: node.submit,
                    _watch: watch,
                    _submit: submit,
                },
            );
        }
    }

    /// A control changed: the person's setting shows at once, and the host gets the value.
    fn set_control(&mut self, path: &str, handler: Option<&str>, value: String, cx: &mut Context<Self>) {
        if !self.model.set_control(path, &value) {
            return;
        }
        if let Some(handler) = handler {
            self.enqueue(Outgoing::change(handler, &value), cx);
        }
        cx.notify();
    }
}

impl Focusable for DashboardsView {
    fn focus_handle(&self, _cx: &gpui::App) -> FocusHandle {
        self.focus.clone()
    }
}

// Drawing.

fn card_frame() -> gpui::Div {
    div().rounded(px(10.0)).bg(crate::ui::card_fill()).border_1().border_color(crate::ui::field_edge())
}

fn badge(text: &str, tone: Tone) -> gpui::Div {
    let p = ui::palette();
    let colour = if tone == Tone::Neutral { p.text } else { tone_colour(tone) };
    div()
        .px(px(6.0))
        .h(px(18.0))
        .flex()
        .items_center()
        .rounded_full()
        .bg(crate::ui::field_fill())
        .text_size(px(10.0))
        .font_weight(gpui::FontWeight::SEMIBOLD)
        .text_color(rgb(colour))
        .child(SharedString::from(text.to_string()))
}

fn small_button(id: impl Into<gpui::ElementId>, label: &str) -> gpui::Stateful<gpui::Div> {
    div()
        .id(id)
        .min_w(px(24.0))
        .h(px(22.0))
        .px_2()
        .flex()
        .items_center()
        .justify_center()
        .rounded_md()
        .bg(ui::button_fill())
        .text_size(px(12.0))
        .cursor_pointer()
        .hover(|s| s.bg(crate::ui::field_hover_fill()))
        .child(SharedString::from(label.to_string()))
}

impl DashboardsView {
    fn node(&self, node: &Node, path: &str, window: &Window, cx: &mut Context<Self>) -> AnyElement {
        let p = ui::palette();
        let tone = Tone::parse(node.tone.as_deref());
        let id = |what: &str| SharedString::from(format!("dn-{what}-{path}"));
        match node.kind.as_str() {
            "column" | "row" => {
                let row = node.kind == "row";
                let mut flex = div().flex().min_w_0();
                flex = if row { flex.flex_row().items_start().gap(px(10.0)) } else { flex.flex_col().gap(px(12.0)) };
                for (ix, child) in node.flow_children() {
                    let child_path = child_path(path, ix);
                    flex = flex.child(if child.kind == "spacer" {
                        div().flex_1().into_any_element()
                    } else if child.grows(row) {
                        div().flex_1().min_w_0().child(self.node(child, &child_path, window, cx)).into_any_element()
                    } else if row && child.is_field() {
                        div().w(px(200.0)).flex_none().child(self.node(child, &child_path, window, cx)).into_any_element()
                    } else if row && matches!(child.kind.as_str(), "stat" | "button") {
                        div().flex_none().child(self.node(child, &child_path, window, cx)).into_any_element()
                    } else {
                        self.node(child, &child_path, window, cx)
                    });
                }
                flex.into_any_element()
            }
            "card" => {
                let mut card = card_frame().id(id("card")).p(px(12.0)).flex().flex_col().gap_2();
                if node.text.is_some() || node.badge.is_some() {
                    card = card.child(
                        div()
                            .flex()
                            .items_center()
                            .gap_1p5()
                            .child(
                                div()
                                    .flex_1()
                                    .text_size(px(12.0))
                                    .font_weight(gpui::FontWeight::SEMIBOLD)
                                    .child(SharedString::from(node.text.clone().unwrap_or_default())),
                            )
                            .children(node.badge.as_deref().map(|b| badge(b, tone))),
                    );
                }
                if let Some(caption) = &node.caption {
                    card = card.child(ui::muted(caption.clone()));
                }
                for (ix, child) in node.flow_children() {
                    card = card.child(self.node(child, &child_path(path, ix), window, cx));
                }
                if let Some(action) = node.action.clone() {
                    card = card
                        .cursor_pointer()
                        .on_click(cx.listener(move |this, _, _, cx| this.enqueue(Outgoing::click(&action), cx)));
                }
                card.into_any_element()
            }
            "text" => {
                let text = SharedString::from(node.text.clone().unwrap_or_default());
                let base = div().whitespace_normal();
                match node.style.as_deref() {
                    Some("title") => base.text_size(px(17.0)).font_weight(gpui::FontWeight::BOLD).text_color(rgb(tone_colour(tone))),
                    Some("heading") => base.text_size(px(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).text_color(rgb(tone_colour(tone))),
                    Some("caption") => base.text_size(px(10.0)).text_color(rgb(if tone == Tone::Neutral { p.muted } else { tone_colour(tone) })),
                    Some("code") => base.text_size(px(10.0)).font_family(MONO).text_color(rgb(tone_colour(tone))),
                    _ => base.text_size(px(12.0)).text_color(rgb(tone_colour(tone))),
                }
                .child(text)
                .into_any_element()
            }
            "markdown" => {
                let text = node.text.clone().unwrap_or_default();
                if text.trim().is_empty() {
                    return div().into_any_element();
                }
                blocks_view(&transcript::markdown(&text), window, &format!("dash-{path}")).into_any_element()
            }
            "stat" => card_frame()
                .p(px(12.0))
                .flex()
                .flex_col()
                .gap_0p5()
                .when_some(node.label.clone(), |c, l| c.child(ui::muted(l)))
                .child(
                    div()
                        .text_2xl()
                        .font_weight(gpui::FontWeight::BOLD)
                        .text_color(rgb(tone_colour(tone)))
                        .child(SharedString::from(node.value.clone().unwrap_or_default())),
                )
                .when_some(node.caption.clone(), |c, l| c.child(ui::muted(l)))
                .into_any_element(),
            "list" => {
                let mut list = card_frame().flex().flex_col().overflow_hidden();
                for (ix, item) in node.children.iter().enumerate() {
                    let item_tone = Tone::parse(item.tone.as_deref());
                    let mut row = div()
                        .id(id(&format!("item-{ix}")))
                        .px_3()
                        .py(px(7.0))
                        .flex()
                        .items_start()
                        .gap_2()
                        .when(ix > 0, |r| r.border_t_1().border_color(crate::ui::field_edge()))
                        .when(item.symbol.is_some() || item.tone.is_some(), |r| {
                            let colour = rgb(if item_tone == Tone::Neutral { p.muted } else { tone_colour(item_tone) });
                            r.child(match item.symbol.as_deref().and_then(dashboards::known_symbol_icon) {
                                Some(icon) => {
                                    gpui::svg().path(icon).mt(px(1.0)).size(px(15.0)).flex_none().text_color(colour).into_any_element()
                                }
                                None => div().mt(px(5.0)).size(px(8.0)).flex_none().rounded_full().bg(colour).into_any_element(),
                            })
                        })
                        .child(
                            div()
                                .flex_1()
                                .min_w_0()
                                .flex()
                                .flex_col()
                                .child(
                                    div()
                                        .text_size(px(13.0))
                                        .font_weight(gpui::FontWeight::MEDIUM)
                                        .whitespace_normal()
                                        .child(SharedString::from(item.text.clone().unwrap_or_default())),
                                )
                                .when_some(item.caption.clone(), |c, t| c.child(ui::muted(t))),
                        )
                        .children(item.badge.as_deref().map(|b| badge(b, item_tone)));
                    // The Mac's right-click menu: each action is a small button on the row.
                    for (aix, action) in item.actions.iter().enumerate().filter(|(_, a)| a.action.is_some()) {
                        let handler = action.action.clone().unwrap_or_default();
                        let colour = if Tone::parse(action.tone.as_deref()) == Tone::Neutral {
                            p.text
                        } else {
                            tone_colour(Tone::parse(action.tone.as_deref()))
                        };
                        row = row.child(
                            small_button(id(&format!("act-{ix}-{aix}")), &action.label)
                                .text_color(rgb(colour))
                                .on_click(cx.listener(move |this, _, _, cx| this.enqueue(Outgoing::click(&handler), cx))),
                        );
                    }
                    if let Some(handler) = item.action.clone() {
                        row = row
                            .cursor_pointer()
                            .hover(|s| s.bg(crate::ui::hover_fill()))
                            .on_click(cx.listener(move |this, _, _, cx| this.enqueue(Outgoing::click(&handler), cx)));
                    }
                    list = list.child(row);
                }
                list.into_any_element()
            }
            "table" => {
                let cell = |text: &str, head: bool| {
                    div()
                        .flex_1()
                        .min_w(px(60.0))
                        .whitespace_normal()
                        .text_color(rgb(if head { p.muted } else { p.text }))
                        .when(head, |c| c.font_weight(gpui::FontWeight::SEMIBOLD).text_size(px(10.0)))
                        .when(!head, |c| c.text_size(px(10.0)))
                        .child(SharedString::from(text.to_string()))
                };
                let mut table = card_frame().p(px(10.0)).flex().flex_col().gap_1p5();
                if !node.columns.is_empty() {
                    table = table.child(
                        div()
                            .flex()
                            .gap_4()
                            .pb_1p5()
                            .border_b_1()
                            .border_color(crate::ui::field_edge())
                            .children(node.columns.iter().map(|c| cell(c, true))),
                    );
                }
                for row in &node.rows {
                    table = table.child(div().flex().gap_4().children(row.iter().map(|c| cell(c, false))));
                }
                table.into_any_element()
            }
            "chart" => {
                let bars = node.chart.as_deref() == Some("bar");
                let colour = tone_colour(if node.tone.is_some() { tone } else { Tone::Info });
                let points = node.points.clone();
                card_frame()
                    .p(px(12.0))
                    .flex()
                    .flex_col()
                    .gap_1p5()
                    .when_some(node.text.clone(), |c, t| {
                        c.child(div().text_size(px(10.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(SharedString::from(t)))
                    })
                    .child(
                        canvas(
                            |_, _, _| (),
                            move |bounds, _, window, _| paint_chart(&points, bars, colour, bounds, window),
                        )
                        .w_full()
                        .h(px(90.0)),
                    )
                    .when(!node.labels.is_empty(), |c| {
                        c.child(div().flex().children(node.labels.iter().map(|l| {
                            div().flex_1().flex().justify_center().text_size(px(10.0)).text_color(rgb(p.muted)).child(SharedString::from(l.clone()))
                        })))
                    })
                    .into_any_element()
            }
            "button" => {
                let Some(handler) = node.action.clone() else { return div().into_any_element() };
                let colour = if tone == Tone::Neutral { p.text } else { tone_colour(tone) };
                div()
                    .flex()
                    .child(
                        // The Mac's button: the tone as text on a faint fill of the same tone, with its symbol first.
                        div()
                            .id(id("button"))
                            .flex()
                            .items_center()
                            .justify_center()
                            .gap_1p5()
                            .min_h(px(26.0))
                            .px(px(10.0))
                            .py(px(5.0))
                            .rounded(px(7.0))
                            .bg(rgba((colour << 8) | 0x26))
                            .hover(|s| s.bg(rgba((colour << 8) | 0x3d)))
                            .text_size(px(12.0))
                            .font_weight(gpui::FontWeight::MEDIUM)
                            .text_color(rgb(colour))
                            .cursor_pointer()
                            .children(
                                node.symbol
                                    .as_deref()
                                    .and_then(dashboards::known_symbol_icon)
                                    .map(|icon| gpui::svg().path(icon).size(px(13.0)).flex_none().text_color(rgb(colour))),
                            )
                            .when_some(node.label.clone().filter(|l| !l.is_empty()), |b, l| b.child(SharedString::from(l)))
                            .on_click(cx.listener(move |this, _, _, cx| this.enqueue(Outgoing::click(&handler), cx))),
                    )
                    .into_any_element()
            }
            "divider" => div().h(px(1.0)).w_full().bg(crate::ui::field_fill()).into_any_element(),
            "web" => {
                if node.html.as_deref().unwrap_or("").trim().is_empty() {
                    return div().into_any_element();
                }
                note_card("This dashboard shows a web page, which the desktop app does not draw. Open it on the Mac.", None)
            }
            "terminal" => {
                if node.approved != Some(true) {
                    note_card("This dashboard needs approval to open a terminal", Some(node.command.join(" ")))
                } else {
                    note_card("Open this dashboard on the Mac to use the terminal", None)
                }
            }
            "textfield" | "search" => match self.fields.get(path) {
                Some(field) => {
                    let magnifier = node.kind == "search";
                    div()
                        .w_full()
                        .px_2p5()
                        .py_1()
                        .rounded(px(8.0))
                        .flex()
                        .items_center()
                        .gap_2()
                        .bg(ui::field_fill())
                        .border_1()
                        .border_color(crate::ui::field_edge())
                        .text_size(px(12.0))
                        .when(magnifier, |d| d.child(gpui::svg().path("icons/search.svg").size(px(12.0)).flex_none().text_color(rgb(p.muted))))
                        .child(div().flex_1().min_w_0().child(field.input.clone()))
                        .into_any_element()
                }
                None => div().into_any_element(),
            },
            "image" => {
                let alt = node.text.as_deref().filter(|t| !t.is_empty());
                let ready = dashboards::image_source(node).and_then(|url| match self.pictures.get(url) {
                    Some(Picture::Ready(image)) => Some(image.clone()),
                    _ => None,
                });
                match (ready, alt) {
                    (Some(image), _) => img(image).max_w_full().rounded_md().into_any_element(),
                    // The alt text stands in while a picture loads and when it cannot load, as the Mac does.
                    (None, Some(alt)) => div()
                        .px_2()
                        .py_1p5()
                        .rounded_md()
                        .bg(crate::ui::card_fill())
                        .text_size(px(10.0))
                        .text_color(rgb(p.muted))
                        .child(SharedString::from(format!("Image: {alt}")))
                        .into_any_element(),
                    (None, None) => div().into_any_element(),
                }
            }
            "progress" => {
                let fill_width = node.fraction.map(|f| f.clamp(0.0, 1.0) as f32).unwrap_or(0.35);
                let colour = if node.tone.is_some() { tone_colour(tone) } else { p.accent };
                div()
                    .flex()
                    .flex_col()
                    .gap_1()
                    .when_some(node.text.clone(), |c, t| c.child(ui::muted(t)))
                    .child(
                        div()
                            .w_full()
                            .h(px(6.0))
                            .rounded_full()
                            .bg(crate::ui::field_fill())
                            .child(div().h_full().w(relative(fill_width)).rounded_full().bg(rgb(colour))),
                    )
                    .into_any_element()
            }
            "toggle" | "picker" | "datepicker" | "stepper" | "slider" => self.control(node, path, cx),
            // A `sheet` is drawn over the page, and an unknown kind is skipped.
            _ => div().into_any_element(),
        }
    }

    fn control(&self, node: &Node, path: &str, cx: &mut Context<Self>) -> AnyElement {
        let p = ui::palette();
        let value = self.model.current().map(|o| o.controls.value(path, node)).unwrap_or_default();
        let id = |what: &str| SharedString::from(format!("dc-{what}-{path}"));
        let handler = node.action.clone();
        let label = node.label.clone().unwrap_or_default();
        let row = || div().flex().items_center().gap_2().text_size(px(12.0));
        match node.kind.as_str() {
            "toggle" => {
                let on = value == "true";
                let (path, handler) = (path.to_string(), handler);
                row()
                    .child(div().flex_1().child(SharedString::from(label)))
                    .child(ui::switch(id("toggle"), on, true).on_click(cx.listener(move |this, _, _, cx| {
                        this.set_control(&path, handler.as_deref(), if on { "false" } else { "true" }.into(), cx)
                    })))
                    .into_any_element()
            }
            "picker" => {
                // One track with equal segments, as the Mac draws a segmented control.
                let mut options = div()
                    .w_full()
                    .flex()
                    .p(px(2.0))
                    .rounded(px(7.0))
                    .bg(if ui::mode() == ironpet_shell_core::theme::Mode::Light { rgba(0x00000012) } else { rgba(0x00000038) })
                    .border_1()
                    .border_color(ui::field_edge());
                let selected_fill =
                    if ui::mode() == ironpet_shell_core::theme::Mode::Light { rgb(0xffffff) } else { rgba(0xffffff4a) };
                for (ix, option) in node.options.iter().enumerate() {
                    let selected = *option == value;
                    let (path, handler, chosen) = (path.to_string(), handler.clone(), option.clone());
                    options = options.child(
                        div()
                            .id(id(&format!("opt-{ix}")))
                            .flex_1()
                            .min_w_0()
                            .h(px(20.0))
                            .px_1()
                            .flex()
                            .items_center()
                            .justify_center()
                            .rounded(px(5.0))
                            .text_size(px(12.0))
                            .font_weight(gpui::FontWeight::MEDIUM)
                            .cursor_pointer()
                            .when(selected, |b| b.bg(selected_fill))
                            .child(div().truncate().child(SharedString::from(option.clone())))
                            .on_click(cx.listener(move |this, _, _, cx| {
                                this.set_control(&path, handler.as_deref(), chosen.clone(), cx)
                            })),
                    );
                }
                div()
                    .flex()
                    .flex_col()
                    .gap_1()
                    .when(!label.is_empty(), |c| c.child(ui::muted(label)))
                    .child(options)
                    .into_any_element()
            }
            "datepicker" => {
                let shift = |delta: i64, name: &str, glyph: &str, cx: &mut Context<Self>| {
                    let (path, handler, current) = (path.to_string(), handler.clone(), value.clone());
                    small_button(id(name), glyph).on_click(cx.listener(move |this, _, _, cx| {
                        if let Some(next) = timeline::shift_day(&current, delta) {
                            this.set_control(&path, handler.as_deref(), next, cx);
                        }
                    }))
                };
                row()
                    .child(div().flex_1().child(SharedString::from(label)))
                    .child(shift(-1, "prev", "\u{2039}", cx))
                    .child(div().text_color(rgb(p.muted)).child(SharedString::from(value.clone())))
                    .child(shift(1, "next", "\u{203a}", cx))
                    .into_any_element()
            }
            "stepper" => {
                let current = number_of(node, &value);
                let step = |direction: i32, name: &str, glyph: &str, cx: &mut Context<Self>| {
                    let (path, handler) = (path.to_string(), handler.clone());
                    let (min, max, size) = (node.min, node.max, node.step);
                    small_button(id(name), glyph).on_click(cx.listener(move |this, _, _, cx| {
                        // At a limit nothing is sent.
                        if let Some(next) = stepped(current, direction, min, max, size) {
                            this.set_control(&path, handler.as_deref(), format_number(next), cx);
                        }
                    }))
                };
                row()
                    .child(div().flex_1().child(SharedString::from(label)))
                    .child(div().text_color(rgb(p.muted)).child(SharedString::from(format_number(current))))
                    .child(step(-1, "minus", "\u{2212}", cx))
                    .child(step(1, "plus", "+", cx))
                    .into_any_element()
            }
            _ => {
                // A slider is drawn as a bar with - and + buttons: GPUI has no drag control here.
                let current = number_of(node, &value);
                let size = slider_step(node);
                let (lo, hi) = (node.min.unwrap_or(0.0), node.max.unwrap_or(100.0));
                let (lo, hi) = if lo <= hi { (lo, hi) } else { (hi, lo) };
                let step = |direction: f64, name: &str, glyph: &str, cx: &mut Context<Self>| {
                    let (path, handler) = (path.to_string(), handler.clone());
                    small_button(id(name), glyph).on_click(cx.listener(move |this, _, _, cx| {
                        let next = (((current + direction * size).clamp(lo, hi)) * 1e9).round() / 1e9;
                        if next != current {
                            this.set_control(&path, handler.as_deref(), format_number(next), cx);
                        }
                    }))
                };
                div()
                    .flex()
                    .flex_col()
                    .gap_1()
                    .when(!label.is_empty(), |c| c.child(ui::muted(label)))
                    .child(
                        row()
                            .child(step(-1.0, "minus", "\u{2212}", cx))
                            .child(
                                div()
                                    .flex_1()
                                    .h(px(6.0))
                                    .rounded_full()
                                    .bg(crate::ui::field_fill())
                                    .child(div().h_full().w(relative(slider_fraction(node, current) as f32)).rounded_full().bg(rgb(p.accent))),
                            )
                            .child(step(1.0, "plus", "+", cx))
                            .child(div().w(px(40.0)).text_color(rgb(p.muted)).child(SharedString::from(format_number(current)))),
                    )
                    .into_any_element()
            }
        }
    }

    fn approval(&self, view: &DashboardView, cx: &mut Context<Self>) -> AnyElement {
        let p = ui::palette();
        let card = approval_card(&view.dashboard);
        let mut col = card_frame()
            .p(px(14.0))
            .flex()
            .flex_col()
            .gap_2()
            .child(div().text_base().font_weight(gpui::FontWeight::SEMIBOLD).text_color(rgb(p.warn)).child(SharedString::from(card.title)))
            .child(ui::muted(card.intro));
        for capability in &card.capabilities {
            col = col.child(
                div()
                    .flex()
                    .flex_col()
                    .gap_0p5()
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap_1p5()
                            .child(div().text_sm().font_weight(gpui::FontWeight::SEMIBOLD).child(SharedString::from(capability.title.clone())))
                            .when(capability.is_new, |r| r.child(badge("New", Tone::Warn))),
                    )
                    .child(
                        div()
                            .text_xs()
                            .font_family(MONO)
                            .text_color(rgb(p.muted))
                            .whitespace_normal()
                            .child(SharedString::from(capability.detail.clone())),
                    ),
            );
        }
        // Approve and Deny wait until the host is reachable again.
        if card.can_decide && self.model.read_only().is_none() {
            let busy = self.deciding;
            col = col.child(
                div()
                    .flex()
                    .gap_2()
                    .child(
                        ui::button("deny", "Deny", if busy { p.muted } else { p.text })
                            .on_click(cx.listener(|this, _, _, cx| this.decide(false, cx))),
                    )
                    .child(
                        ui::button("approve", "Approve", if busy { p.muted } else { p.text })
                            .on_click(cx.listener(|this, _, _, cx| this.decide(true, cx))),
                    ),
            );
        }
        col = col.child(ui::muted(card.note));
        if let Some(notice) = self.model.current().and_then(|o| o.decision_notice.clone()) {
            col = col.child(div().text_xs().text_color(rgb(p.warn)).child(SharedString::from(notice)));
        }
        col.into_any_element()
    }

    /// The page of the open dashboard: a header with the title, "Updated now", refresh and the "..." menu, then the view.
    fn open_page(&self, window: &Window, cx: &mut Context<Self>) -> AnyElement {
        let p = ui::palette();
        let Some(open) = self.model.current() else {
            return div().flex_1().flex().items_center().justify_center().child(ui::muted("Pick a dashboard in the sidebar.")).into_any_element();
        };
        let title = match &open.view {
            Some(Ok(v)) => v.dashboard.title.clone(),
            _ => self.model.dashboards().iter().find(|d| d.id == open.id).map(|d| d.title.clone()).unwrap_or_default(),
        };
        let updated = match &open.view {
            Some(Ok(v)) => v.updated.as_deref().and_then(|t| dashboards::updated_label(t, self.now.unwrap_or_else(ironpet_shell_core::inbox::now))),
            _ => None,
        };
        let mut page = div().id("dashboard-page").flex_1().min_h_0().overflow_y_scroll().py_4().px(ui::gutter(16.0)).flex().flex_col().gap_3();
        if let Some(notice) = open.notice.clone().or_else(|| self.problem.clone()) {
            page = page.child(
                div()
                    .p_2p5()
                    .rounded(px(8.0))
                    .bg(rgba((p.warn << 8) | 0x1f))
                    .flex()
                    .items_center()
                    .gap_2()
                    .child(div().flex_1().min_w_0().text_size(px(12.0)).whitespace_normal().child(SharedString::from(notice)))
                    .child(ui::button("dismiss-notice", "Dismiss", p.text).on_click(cx.listener(|this, _, _, cx| {
                        if let Some(open) = this.model.current_mut() {
                            open.notice = None;
                        }
                        this.problem = None;
                        cx.notify();
                    }))),
            );
        }
        // The host is away: the saved view shows above a notice, and nothing on it sends anything.
        let read_only = self.model.read_only().map(str::to_string);
        if let Some(text) = &read_only {
            page = page.child(
                div()
                    .id("dashboard-read-only")
                    .p_2p5()
                    .rounded(px(8.0))
                    .bg(rgba((p.warn << 8) | 0x1f))
                    .text_size(px(12.0))
                    .whitespace_normal()
                    .child(SharedString::from(text.clone())),
            );
        }
        match &open.view {
            None => page = page.child(div().flex().justify_center().pt_8().child(ui::muted("Loading"))),
            Some(Err(e)) => page = page.child(div().text_sm().text_color(rgb(p.warn)).child(SharedString::from(e.clone()))),
            Some(Ok(view)) => {
                if let Some(error) = &view.error {
                    page = page.child(
                        div()
                            .p_3()
                            .rounded(px(10.0))
                            .bg(rgba((p.warn << 8) | 0x1f))
                            .flex()
                            .flex_col()
                            .gap_1p5()
                            .child(div().text_size(px(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).text_color(rgb(p.warn)).child("This dashboard's code failed"))
                            .child(div().text_size(px(12.0)).font_family(MONO).whitespace_normal().child(SharedString::from(error.clone())))
                            .child(ui::muted("Ask the pet to fix it, or edit the code.")),
                    );
                } else if let Some(root) = &view.root {
                    let body = self.node(root, "0", window, cx);
                    // Dimmed, with a shield over it that takes clicks and hover but lets the wheel scroll the page. The model sends nothing either way.
                    page = page.child(if read_only.is_some() {
                        div()
                            .relative()
                            .opacity(0.55)
                            .child(body)
                            .child(div().id("dashboard-read-only-shield").absolute().top_0().left_0().size_full().block_mouse_except_scroll())
                            .into_any_element()
                    } else {
                        body
                    });
                } else if !view.dashboard.pending() {
                    page = page.child(ui::muted(dashboards::empty_view_text(view)));
                }
            }
        }
        let header = div()
            .flex_none()
            .flex()
            .items_center()
            .gap_2()
            .h(px(ui::HEADER_HEIGHT))
            .px_4()
            .border_b_1()
            .border_color(ui::divider())
            .when(self.model.can_go_back(), |h| {
                h.child(
                    div()
                        .id("dashboard-back")
                        .size(px(22.0))
                        .flex()
                        .items_center()
                        .justify_center()
                        .rounded_md()
                        .cursor_pointer()
                        .hover(|s| s.bg(crate::ui::hover_fill()))
                        .child(gpui::svg().path("icons/chevron-left.svg").size(px(13.0)).text_color(rgb(p.muted)))
                        .on_click(cx.listener(|this, _, _, cx| this.back(cx))),
                )
            })
            .child(div().flex_1().min_w_0().text_size(px(15.0)).font_weight(gpui::FontWeight::BOLD).child(SharedString::from(title)))
            .children(updated.map(|u| div().text_size(px(11.0)).text_color(rgb(p.muted)).child(SharedString::from(u))))
            .child(self.header_button("dashboard-refresh", "icons/refresh.svg", cx.listener(|this, _, _, cx| this.fetch_view(cx))))
            .child(self.header_button(
                "dashboard-menu",
                "icons/ellipsis.svg",
                cx.listener(|this, _, _, cx| {
                    this.menu = !this.menu;
                    cx.notify();
                }),
            ));
        div().flex_1().min_h_0().flex().flex_col().child(header).child(page).into_any_element()
    }

    fn header_button(&self, id: &'static str, icon: &'static str, on: impl Fn(&gpui::ClickEvent, &mut Window, &mut gpui::App) + 'static) -> gpui::Stateful<gpui::Div> {
        let p = ui::palette();
        div()
            .id(id)
            .size(px(24.0))
            .flex_none()
            .flex()
            .items_center()
            .justify_center()
            .rounded_md()
            .cursor_pointer()
            .hover(|s| s.bg(crate::ui::hover_fill()))
            .child(gpui::svg().path(icon).size(px(14.0)).text_color(rgb(p.muted)))
            .on_click(on)
    }

    // The menu and what it opens.

    fn edit_code(&mut self, cx: &mut Context<Self>) {
        let Some(id) = self.model.open_id().map(str::to_string) else { return };
        self.menu = false;
        self.on_host(cx, move |client| client.dashboard_script(&id).map_err(|e| host_message(&e)), |this, result, _| match result {
            Ok(path) => {
                let path = std::path::PathBuf::from(path);
                if !path.exists() {
                    this.problem = Some("The dashboard's code is not on this computer.".into());
                    return;
                }
                #[cfg(target_os = "macos")]
                let _ = std::process::Command::new("open").arg(&path).spawn();
                #[cfg(windows)]
                let _ = std::process::Command::new("explorer").arg(&path).spawn();
                #[cfg(not(any(target_os = "macos", windows)))]
                let _ = std::process::Command::new("xdg-open").arg(&path).spawn();
            }
            Err(e) => this.problem = Some(e),
        });
        cx.notify();
    }

    fn delete(&mut self, cx: &mut Context<Self>) {
        let Some(id) = self.model.open_id().map(str::to_string) else { return };
        self.delete_asked = false;
        let gone = id.clone();
        self.on_host(cx, move |client| client.dashboard_delete(&id).map_err(|e| host_message(&e)), move |this, result, cx| match result {
            Ok(()) => {
                this.leave(cx);
                this.refresh_list(cx);
                cx.emit(Deleted);
                let _ = gone;
            }
            Err(e) => this.problem = Some(e),
        });
        cx.notify();
    }

    /// Asks before the open dashboard is deleted.
    pub fn ask_delete(&mut self, cx: &mut Context<Self>) {
        self.menu = false;
        self.delete_asked = true;
        cx.notify();
    }

    /// Opens the edit popup on the open dashboard, with its name, icon and colour.
    pub fn open_editor(&mut self, cx: &mut Context<Self>) {
        let Some(d) = self.model.open_id().and_then(|id| self.model.dashboards().iter().find(|d| d.id == id)) else { return };
        let form = dashboards::EditForm::new(&d.title, &d.icon, &d.color);
        let title = d.title.clone();
        let d_id = d.id.clone();
        let name = cx.new(|cx| {
            let mut input = TextInput::new("Name", cx);
            input.set_text(&title, cx);
            input
        });
        let search = cx.new(|cx| TextInput::new("Search symbols", cx));
        let watch_name = cx.observe(&name, |this, name, cx| {
            let text = name.read(cx).text().to_string();
            if let Some(editor) = this.editor.as_mut() {
                editor.form.title = text;
            }
            cx.notify();
        });
        let watch_search = cx.observe(&search, |_, _, cx| cx.notify());
        let submit = cx.subscribe(&name, |this, _, event: &InputEvent, cx| {
            if matches!(event, InputEvent::Submit) {
                this.save_editor(cx);
            }
        });
        self.editor = Some(Editor { id: d_id, name, search, form, saving: false, error: None, _watch: [watch_name, watch_search] });
        self.submit_watch = Some(submit);
        self.menu = false;
        self.focus_name = true;
        cx.notify();
    }

    /// A choice only changes the form.
    fn choose(&mut self, icon: Option<&'static str>, color: Option<&'static str>, cx: &mut Context<Self>) {
        let Some(editor) = self.editor.as_mut().filter(|e| !e.saving) else { return };
        if let Some(icon) = icon {
            editor.form.icon = icon.to_string();
        }
        if let Some(color) = color {
            editor.form.color = color.to_string();
        }
        cx.notify();
    }

    /// Cancel, Esc and a click outside: the popup goes and nothing is sent.
    fn cancel_editor(&mut self, cx: &mut Context<Self>) {
        if self.editor.as_ref().is_some_and(|e| e.saving) {
            return;
        }
        self.editor = None;
        self.submit_watch = None;
        cx.notify();
    }

    /// Done: one request with the changed fields. A refusal keeps the popup open with the edits and shows the host's message.
    fn save_editor(&mut self, cx: &mut Context<Self>) {
        let Some(editor) = self.editor.as_mut().filter(|e| !e.saving && e.form.can_save()) else { return };
        let id = editor.id.clone();
        let Some(edit) = editor.form.change() else {
            self.cancel_editor(cx);
            return;
        };
        editor.saving = true;
        editor.error = None;
        let sent = edit.clone();
        let target = id.clone();
        self.on_host(
            cx,
            move |client| client.dashboard_edit(&id, sent.title.as_deref(), sent.icon.as_deref(), sent.color.as_deref()).map_err(|e| host_message(&e)),
            move |this, result, cx| match result {
                Ok(()) => {
                    this.saved += 1;
                    this.model.apply_edit(&target, edit.title.as_deref(), edit.icon.as_deref(), edit.color.as_deref());
                    this.editor = None;
                    this.submit_watch = None;
                    this.refresh_list(cx);
                }
                Err(e) => {
                    if let Some(editor) = this.editor.as_mut() {
                        editor.saving = false;
                        editor.error = Some(e);
                    }
                }
            },
        );
        cx.notify();
    }

    fn menu_item(&self, id: &'static str, icon: &'static str, label: &'static str, danger: bool) -> gpui::Stateful<gpui::Div> {
        let p = ui::palette();
        let colour = if danger { p.bad } else { p.text };
        div()
            .id(id)
            .h(px(26.0))
            .px_2()
            .flex()
            .items_center()
            .gap_2()
            .rounded_md()
            .text_size(px(13.0))
            .text_color(rgb(colour))
            .cursor_pointer()
            .hover(|s| s.bg(crate::ui::hover_fill()))
            .child(gpui::svg().path(icon).size(px(13.0)).text_color(rgb(colour)))
            .child(label)
    }

    /// The dropdown under the "..." button.
    fn menu_popover(&self, cx: &mut Context<Self>) -> AnyElement {
        div()
            .absolute()
            .top(px(42.0))
            .right(px(12.0))
            .w(px(190.0))
            .p_1()
            .rounded(px(8.0))
            .bg(ui::popover_bg())
            .border_1()
            .border_color(ui::divider())
            .shadow_md()
            .flex()
            .flex_col()
            .child(self.menu_item("menu-icon", "icons/dash-star.svg", "Edit dashboard\u{2026}", false).on_click(cx.listener(|this, _, _, cx| this.open_editor(cx))))
            .child(self.menu_item("menu-code", "icons/dash-doc.svg", "Edit code\u{2026}", false).on_click(cx.listener(|this, _, _, cx| this.edit_code(cx))))
            .child(self.menu_item("menu-capabilities", "icons/shield-check.svg", "Capabilities\u{2026}", false).on_click(cx.listener(|this, _, _, cx| {
                this.menu = false;
                this.capabilities = true;
                cx.notify();
            })))
            .child(div().my_1().h(px(1.0)).bg(ui::divider()))
            .child(self.menu_item("menu-delete", "icons/trash.svg", "Delete dashboard\u{2026}", true).on_click(cx.listener(|this, _, _, cx| {
                this.menu = false;
                this.delete_asked = true;
                cx.notify();
            })))
            .into_any_element()
    }

    /// The edit popup: name, icon with search, colour, Cancel and Done.
    fn editor_popover(&self, editor: &Editor, cx: &mut Context<Self>) -> AnyElement {
        let p = ui::palette();
        let form = &editor.form;
        let query = editor.search.read(cx).text().to_string();
        let grid = |ids: &'static str, symbols: Vec<(&'static str, &'static str)>, cx: &mut Context<Self>| {
            let mut row = div().flex().flex_wrap().gap(px(6.0));
            for (ix, (name, icon)) in symbols.into_iter().enumerate() {
                let on = form.icon == name;
                row = row.child(
                    div()
                        .id((ids, ix))
                        .size(px(34.0))
                        .flex()
                        .items_center()
                        .justify_center()
                        .rounded(px(7.0))
                        .cursor_pointer()
                        .bg(if on { rgba((p.accent << 8) | 0x47) } else { rgba((p.text << 8) | 0x0d) })
                        .child(gpui::svg().path(icon).size(px(15.0)).text_color(rgb(p.text)))
                        .on_click(cx.listener(move |this, _, _, cx| this.choose(Some(name), None, cx))),
                );
            }
            row
        };
        let head = |text: &str| div().text_size(px(10.0)).font_weight(gpui::FontWeight::SEMIBOLD).text_color(rgb(p.muted)).child(SharedString::from(text.to_uppercase()));
        let mut scroll = div().id("picker-scroll").h(px(210.0)).overflow_y_scroll().flex().flex_col().gap_2();
        if query.trim().is_empty() {
            scroll = scroll
                .child(head("Suggested"))
                .child(grid("suggested", dashboards::SYMBOLS.iter().take(8).map(|(n, _, i)| (*n, *i)).collect(), cx))
                .child(head("All symbols"));
        }
        let matches = dashboards::matching_symbols(&query);
        if matches.is_empty() {
            scroll = scroll.child(ui::muted("No symbol matches"));
        } else {
            scroll = scroll.child(grid("all", matches, cx));
        }
        let mut colours = div().flex().gap_2();
        for (ix, name) in dashboards::COLOR_NAMES.into_iter().enumerate() {
            let on = form.color == name;
            colours = colours.child(
                div()
                    .id(("colour", ix))
                    .size(px(22.0))
                    .flex()
                    .items_center()
                    .justify_center()
                    .rounded_full()
                    .cursor_pointer()
                    .when(on, |c| c.border_2().border_color(rgb(p.text)))
                    .child(div().size(px(16.0)).rounded_full().bg(rgb(color_rgb(name))))
                    .on_click(cx.listener(move |this, _, _, cx| this.choose(None, Some(name), cx))),
            );
        }
        div()
            .absolute()
            .top(px(42.0))
            .right(px(12.0))
            .w(px(340.0))
            .p_3()
            .rounded(px(10.0))
            .bg(ui::popover_bg())
            .border_1()
            .border_color(ui::divider())
            .shadow_md()
            .flex()
            .flex_col()
            .gap_2()
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap_2p5()
                    .child(
                        div()
                            .size(px(40.0))
                            .flex()
                            .items_center()
                            .justify_center()
                            .rounded(px(9.0))
                            .bg(rgba((color_rgb(&form.color) << 8) | 0x26))
                            .child(gpui::svg().path(dashboards::symbol_icon(&form.icon)).size(px(18.0)).text_color(rgb(color_rgb(&form.color)))),
                    )
                    .child(div().flex_1().min_w(px(0.0)).child(ui::framed(editor.name.clone()))),
            )
            .child(ui::framed(editor.search.clone()))
            .child(scroll)
            .child(head("Colour"))
            .child(colours)
            .children(editor.error.as_ref().map(|e| div().text_size(px(11.0)).text_color(rgb(p.bad)).child(SharedString::from(e.clone()))))
            .child(
                div()
                    .flex()
                    .justify_end()
                    .gap_2()
                    .child(ui::button("picker-cancel", "Cancel", p.text).on_click(cx.listener(|this, _, _, cx| this.cancel_editor(cx))))
                    .child({
                        let on = form.can_save() && !editor.saving;
                        let done = ui::button("picker-done", "Done", p.text);
                        if on {
                            done.on_click(cx.listener(|this, _, _, cx| this.save_editor(cx)))
                        } else {
                            done.opacity(0.4).cursor_default()
                        }
                    }),
            )
            .into_any_element()
    }

    /// A question of the script, or a sheet, over the page.
    fn overlay(&self, window: &Window, cx: &mut Context<Self>) -> Option<AnyElement> {
        let p = ui::palette();
        let backdrop = || {
            div()
                .absolute()
                .top(px(0.0))
                .left(px(0.0))
                .size_full()
                .occlude()
                .bg(rgba(0x00000099))
                .flex()
                .items_center()
                .justify_center()
        };
        if self.delete_asked {
            let title = self.model.open_id().and_then(|id| self.model.dashboards().iter().find(|d| d.id == id)).map(|d| d.title.clone()).unwrap_or_default();
            return Some(
                backdrop()
                    .child(
                        div()
                            .w(px(360.0))
                            .p_4()
                            .rounded(px(12.0))
                            .bg(rgb(p.sidebar_bg))
                            .flex()
                            .flex_col()
                            .gap_2()
                            .child(div().text_sm().font_weight(gpui::FontWeight::SEMIBOLD).child(SharedString::from(format!("Delete {title}?"))))
                            .child(ui::muted("Its icon and its saved data are removed. Automations that post to it stop working.").whitespace_normal())
                            .child(
                                div()
                                    .flex()
                                    .justify_end()
                                    .gap_2()
                                    .child(ui::button("delete-no", "Cancel", p.text).on_click(cx.listener(|this, _, _, cx| {
                                        this.delete_asked = false;
                                        cx.notify();
                                    })))
                                    .child(ui::button("delete-yes", "Delete dashboard", p.bad).on_click(cx.listener(|this, _, _, cx| this.delete(cx)))),
                            ),
                    )
                    .into_any_element(),
            );
        }
        if self.capabilities {
            if let Some(Ok(view)) = self.model.current().and_then(|o| o.view.as_ref()) {
                return Some(
                    backdrop()
                        .child(
                            div()
                                .w(px(520.0))
                                .max_h(px(560.0))
                                .rounded(px(12.0))
                                .bg(rgb(p.sidebar_bg))
                                .flex()
                                .flex_col()
                                .child(div().id("capabilities-body").overflow_y_scroll().p_3().child(self.approval(view, cx)))
                                .child(
                                    div().flex().justify_end().px_3().pb_3().child(
                                        ui::button("capabilities-close", "Close", p.text).on_click(cx.listener(|this, _, _, cx| {
                                            this.capabilities = false;
                                            cx.notify();
                                        })),
                                    ),
                                ),
                        )
                        .into_any_element(),
                );
            }
        }
        if let Some(question) = self.model.confirm() {
            let title = self.model.current().and_then(|o| o.view.as_ref()).and_then(|v| v.as_ref().ok()).map(|v| v.dashboard.title.clone());
            return Some(
                backdrop()
                    .child(
                        div()
                            .w(px(340.0))
                            .p_4()
                            .rounded(px(12.0))
                            .bg(rgb(p.sidebar_bg))
                            .flex()
                            .flex_col()
                            .gap_2()
                            .child(div().text_sm().font_weight(gpui::FontWeight::SEMIBOLD).whitespace_normal().child(SharedString::from(question.text.clone())))
                            .children(title.map(ui::muted))
                            .child(
                                div()
                                    .flex()
                                    .justify_end()
                                    .gap_2()
                                    .child(ui::button("confirm-no", "Cancel", p.text).on_click(cx.listener(|this, _, _, cx| this.answer(false, cx))))
                                    .child(ui::button("confirm-yes", "OK", p.text).on_click(cx.listener(|this, _, _, cx| this.answer(true, cx)))),
                            ),
                    )
                    .into_any_element(),
            );
        }
        let open = self.model.current()?;
        let Some(Ok(DashboardView { root: Some(root), .. })) = &open.view else { return None };
        let (path, sheet) = first_sheet(root)?;
        let close = sheet.action.clone();
        let mut body = div().flex().flex_col().gap_2p5();
        for (ix, child) in sheet.flow_children() {
            body = body.child(self.node(child, &child_path(&path, ix), window, cx));
        }
        Some(
            backdrop()
                .child(
                    div()
                        .w(px(480.0))
                        .max_h(px(520.0))
                        .rounded(px(12.0))
                        .bg(rgb(p.sidebar_bg))
                        .flex()
                        .flex_col()
                        .child(
                            div()
                                .flex()
                                .items_center()
                                .px_4()
                                .py_3()
                                .border_b_1()
                                .border_color(crate::ui::field_edge())
                                .child(
                                    div()
                                        .flex_1()
                                        .text_base()
                                        .font_weight(gpui::FontWeight::SEMIBOLD)
                                        .child(SharedString::from(sheet.text.clone().unwrap_or_default())),
                                )
                                .child(ui::button("sheet-done", "Done", p.text).on_click(cx.listener(move |this, _, _, cx| {
                                    if let Some(action) = close.clone() {
                                        this.enqueue(Outgoing::click(&action), cx);
                                    }
                                }))),
                        )
                        .child(div().id("sheet-body").overflow_y_scroll().p_4().child(body)),
                )
                .into_any_element(),
        )
    }
}

/// A card that says what the desktop cannot draw, with the command a terminal would run.
fn note_card(text: &str, detail: Option<String>) -> AnyElement {
    let p = ui::palette();
    div()
        .p(px(12.0))
        .rounded(px(10.0))
        .bg(crate::ui::field_fill())
        .flex()
        .flex_col()
        .gap_1()
        .child(div().text_sm().whitespace_normal().child(SharedString::from(text.to_string())))
        .children(detail.filter(|d| !d.is_empty()).map(|d| {
            div().text_xs().font_family(MONO).text_color(rgb(p.muted)).child(SharedString::from(d))
        }))
        .into_any_element()
}

/// The values of a chart as bars or as a line, scaled to the frame. Zero is the bottom unless a value is negative.
fn paint_chart(points: &[f64], bars: bool, colour: u32, bounds: gpui::Bounds<gpui::Pixels>, window: &mut Window) {
    if points.is_empty() {
        return;
    }
    let low = points.iter().copied().fold(0.0f64, f64::min);
    let high = points.iter().copied().fold(f64::MIN, f64::max).max(low + 1.0);
    let height = f32::from(bounds.size.height);
    let width = f32::from(bounds.size.width);
    let y = |value: f64| bounds.origin.y + px((1.0 - ((value - low) / (high - low)) as f32) * height);
    if bars {
        let slot = width / points.len() as f32;
        for (i, value) in points.iter().enumerate() {
            let (top, base) = (y(*value), y(0.0));
            let (top, bottom) = if top < base { (top, base) } else { (base, top) };
            let origin = gpui::point(bounds.origin.x + px(slot * i as f32 + slot * 0.15), top);
            let size = gpui::size(px(slot * 0.7), (bottom - top).max(px(1.0)));
            window.paint_quad(fill(gpui::Bounds { origin, size }, rgb(colour)));
        }
    } else {
        let step = if points.len() > 1 { width / (points.len() - 1) as f32 } else { 0.0 };
        let mut path = PathBuilder::stroke(px(2.0));
        for (i, value) in points.iter().enumerate() {
            let x = if points.len() > 1 { bounds.origin.x + px(step * i as f32) } else { bounds.origin.x + px(width / 2.0) };
            let point = gpui::point(x, y(*value));
            if i == 0 {
                path.move_to(point);
            } else {
                path.line_to(point);
            }
        }
        if let Ok(path) = path.build() {
            window.paint_path(path, rgb(colour));
        }
    }
}

impl Render for DashboardsView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        if std::mem::take(&mut self.focus_name) {
            if let Some(name) = self.editor.as_ref().map(|e| e.name.clone()) {
                let handle = name.read(cx).focus_handle(cx);
                window.focus(&handle, cx);
            }
        }
        let p = ui::palette();
        let notice = self.state.read(cx).connection_notice().unwrap_or_default();
        let error = self.model.error().map(str::to_string);
        let body = self.open_page(window, cx);
        let overlay = self.overlay(window, cx);
        let status = error.clone().unwrap_or(notice);
        // A click anywhere else closes the menu or the popover.
        let popover = if self.editor.is_some() || self.menu {
            let editor = self.editor.as_ref();
            let content = match editor {
                Some(editor) => self.editor_popover(editor, cx),
                None => self.menu_popover(cx),
            };
            Some(
                div()
                    .absolute()
                    .top(px(0.0))
                    .left(px(0.0))
                    .size_full()
                    .id("popover-catcher")
                    .occlude()
                    .on_click(cx.listener(|this, _, _, cx| {
                        if this.editor.is_some() {
                            this.cancel_editor(cx);
                        } else {
                            this.menu = false;
                            cx.notify();
                        }
                    }))
                    .child(
                        div()
                            .id("popover-content")
                            .on_click(|_, _, cx| cx.stop_propagation())
                            .on_key_down(cx.listener(|this, event: &gpui::KeyDownEvent, _, cx| {
                                if event.keystroke.key == "escape" && this.editor.is_some() {
                                    this.cancel_editor(cx);
                                    cx.stop_propagation();
                                }
                            }))
                            .child(content),
                    ),
            )
        } else {
            None
        };
        div()
            .id("dashboards")
            .relative()
            .size_full()
            .flex()
            .flex_col()
            .text_color(rgb(p.text))
            .child(body)
            .when(!status.is_empty(), |c| c.child(div().px_3().h(px(24.0)).text_xs().text_color(rgb(p.bad)).child(SharedString::from(status))))
            .children(popover)
            .children(overlay)
    }
}
