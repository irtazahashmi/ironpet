//! Dashboards: the list of the host's dashboards, and one open dashboard drawn from the tree of nodes the host sends. The Mac's
//! `DashboardNodeView` and the iPhone's Dashboards screen are the reference. The desktop never runs a script. A click, a change of a
//! field or a control goes to the host, and the view is read again after it and every 3 seconds while the dashboard is open.
//!
//! What the desktop cannot draw is said in the view: an `image` with an http or https `url` is downloaded off the UI thread and
//! drawn, and shows its alt text while it loads or when it cannot load, a `web` node points to the host, a `terminal` node runs on the host and is drawn by `terminal_view`, and a SF Symbol is shown as the first letter of the title or not at all.

use std::collections::{HashMap, HashSet};
use std::rc::Rc;
use std::sync::Arc;
use std::time::Duration;

use ironpet_shell_core::client::{host_message, Client};
use ironpet_shell_core::terminal;
use ironpet_shell_core::dashboards::{
    self, approval_card, child_path, color_rgb, fields, first_sheet, terminals, DashboardView, DashboardsModel, Effect, InputEcho, Node, Outgoing,
    Tone,
};

use gpui::{
    div, prelude::*, px, rgb, rgba, AnyElement, Context, Entity, EventEmitter, FocusHandle,
    Focusable, RenderImage, SharedString, Subscription, Window,
};

use crate::chat_view::MONO;
use crate::node_view::{self, badge, card_frame, LocalState, NodeAction, NodeEnv, Sink};
use crate::state::AppState;
use crate::tasks_view::open_in_browser;
use crate::terminal_view::{Connect, TerminalView};
use crate::text_input::{InputEvent, TextInput};
use crate::timeline_view::OpenChat;
use crate::ui::{self, OwnClick};

/// The height of a terminal card when the node names none, as on the Mac.
const DEFAULT_TERMINAL_HEIGHT: f32 = 320.0;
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

/// A terminal card and what it was started with, so a changed command or dashboard starts a new one.
struct RunningTerminal {
    view: Entity<TerminalView>,
    dashboard: String,
    command: Vec<String>,
}

pub struct DashboardsView {
    state: Entity<AppState>,
    model: DashboardsModel,
    focus: FocusHandle,
    fields: HashMap<String, Field>,
    /// The tabs picked and the lists opened in the open dashboard. They stay on this side.
    local: LocalState,
    /// Bumped when a dashboard is opened or left, so the timer of an earlier one stops.
    epoch: u64,
    /// Approve or Deny is on its way.
    deciding: bool,
    /// The terminals of the open dashboard by path. A terminal that leaves the view is dropped, which hangs its process up.
    terminals: HashMap<String, RunningTerminal>,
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

impl DashboardsView {
    pub fn new(state: Entity<AppState>, cx: &mut Context<Self>) -> Self {
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
        let mut view = Self {
            state,
            model: DashboardsModel::new(),
            focus: cx.focus_handle(),
            fields: HashMap::new(),
            terminals: HashMap::new(),
            local: LocalState::default(),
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
    #[cfg(any(test, feature = "previews"))]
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
            view.sync_terminals(cx);
        }
        view
    }

    /// Fills the list and opens a dashboard with a view, as a host's answers would, for tests of the main window.
    #[cfg(test)]
    pub fn load_for_test(&mut self, list: Vec<dashboards::Dashboard>, open: Option<(&str, DashboardView)>, cx: &mut Context<Self>) {
        self.model = DashboardsModel::with_list(list);
        if let Some((id, shown)) = open {
            self.model.open(id);
            self.model.apply_view(id, Ok(shown));
        }
        cx.notify();
    }

    /// Puts a terminal that shows `output` at `path`, for previews. It starts nothing.
    #[cfg(feature = "previews")]
    pub fn preview_terminal(&mut self, path: &str, output: &[u8], cols: usize, rows: usize, cx: &mut Context<Self>) {
        let height = rows as f32 * 16.5 + 12.0;
        let view = cx.new(|cx| TerminalView::preview(output, cols, rows, height, cx));
        self.terminals.insert(path.to_string(), RunningTerminal { view, dashboard: String::new(), command: vec![] });
    }

    /// The header menu (1), the edit popup (2) or the Capabilities sheet (3) open, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_popover(&mut self, kind: u8, cx: &mut Context<Self>) {
        match kind {
            1 => self.menu = true,
            3 => self.capabilities = true,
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
                this.sync_terminals(cx);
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
        self.terminals.clear();
        self.local = LocalState::default();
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
        self.terminals.clear();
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
        if !self.state.read(cx).offers_server_actions() {
            return;
        }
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
        if !self.state.read(cx).offers_server_actions() {
            return;
        }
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
        if !self.state.read(cx).offers_server_actions() {
            return;
        }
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

    /// "Ask again" in the Capabilities sheet: the host forgets its decisions and the dashboard waits for Approve or Deny.
    fn ask_again(&mut self, cx: &mut Context<Self>) {
        let Some(id) = self.model.open_id().map(str::to_string) else { return };
        if self.deciding {
            return;
        }
        self.deciding = true;
        self.on_host(
            cx,
            move |client| client.dashboard_reset_approval(&id).map_err(|e| host_message(&e)),
            |this, result, cx| {
                this.deciding = false;
                this.model.apply_decision(result);
                this.fetch_view(cx);
            },
        );
    }

    /// What a decided dashboard may do, in the words of its capabilities.
    fn capabilities_review(&self, review: &dashboards::CapabilitiesReview) -> AnyElement {
        let p = ui::palette();
        let mut col = div()
            .id("capabilities-review")
            .debug_selector(|| "capabilities-review".to_string())
            .flex()
            .flex_col()
            .gap_2()
            .child(div().text_base().font_weight(gpui::FontWeight::SEMIBOLD).child(SharedString::from(review.title.clone())))
            .child(ui::muted(review.status));
        for capability in &review.capabilities {
            col = col.child(
                card_frame()
                    .p(px(10.0))
                    .flex()
                    .flex_col()
                    .gap_0p5()
                    .child(div().text_sm().font_weight(gpui::FontWeight::SEMIBOLD).child(SharedString::from(capability.title.clone())))
                    .child(div().text_xs().font_family(MONO).text_color(rgb(p.muted)).whitespace_normal().child(SharedString::from(capability.detail.clone()))),
            );
        }
        if let Some(notice) = self.model.current().and_then(|o| o.decision_notice.clone()) {
            col = col.child(div().text_xs().text_color(rgb(p.warn)).child(SharedString::from(notice)));
        }
        col.into_any_element()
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

    /// Starts a terminal for each approved `terminal` node of the view, and drops the ones the view no longer has.
    fn sync_terminals(&mut self, cx: &mut Context<Self>) {
        let wanted: Vec<(String, Node)> = match self.model.current().and_then(|o| o.view.as_ref()) {
            Some(Ok(DashboardView { root: Some(root), .. })) => terminals(root).into_iter().map(|(p, n)| (p, n.clone())).collect(),
            _ => vec![],
        };
        let dashboard = self.model.open_id().map(str::to_string).unwrap_or_default();
        let setup = self.state.read(cx).setup.clone();
        let host = setup.filter(|_| terminal::unavailable_here().is_none() && !dashboard.is_empty());
        self.terminals.retain(|path, running| {
            running.dashboard == dashboard && wanted.iter().any(|(p, n)| p == path && n.command == running.command)
        });
        let Some(setup) = host else { return };
        for (path, node) in wanted {
            if self.terminals.contains_key(&path) {
                continue;
            }
            let connect = Connect {
                base: setup.client.base_url().to_string(),
                trust: setup.client.trust().clone(),
                token: setup.client.token().map(str::to_string),
                dashboard: dashboard.clone(),
                command: node.command.clone(),
            };
            let height = node.height.map_or(DEFAULT_TERMINAL_HEIGHT, |h| h as f32);
            let view = cx.new(|cx| TerminalView::new(connect, height, cx));
            self.terminals.insert(path, RunningTerminal { view, dashboard: dashboard.clone(), command: node.command.clone() });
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

impl DashboardsView {
    /// Draws a node of the open view with the shared renderer. What the person does comes back through `on_node_action`.
    fn node(&self, node: &Node, path: &str, window: &Window, cx: &mut Context<Self>) -> AnyElement {
        let weak = cx.entity().downgrade();
        let sink: Sink = Rc::new(move |action, _, app| {
            weak.update(app, |this, cx| this.on_node_action(action, cx)).ok();
        });
        let controls = self.model.current().map(|o| &o.controls);
        let field = |path: &str| self.fields.get(path).map(|f| f.input.clone());
        let picture = |url: &str| match self.pictures.get(url) {
            Some(Picture::Ready(image)) => Some(image.clone()),
            _ => None,
        };
        let value = |path: &str, node: &Node| controls.map(|c| c.value(path, node)).unwrap_or_default();
        let terminal = |path: &str| self.terminals.get(path).map(|t| t.view.clone().into_any_element());
        let env = NodeEnv { sink, prefix: "", local: &self.local, field: &field, picture: &picture, value: &value, terminal: &terminal };
        node_view::draw(&env, node, path, window)
    }

    fn on_node_action(&mut self, action: NodeAction, cx: &mut Context<Self>) {
        match action {
            NodeAction::Click(handler) => self.enqueue(Outgoing::click(&handler), cx),
            NodeAction::Control { path, handler, value } => self.set_control(&path, handler.as_deref(), value, cx),
            other => {
                if self.local.apply(&other) {
                    cx.notify();
                }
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
                        ui::button("deny", "Deny", if busy { p.muted } else { p.text }).debug_selector(|| "deny".to_string())
                            .on_click(cx.listener(|this, _, _, cx| this.decide(false, cx))),
                    )
                    .child(
                        ui::button("approve", "Approve", if busy { p.muted } else { p.text }).debug_selector(|| "approve".to_string())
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
        let mut page = div().id("dashboard-page").flex_1().min_h_0().overflow_y_scroll().pt(ui::under_header(16.0)).pb_4().px(ui::gutter(16.0)).flex().flex_col().gap_3();
        if let Some(notice) = open.notice.clone().or_else(|| self.problem.clone()) {
            page = page.child(
                div()
                    .p_2p5()
                    .rounded(px(8.0))
                    .bg(rgba((p.warn << 8) | 0x1f))
                    .flex()
                    .items_center()
                    .gap_2()
                    .child(div().flex_1().min_w_0().text_size(crate::ui::tpx(12.0)).whitespace_normal().child(SharedString::from(notice)))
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
                    .text_size(crate::ui::tpx(12.0))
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
                            .child(div().text_size(crate::ui::tpx(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).text_color(rgb(p.warn)).child("This dashboard's code failed"))
                            .child(div().text_size(crate::ui::tpx(12.0)).font_family(MONO).whitespace_normal().child(SharedString::from(error.clone())))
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
        let header = ui::bar()
            .gap_2()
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
            .child(div().flex_1().min_w_0().text_size(crate::ui::tpx(15.0)).font_weight(gpui::FontWeight::BOLD).child(SharedString::from(title)))
            .children(updated.map(|u| div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(SharedString::from(u))))
            .child(self.header_button("dashboard-refresh", "icons/refresh.svg", cx.listener(|this, _, _, cx| this.fetch_view(cx))))
            .child(self.header_button(
                "dashboard-menu",
                "icons/ellipsis.svg",
                cx.listener(|this, _, window, cx| {
                    this.menu = !this.menu;
                    window.focus(&this.focus, cx);
                    cx.notify();
                }),
            ));
        div().relative().flex_1().min_h_0().flex().flex_col().child(page).child(ui::pinned(header)).into_any_element()
    }

    fn header_button(&self, id: &'static str, icon: &'static str, on: impl Fn(&gpui::ClickEvent, &mut Window, &mut gpui::App) + 'static) -> gpui::Stateful<gpui::Div> {
        let p = ui::palette();
        div()
            .id(id)
            .debug_selector(|| id.to_string())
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
        self.on_host(cx, move |client| client.dashboard_script(&id).map_err(|e| host_message(&e)), |this, result, cx| match result {
            Ok(path) => {
                let same = this.state.read(cx).setup.as_ref().is_none_or(|s| s.same_computer());
                if same && !std::path::Path::new(&path).exists() {
                    this.problem = Some("The dashboard's code is not on this computer.".into());
                    return;
                }
                this.state.update(cx, |state, cx| state.open_server_path(&path, false, cx));
            }
            Err(e) => this.problem = Some(e),
        });
        cx.notify();
    }

    fn delete(&mut self, cx: &mut Context<Self>) {
        if !self.state.read(cx).offers_server_actions() {
            return;
        }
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
        // The list may not hold the open dashboard yet, for one opened from a link. The open view carries its entry too.
        let open = self.model.open_id().map(str::to_string);
        let from_view = self.model.current().and_then(|o| o.view.as_ref()).and_then(|v| v.as_ref().ok()).map(|v| &v.dashboard);
        let Some(d) = open.as_deref().and_then(|id| self.model.dashboards().iter().find(|d| d.id == id).or(from_view.filter(|d| d.id == id))) else { return };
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
        if !self.state.read(cx).offers_server_actions() {
            return;
        }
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
            .debug_selector(|| id.to_string())
            .h(px(26.0))
            .px_2()
            .flex()
            .items_center()
            .gap_2()
            .rounded_md()
            .text_size(crate::ui::tpx(13.0))
            .text_color(rgb(colour))
            .cursor_pointer()
            .hover(|s| s.bg(crate::ui::hover_fill()))
            .child(gpui::svg().path(icon).size(px(13.0)).text_color(rgb(colour)))
            .child(label)
    }

    /// The dropdown under the "..." button.
    fn menu_popover(&self, cx: &mut Context<Self>) -> AnyElement {
        div()
            .debug_selector(|| "dashboard-menu-panel".to_string())
            .w(px(190.0))
            .p_1()
            .rounded(px(8.0))
            .bg(ui::popover_bg())
            .border_1()
            .border_color(ui::popover_edge())
            .shadow_md()
            .flex()
            .flex_col()
            .child(self.menu_item("menu-icon", "icons/dash-star.svg", "Edit dashboard\u{2026}", false).on_own_click(cx.listener(|this, _, _, cx| this.open_editor(cx))))
            .child(self.menu_item("menu-code", "icons/dash-doc.svg", "Edit code\u{2026}", false).on_own_click(cx.listener(|this, _, _, cx| this.edit_code(cx))))
            .child(self.menu_item("menu-capabilities", "icons/shield-check.svg", "Capabilities\u{2026}", false).on_own_click(cx.listener(|this, _, _, cx| {
                this.menu = false;
                this.capabilities = true;
                cx.notify();
            })))
            .child(div().my_1().h(px(1.0)).bg(ui::divider()))
            .child(self.menu_item("menu-delete", "icons/trash.svg", "Delete dashboard\u{2026}", true).on_own_click(cx.listener(|this, _, _, cx| {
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
        let head = |text: &str| div().text_size(crate::ui::tpx(10.0)).font_weight(gpui::FontWeight::SEMIBOLD).text_color(rgb(p.muted)).child(SharedString::from(text.to_uppercase()));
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
            .debug_selector(|| "dashboard-editor-panel".to_string())
            .w(px(340.0))
            .p_3()
            .rounded(px(10.0))
            .bg(ui::popover_bg())
            .border_1()
            .border_color(ui::popover_edge())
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
            .children(editor.error.as_ref().map(|e| div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.bad)).child(SharedString::from(e.clone()))))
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
        let backdrop = ui::dialog_scrim;
        if self.delete_asked {
            let title = self.model.open_id().and_then(|id| self.model.dashboards().iter().find(|d| d.id == id)).map(|d| d.title.clone()).unwrap_or_default();
            return Some(
                backdrop()
                    .child(
                        div()
                            .w(px(360.0))
                            .p_4()
                            .rounded(px(12.0))
                            .bg(ui::dialog_bg())
                            .border_1()
                            .border_color(ui::dialog_edge())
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
                                    .child(ui::dialog_text_button("delete-no", "Cancel", p.text).on_click(cx.listener(|this, _, _, cx| {
                                        this.delete_asked = false;
                                        cx.notify();
                                    })))
                                    .child(ui::dialog_text_button("delete-yes", "Delete dashboard", p.bad).on_click(cx.listener(|this, _, _, cx| this.delete(cx)))),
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
                                .bg(ui::dialog_bg())
                            .border_1()
                            .border_color(ui::dialog_edge())
                                .flex()
                                .flex_col()
                                .child(div().id("capabilities-body").overflow_y_scroll().p_3().child(match dashboards::capabilities_sheet(&view.dashboard) {
                                    dashboards::CapabilitiesSheet::Decide(_) => self.approval(view, cx),
                                    dashboards::CapabilitiesSheet::Review(review) => self.capabilities_review(&review),
                                }))
                                .child(
                                    div().flex().justify_end().gap_2().px_3().pb_3().when(!view.dashboard.pending() && self.model.read_only().is_none(), |row| {
                                        row.child(ui::dialog_text_button("capabilities-ask-again", "Ask again", p.text).debug_selector(|| "capabilities-ask-again".to_string()).on_click(cx.listener(|this, _, _, cx| this.ask_again(cx))))
                                    }).child(
                                        ui::dialog_text_button("capabilities-close", "Close", p.text).on_click(cx.listener(|this, _, _, cx| {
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
                            .bg(ui::dialog_bg())
                            .border_1()
                            .border_color(ui::dialog_edge())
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
                                    .child(ui::dialog_text_button("confirm-no", "Cancel", p.text).on_click(cx.listener(|this, _, _, cx| this.answer(false, cx))))
                                    .child(ui::dialog_text_button("confirm-yes", "OK", p.text).on_click(cx.listener(|this, _, _, cx| this.answer(true, cx)))),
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
                        .bg(ui::dialog_bg())
                            .border_1()
                            .border_color(ui::dialog_edge())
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
                                .child(ui::dialog_text_button("sheet-done", "Done", p.text).on_click(cx.listener(move |this, _, _, cx| {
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
        let error = self.model.page_error().map(str::to_string);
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
                    .child({
                        let view = cx.entity().downgrade();
                        // The panel hangs from the header's right edge, under the "..." button, and stays inside the window.
                        ui::overlay_layer("dashboards-popover", gpui::Anchor::TopRight, content, None, move |_, app| {
                            let _ = view.update(app, |this, cx| {
                                if this.editor.is_some() {
                                    this.cancel_editor(cx);
                                } else {
                                    this.menu = false;
                                    cx.notify();
                                }
                            });
                        })
                        .top(px(42.0))
                        .right(px(ui::HEADER_PAD))
                    }),
            )
        } else {
            None
        };
        div()
            .id("dashboards")
            .track_focus(&self.focus)
            .on_key_down(cx.listener(|this, event: &gpui::KeyDownEvent, _, cx| {
                // Esc closes the edit popup, or else the "..." menu.
                if event.keystroke.key != "escape" {
                    return;
                }
                if this.editor.is_some() {
                    this.cancel_editor(cx);
                } else if this.menu {
                    this.menu = false;
                    cx.notify();
                } else {
                    return;
                }
                cx.stop_propagation();
            }))
            .relative()
            .size_full()
            .flex()
            .flex_col()
            .text_color(rgb(p.text))
            .child(body)
            .when(!status.is_empty(), |c| c.child(div().absolute().bottom_0().left_0().w_full().px_3().py_1().text_xs().text_color(rgb(p.bad)).child(SharedString::from(status))))
            .children(popover)
            .children(overlay)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use gpui::{Modifiers, TestAppContext, VisualTestContext};
    use std::sync::mpsc::channel;

    fn open_dashboard_window(cx: &mut TestAppContext) -> (gpui::WindowHandle<DashboardsView>, VisualTestContext) {
        let (commands, _unused) = channel();
        let state = cx.new(|_| AppState::new(commands));
        let work = dashboards::Dashboard {
            id: "d1".into(),
            title: "Work".into(),
            icon: "briefcase".into(),
            color: "teal".into(),
            approval: "approved".into(),
            decided: true,
            ..dashboards::Dashboard::default()
        };
        let shown = DashboardView { dashboard: work.clone(), ..DashboardView::default() };
        let window = cx.add_window(|_, cx| DashboardsView::for_preview(state.clone(), vec![work], Some(("d1", shown)), cx));
        let vcx = VisualTestContext::from_window(window.into(), cx);
        (window, vcx)
    }

    fn click(vcx: &mut VisualTestContext, selector: &'static str) {
        let bounds = vcx.debug_bounds(selector).unwrap_or_else(|| panic!("{selector} is drawn"));
        vcx.simulate_click(bounds.center(), Modifiers::none());
    }

    #[gpui::test]
    fn edit_dashboard_in_the_menu_opens_the_editor_and_escape_closes_it(cx: &mut TestAppContext) {
        let (window, mut vcx) = open_dashboard_window(cx);
        click(&mut vcx, "dashboard-menu");
        assert!(vcx.debug_bounds("dashboard-menu-panel").is_some(), "the menu opens");
        click(&mut vcx, "menu-icon");
        assert!(vcx.debug_bounds("dashboard-editor-panel").is_some(), "Edit dashboard opens the editor");
        assert!(window.update(&mut vcx, |v, _, _| v.editor.is_some()).unwrap());
        vcx.simulate_keystrokes("escape");
        assert!(vcx.debug_bounds("dashboard-editor-panel").is_none(), "Esc closes the editor");
        assert!(window.update(&mut vcx, |v, _, _| v.editor.is_none() && v.saved == 0).unwrap());
    }

    #[gpui::test]
    fn capabilities_shows_what_a_decided_dashboard_may_do_and_the_request_for_a_pending_one(cx: &mut TestAppContext) {
        let (window, mut vcx) = open_dashboard_window(cx);
        click(&mut vcx, "dashboard-menu");
        click(&mut vcx, "menu-capabilities");
        assert!(vcx.debug_bounds("dashboard-menu-panel").is_none(), "the menu closes");
        assert!(vcx.debug_bounds("capabilities-review").is_some(), "an approved dashboard shows what it may do, not a broken request");
        assert!(vcx.debug_bounds("capabilities-ask-again").is_some(), "with Ask again");
        // The host answers Ask again with the dashboard waiting: the sheet turns into the request.
        window
            .update(&mut vcx, |v, _, cx| {
                let pending = dashboards::Dashboard {
                    id: "d1".into(),
                    title: "Work".into(),
                    approval: "pending".into(),
                    pending_tokens: vec!["prompt".into()],
                    capabilities: vec![dashboards::Capability { kind: "prompt".into(), title: "Ask the pet".into(), detail: "d".into(), is_new: true }],
                    ..dashboards::Dashboard::default()
                };
                v.model.apply_decision(Ok(pending));
                cx.notify();
            })
            .unwrap();
        vcx.run_until_parked();
        assert!(vcx.debug_bounds("capabilities-review").is_none());
        assert!(vcx.debug_bounds("approve").is_some(), "Approve and Deny show for the pending dashboard");
        assert!(vcx.debug_bounds("deny").is_some());
    }

    /// A host that answers every request with `body` as JSON, and records the request lines.
    fn host(body: String) -> (String, std::sync::Arc<std::sync::Mutex<Vec<String>>>) {
        use std::io::{BufRead, BufReader, Read, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let seen = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let log = seen.clone();
        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(stream) = stream else { return };
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut line = String::new();
                reader.read_line(&mut line).unwrap();
                let mut length = 0usize;
                loop {
                    let mut h = String::new();
                    reader.read_line(&mut h).unwrap();
                    if h.trim().is_empty() {
                        break;
                    }
                    if let Some((k, v)) = h.split_once(':') {
                        if k.eq_ignore_ascii_case("content-length") {
                            length = v.trim().parse().unwrap_or(0);
                        }
                    }
                }
                let mut rest = vec![0u8; length];
                reader.read_exact(&mut rest).unwrap();
                log.lock().unwrap().push(line.trim_end().to_string());
                let head = format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len());
                let mut out = stream;
                out.write_all(head.as_bytes()).unwrap();
                out.write_all(body.as_bytes()).unwrap();
            }
        });
        (url, seen)
    }

    /// S2: Edit code asks the host for the script (`GET /v1/dashboards/:id/script`) and opens the path it names, as the Mac does.
    #[gpui::test]
    fn edit_code_asks_the_host_for_the_script_and_opens_the_path(cx: &mut TestAppContext) {
        let dir = tempfile::tempdir().unwrap();
        let script = dir.path().join("script.js");
        std::fs::write(&script, "export default {};").unwrap();
        let (url, seen) = host(serde_json::json!({ "path": script.to_string_lossy() }).to_string());
        let (commands, _unused) = channel();
        let state = cx.new(|_| {
            let mut state = AppState::new(commands);
            state.setup = Some(crate::state::Setup {
                client: std::sync::Arc::new(ironpet_shell_core::client::Client::new(&url, Some("t".into()))),
                settings: std::sync::Arc::new(ironpet_shell_core::desktop_settings::SettingsStore::new(dir.path().join("s.json"))),
                host_name: "Studio".into(),
            });
            state
        });
        let work = dashboards::Dashboard { id: "d1".into(), title: "Work".into(), icon: "briefcase".into(), color: "teal".into(), approval: "approved".into(), decided: true, ..dashboards::Dashboard::default() };
        let shown = DashboardView { dashboard: work.clone(), ..DashboardView::default() };
        let window = cx.add_window(|_, cx| DashboardsView::for_preview(state.clone(), vec![work], Some(("d1", shown)), cx));
        let mut vcx = VisualTestContext::from_window(window.into(), cx);
        click(&mut vcx, "dashboard-menu");
        click(&mut vcx, "menu-code");
        assert!(vcx.debug_bounds("dashboard-menu-panel").is_none(), "the menu closes");
        for _ in 0..100 {
            vcx.run_until_parked();
            if !state.read_with(&vcx, |s, _| s.opened_server_paths.is_empty()) {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        assert_eq!(seen.lock().unwrap().iter().filter(|l| l.starts_with("GET /v1/dashboards/d1/script")).count(), 1, "{:?}", seen.lock().unwrap());
        assert_eq!(state.read_with(&vcx, |s, _| s.opened_server_paths.clone()), vec![(script.to_string_lossy().to_string(), false)]);
    }
}
