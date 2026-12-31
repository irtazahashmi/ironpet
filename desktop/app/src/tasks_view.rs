//! The Inbox screen: the host's items as a task list, as the Mac's Inbox is. A header with the count, the grouping menu, Labels and
//! Search. An Add a task line that opens a short form. Needs you at the top, then the groups with a checkbox on each row, and Resolved
//! today at the bottom. A row shows its date and remove buttons under the pointer or the keyboard focus, and its details open in a
//! panel beside the list.

use std::collections::HashMap;
use std::rc::Rc;

use gpui::{div, prelude::*, px, rgb, App, Context, Entity, FocusHandle, Focusable, SharedString, Window};
use ironpet_shell_core::calendar_grid;
use ironpet_shell_core::inbox::{self, GroupBy, InboxFilter, RowAction};
use ironpet_shell_core::models::{NeedsYouEntry, ResolvedItem, Task};
use ironpet_shell_core::tasks::{is_day, AddForm, DueChoice, TaskEdit};

use crate::state::AppState;
use crate::text_input::{InputEvent, TextInput};
use crate::ui::{self, OwnClick};

/// The menu that is open under the header.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Menu {
    Group,
    Labels,
}

/// What the calendar popup sets when a day is clicked.
#[derive(Clone, PartialEq, Eq)]
enum CalendarFor {
    /// The Add a task form's due day.
    Add,
    /// The due day of the item with this id, from its row or its details panel.
    Due(String),
}

/// The open calendar popup and the month it shows.
struct Calendar {
    target: CalendarFor,
    year: i32,
    month: u32,
}

/// A drag of the details panel's left edge.
#[derive(Clone, Copy)]
struct PanelDrag {
    start_x: f32,
    start_width: f32,
    width: f32,
}

/// What a press does. The mouse and the Enter or Space key both run it.
type Press = Rc<dyn Fn(&mut Window, &mut App)>;

/// The fields of the details panel, for one item.
struct Panel {
    id: String,
    title: Entity<TextInput>,
    notes: Entity<TextInput>,
    label: Entity<TextInput>,
    due_menu: bool,
    /// The label picker under the Labels row is open. The `label` input is its search field.
    adding_label: bool,
    /// The labels this panel just sent and when, shown until the list shows them or a few seconds pass.
    sent_labels: Option<(std::time::Instant, Vec<String>)>,
}

/// The labels to show for an item: the ones just sent while the list still has the item's old labels, otherwise the list's.
fn effective_labels(sent: Option<&(std::time::Instant, Vec<String>)>, listed: &[String]) -> Vec<String> {
    match sent {
        // Until the list shows what was sent, or a few seconds pass (the host may have refused the edit).
        Some((at, new)) if new != listed && at.elapsed() < LABELS_PENDING => new.clone(),
        _ => listed.to_vec(),
    }
}

/// How long the labels just sent stay on screen while the list has not shown them yet.
const LABELS_PENDING: std::time::Duration = std::time::Duration::from_secs(5);

pub struct TasksView {
    state: Entity<AppState>,
    /// The list's scroll position, and a position a preview asks for once the list has been laid out.
    list_scroll: gpui::ScrollHandle,
    scroll_to: Option<f32>,
    /// The Add a task form: its fields, and the choices it keeps.
    add_title: Entity<TextInput>,
    add_notes: Entity<TextInput>,
    add_label: Entity<TextInput>,
    adding: bool,
    /// The Add a task line's focus, and whether the form just closed and gives the focus back to it.
    add_line: FocusHandle,
    refocus_add: bool,
    form: AddForm,
    add_label_open: bool,
    /// The calendar popup under Pick a date, for the form or for an item's due day.
    calendar: Option<Calendar>,
    /// The details panel's width, and the drag that changes it.
    panel_width: f32,
    panel_drag: Option<PanelDrag>,
    search: Entity<TextInput>,
    focus: FocusHandle,
    filter: InboxFilter,
    menu: Option<Menu>,
    /// The details panel beside the list.
    panel: Option<Panel>,
    /// The row whose date menu is open.
    due_row: Option<String>,
    /// The row under the pointer.
    hover: Option<String>,
    resolved_open: bool,
    row_focus: HashMap<String, FocusHandle>,
    /// Seconds since 1970 for the relative times. The previews fix it so a capture does not change from one run to the next.
    now: Option<i64>,
}

/// A state of the screen to draw in a preview.
#[cfg(feature = "previews")]
#[derive(Clone, Copy, Default)]
pub struct PreviewCase {
    pub group_by: Option<GroupBy>,
    /// The item whose details panel is open.
    pub details: Option<&'static str>,
    /// The Add a task form is open, with this title typed.
    pub adding: Option<&'static str>,
    /// The row under the pointer.
    pub hover: Option<&'static str>,
    /// The row whose date menu is open.
    pub due_menu: Option<&'static str>,
    /// Resolved today is open.
    pub resolved_open: bool,
    /// An item ticked in this visit.
    pub ticked: Option<&'static str>,
    /// The list scrolled down by this many points, so rows sit under the title bar.
    pub scrolled: Option<f32>,
    /// The Add a task form is open with Pick a date's calendar open, on this chosen day.
    pub calendar: Option<&'static str>,
    /// The Labels menu is open.
    pub labels_menu: bool,
    /// The open details panel shows this title instead of the item's.
    pub details_title: Option<&'static str>,
    /// The open details panel shows its label picker.
    pub panel_labels: bool,
}

impl TasksView {
    pub fn new(state: Entity<AppState>, _window: &mut Window, cx: &mut Context<Self>) -> Self {
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
        state.read(cx).refresh_lists();
        let group_by = state.read(cx).inbox_grouping();
        let add_title = cx.new(|cx| TextInput::new("Title", cx));
        cx.subscribe(&add_title, |this, _, event: &InputEvent, cx| {
            if matches!(event, InputEvent::Submit) {
                this.submit_add(cx);
            }
        })
        .detach();
        let add_notes = cx.new(|cx| TextInput::new("Notes", cx));
        let add_label = cx.new(|cx| TextInput::new("Labels, separated by commas", cx));
        cx.subscribe(&add_label, |this, input, event: &InputEvent, cx| {
            if matches!(event, InputEvent::Submit) {
                let text = input.update(cx, |input, cx| input.take_text(cx));
                this.form.add_labels(&text);
                cx.notify();
            }
        })
        .detach();
        // The form's buttons depend on what is typed, so each field redraws the view.
        for input in [&add_title, &add_notes, &add_label] {
            cx.observe(input, |_, _, cx| cx.notify()).detach();
        }
        let search = cx.new(|cx| TextInput::new("Search", cx));
        // The list narrows as the person types, so the field's text is read when the view draws.
        cx.observe(&search, |_, _, cx| cx.notify()).detach();
        let panel_width = ironpet_shell_core::tasks::saved_panel_width(state.read(cx).inbox_panel_width(), f32::MAX);
        Self {
            state,
            add_title,
            add_notes,
            add_label,
            adding: false,
            add_line: cx.focus_handle().tab_stop(true),
            list_scroll: gpui::ScrollHandle::new(),
            scroll_to: None,
            refocus_add: false,
            form: AddForm::default(),
            add_label_open: false,
            calendar: None,
            panel_width,
            panel_drag: None,
            search,
            focus: cx.focus_handle(),
            filter: InboxFilter { group_by, ..Default::default() },
            menu: None,
            panel: None,
            due_row: None,
            hover: None,
            resolved_open: false,
            row_focus: HashMap::new(),
            now: None,
        }
    }

    /// A view with a fixed clock in the state a preview names.
    #[cfg(feature = "previews")]
    pub fn for_preview(state: Entity<AppState>, window: &mut Window, now: i64, case: PreviewCase, cx: &mut Context<Self>) -> Self {
        let mut view = Self::new(state, window, cx);
        view.now = Some(now);
        view.filter.group_by = case.group_by.unwrap_or_default();
        view.hover = case.hover.map(str::to_string);
        view.resolved_open = case.resolved_open;
        if let Some(id) = case.ticked {
            view.state.update(cx, |state, _| {
                state.tasks.tick(id);
            });
        }
        if let Some(title) = case.adding {
            view.adding = true;
            view.add_title.update(cx, |input, cx| input.set_text(title, cx));
            view.add_notes.update(cx, |input, cx| input.set_text("", cx));
            view.form.choose_due(DueChoice::Today);
        }
        if let Some(day) = case.calendar {
            view.adding = true;
            view.add_title.update(cx, |input, cx| input.set_text("Book a room for the team day", cx));
            view.form.due = Some(DueChoice::Date(day.to_string()));
            view.open_calendar(CalendarFor::Add, cx);
        }
        if case.labels_menu {
            view.menu = Some(Menu::Labels);
        }
        if let Some(id) = case.details {
            view.open_details(id, cx);
            if let (Some(title), Some(panel)) = (case.details_title, view.panel.as_ref()) {
                panel.title.update(cx, |input, cx| input.set_text(title, cx));
            }
        }
        if let (true, Some(panel)) = (case.panel_labels, view.panel.as_mut()) {
            panel.adding_label = true;
        }
        view.due_row = case.due_menu.map(str::to_string);
        view.scroll_to = case.scrolled;
        view
    }

    fn now(&self) -> i64 {
        self.now.unwrap_or_else(inbox::now)
    }

    /// The items the list draws: the open ones and the ones ticked in this visit.
    fn shown(&self, cx: &App) -> Vec<Task> {
        self.state.read(cx).tasks.shown()
    }

    // The Add a task form.

    fn open_add(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.adding = true;
        window.focus(&self.add_title.read(cx).focus_handle(cx), cx);
        cx.notify();
    }

    fn cancel_add(&mut self, cx: &mut Context<Self>) {
        for input in [&self.add_title, &self.add_notes, &self.add_label] {
            input.update(cx, |input, cx| {
                input.take_text(cx);
            });
        }
        self.form = AddForm::default();
        self.adding = false;
        self.calendar = None;
        self.add_label_open = false;
        // The form's controls are gone, so the focus goes back to the line that opened it, and a keyboard user stays where they were.
        self.refocus_add = true;
        cx.notify();
    }

    /// The form as typed: the fields' text and the chips picked.
    fn typed_form(&self, cx: &App) -> AddForm {
        let mut form = self.form.clone();
        form.title = self.add_title.read(cx).text().to_string();
        form.notes = self.add_notes.read(cx).text().to_string();
        form
    }

    /// Add task, or Return in the title. Nothing is sent while the title is blank.
    fn submit_add(&mut self, cx: &mut Context<Self>) {
        let form = self.typed_form(cx);
        let Some(new) = form.to_new_task(self.now(), local_offset()) else { return };
        self.state.read(cx).add_task(new);
        self.cancel_add(cx);
    }

    fn pick_add_due(&mut self, choice: DueChoice, cx: &mut Context<Self>) {
        self.calendar = None;
        self.form.choose_due(choice);
        cx.notify();
    }

    // The calendar popup.

    /// The day of local "today", as `yyyy-MM-dd`.
    fn today(&self) -> String {
        ironpet_shell_core::timeline::day_key(self.now(), local_offset())
    }

    /// The day the calendar for `target` starts on: the due day it has now.
    fn calendar_chosen(&self, target: &CalendarFor, cx: &App) -> Option<String> {
        match target {
            CalendarFor::Add => self.form.due.as_ref().map(|choice| choice.day(self.now(), local_offset())),
            CalendarFor::Due(id) => {
                self.state.read(cx).tasks.tasks().iter().find(|t| t.id == *id).and_then(|t| t.due.clone()).filter(|d| is_day(d))
            }
        }
    }

    /// Opens the calendar on the month of the chosen day, or on this month.
    fn open_calendar(&mut self, target: CalendarFor, cx: &mut Context<Self>) {
        let (year, month) = self
            .calendar_chosen(&target, cx)
            .and_then(|day| calendar_grid::year_month(&day))
            .or_else(|| calendar_grid::year_month(&self.today()))
            .unwrap_or((1970, 1));
        self.calendar = Some(Calendar { target, year, month });
        cx.notify();
    }

    fn step_calendar(&mut self, delta: i32, cx: &mut Context<Self>) {
        if let Some(calendar) = self.calendar.as_mut() {
            (calendar.year, calendar.month) = calendar_grid::shift_month(calendar.year, calendar.month, delta);
            cx.notify();
        }
    }

    /// A click on a day sets the date and closes the popup.
    fn pick_day(&mut self, day: String, cx: &mut Context<Self>) {
        let Some(calendar) = self.calendar.take() else { return };
        match calendar.target {
            CalendarFor::Add => self.form.due = Some(DueChoice::Date(day)),
            CalendarFor::Due(id) => self.change_due(&id, Some(DueChoice::Date(day)), cx),
        }
        cx.notify();
    }

    /// The popup's "No date" link: clears the date and closes the popup.
    fn clear_day(&mut self, cx: &mut Context<Self>) {
        let Some(calendar) = self.calendar.take() else { return };
        match calendar.target {
            CalendarFor::Add => self.form.due = None,
            CalendarFor::Due(id) => self.change_due(&id, None, cx),
        }
        cx.notify();
    }

    /// Closes the topmost open overlay and says whether there was one. Esc and a click outside call it, so a second Esc closes the
    /// next one down, and the form closes last.
    fn close_top_overlay(&mut self, cx: &mut Context<Self>) -> bool {
        let closed = if self.calendar.is_some() {
            self.calendar = None;
            true
        } else if self.menu.is_some() {
            self.menu = None;
            true
        } else if self.due_row.is_some() || self.panel.as_ref().is_some_and(|p| p.due_menu) {
            self.due_row = None;
            if let Some(panel) = self.panel.as_mut() {
                panel.due_menu = false;
            }
            true
        } else if self.panel.as_ref().is_some_and(|p| p.adding_label) {
            if let Some(panel) = self.panel.as_mut() {
                panel.adding_label = false;
            }
            true
        } else if self.add_label_open {
            self.add_label_open = false;
            true
        } else {
            false
        };
        if closed {
            cx.notify();
        }
        closed
    }

    // Changes to an item.

    fn tick(&mut self, id: &str, cx: &mut Context<Self>) {
        self.state.update(cx, |state, _| state.tick_task(id));
        cx.notify();
    }

    fn reopen(&mut self, id: &str, cx: &mut Context<Self>) {
        self.state.read(cx).reopen_task(id);
        cx.notify();
    }

    fn remove(&mut self, id: &str, cx: &mut Context<Self>) {
        self.state.read(cx).delete_task(id);
        if self.panel.as_ref().is_some_and(|p| p.id == id) {
            self.panel = None;
        }
        cx.notify();
    }

    /// Sets the due day of an item and closes the date menu. `None` clears it.
    fn change_due(&mut self, id: &str, choice: Option<DueChoice>, cx: &mut Context<Self>) {
        let day = choice.map(|c| c.day(self.now(), local_offset()));
        self.state.read(cx).set_task_due(id, day);
        self.due_row = None;
        self.calendar = None;
        if let Some(panel) = self.panel.as_mut().filter(|p| p.id == id) {
            panel.due_menu = false;
        }
        cx.notify();
    }

    // The details panel.

    fn open_details(&mut self, id: &str, cx: &mut Context<Self>) {
        self.flush_panel(cx);
        if self.calendar.as_ref().is_some_and(|c| matches!(c.target, CalendarFor::Due(_))) {
            self.calendar = None;
        }
        let Some(task) = self.shown(cx).into_iter().find(|t| t.id == id) else { return };
        let field = |text: &str, placeholder: &'static str, multiline: bool, cx: &mut Context<Self>| {
            let text = text.to_string();
            cx.new(|cx| {
                let mut input = if multiline { TextInput::multiline(placeholder, cx) } else { TextInput::composer(placeholder, cx) }.commit_on_blur();
                input.set_text(&text, cx);
                input
            })
        };
        let title = field(&task.title, "Title", false, cx);
        let notes = field(&task.notes, "Add a description", true, cx);
        let label = cx.new(|cx| TextInput::new("Find or create a label", cx));
        cx.observe(&label, |_, _, cx| cx.notify()).detach();
        for input in [&title, &notes] {
            cx.subscribe(input, |this, _, event: &InputEvent, cx| {
                if matches!(event, InputEvent::Submit) {
                    this.flush_panel(cx);
                }
            })
            .detach();
        }
        cx.subscribe(&label, |this, input, event: &InputEvent, cx| {
            if matches!(event, InputEvent::Submit) {
                let text = input.update(cx, |input, cx| input.take_text(cx));
                this.submit_panel_label(&text, cx);
            }
        })
        .detach();
        self.panel = Some(Panel { id: task.id, title, notes, label, due_menu: false, adding_label: false, sent_labels: None });
        self.due_row = None;
        self.menu = None;
        cx.notify();
    }

    fn close_details(&mut self, cx: &mut Context<Self>) {
        self.flush_panel(cx);
        self.panel = None;
        if self.calendar.as_ref().is_some_and(|c| matches!(c.target, CalendarFor::Due(_))) {
            self.calendar = None;
        }
        cx.notify();
    }

    /// Saves the title and description when they changed, through the item's edit route.
    fn flush_panel(&mut self, cx: &mut Context<Self>) {
        let Some(panel) = &self.panel else { return };
        let Some(task) = self.state.read(cx).tasks.tasks().iter().find(|t| t.id == panel.id).cloned() else { return };
        let edit = TaskEdit {
            title: panel.title.read(cx).text().trim().to_string(),
            notes: panel.notes.read(cx).text().trim().to_string(),
            due: task.due.clone().unwrap_or_default(),
            labels: effective_labels(panel.sent_labels.as_ref(), &task.labels),
        };
        if edit.is_valid() && (edit.title != task.title || edit.notes != task.notes.trim()) {
            self.state.read(cx).edit_task(&task.id, edit);
        }
    }

    /// Sends the open item's labels as `labels` and shows them at once, until the next list arrives. Every change starts from what is
    /// shown, so two quick clicks on different labels both stick.
    fn set_panel_labels(&mut self, labels: Vec<String>, cx: &mut Context<Self>) {
        let Some(panel) = &self.panel else { return };
        let Some(task) = self.state.read(cx).tasks.shown().into_iter().find(|t| t.id == panel.id) else { return };
        let mut edit = TaskEdit::from_task(&task);
        edit.labels = labels.clone();
        self.state.read(cx).edit_task(&task.id, edit);
        if let Some(panel) = self.panel.as_mut() {
            panel.sent_labels = Some((std::time::Instant::now(), labels));
        }
        cx.notify();
    }

    /// The labels the open item shows now.
    fn panel_labels(&self, cx: &App) -> Vec<String> {
        let Some(panel) = &self.panel else { return Vec::new() };
        let listed = self.state.read(cx).tasks.shown().into_iter().find(|t| t.id == panel.id).map(|t| t.labels).unwrap_or_default();
        effective_labels(panel.sent_labels.as_ref(), &listed)
    }

    /// A click on a label of the picker or on a chip: adds it, or takes it off.
    fn toggle_panel_label(&mut self, label: &str, cx: &mut Context<Self>) {
        let next = inbox::toggle_label(&self.panel_labels(cx), label);
        self.set_panel_labels(next, cx);
    }

    /// Enter in the search field: makes the label that was typed, or toggles the one of that name.
    fn submit_panel_label(&mut self, text: &str, cx: &mut Context<Self>) {
        let typed = inbox::clean_label(text);
        if typed.is_empty() {
            return;
        }
        let current = self.panel_labels(cx);
        let existing = inbox::all_labels(&self.state.read(cx).tasks.shown()).into_iter().chain(current).find(|l| l.eq_ignore_ascii_case(&typed));
        self.toggle_panel_label(existing.as_deref().unwrap_or(&typed), cx);
    }

    // Pieces of the screen.

    /// A press that the mouse and the Enter or Space key both make.
    fn act(cx: &mut Context<Self>, f: impl Fn(&mut Self, &mut Window, &mut Context<Self>) + 'static) -> Press {
        let this = cx.entity().downgrade();
        Rc::new(move |window, app| {
            let _ = this.update(app, |view, cx| f(view, window, cx));
        })
    }

    /// Makes an element a control: the keyboard reaches it with Tab, Enter and Space press it, and it shows a ring when the keyboard
    /// has the focus.
    fn pressable<E>(element: E, press: Press) -> E
    where
        E: gpui::InteractiveElement + gpui::StatefulInteractiveElement,
    {
        let key_press = press.clone();
        element
            .tab_index(0)
            .focus_visible(|s| s.bg(ui::field_hover_fill()))
            .on_own_click(move |_, window, cx| press(window, cx))
            .on_key_down(move |event, window, cx| {
                if matches!(event.keystroke.key.as_str(), "enter" | "space") {
                    cx.stop_propagation();
                    key_press(window, cx)
                }
            })
    }

    /// A menu in the header: an icon, the choice and a chevron, with no frame.
    fn menu_button(id: &'static str, icon: &'static str, label: impl Into<SharedString>) -> gpui::Stateful<gpui::Div> {
        let p = ui::palette();
        div()
            .id(id)
            .debug_selector(move || id.to_string())
            .flex()
            .flex_none()
            .items_center()
            .gap_1p5()
            .h(px(24.0))
            .px_1p5()
            .min_w(px(24.0))
            .overflow_hidden()
            .whitespace_nowrap()
            .rounded_md()
            .text_size(crate::ui::tpx(13.0))
            .font_weight(gpui::FontWeight::SEMIBOLD)
            .cursor_pointer()
            .hover(|s| s.bg(crate::ui::hover_fill()))
            .child(gpui::svg().path(icon).size(px(14.0)).text_color(rgb(p.text)))
            .child(label.into())
            .child(gpui::svg().path("icons/chevron-down.svg").size(px(11.0)).text_color(rgb(p.muted)))
    }

    fn chip(&self, label: SharedString) -> gpui::Div {
        div()
            .px_2p5()
            .h(px(20.0))
            .flex()
            .flex_none()
            .items_center()
            .rounded_full()
            .bg(rgb(ui::palette().chip_bg))
            .text_size(crate::ui::tpx(11.0))
            .text_color(rgb(ui::palette().chip_text))
            .child(label)
    }

    /// A label on an item, as the Mac's `Chip`: 11.5 pt semibold, 9 by 3 padding, a capsule of the accent at 18%.
    fn label_chip(&self, label: impl Into<SharedString>) -> gpui::Stateful<gpui::Div> {
        let p = ui::palette();
        div()
            .id("label-chip")
            .flex_none()
            .px(px(9.0))
            .py(px(3.0))
            .rounded_full()
            .bg(gpui::rgba((p.accent << 8) | 0x2e))
            .text_size(crate::ui::tpx(11.5))
            .font_weight(gpui::FontWeight::SEMIBOLD)
            .text_color(rgb(p.text))
            .child(label.into())
    }

    /// The picker under an item's Labels row: a search field, every label with a check mark for the ones the item has, and "Create".
    fn label_picker(&self, current: &[String], cx: &mut Context<Self>) -> gpui::AnyElement {
        let p = ui::palette();
        let Some(panel) = &self.panel else { return div().into_any_element() };
        let typed = panel.label.read(cx).text().to_string();
        let mut all = inbox::all_labels(&self.state.read(cx).tasks.shown());
        for label in current {
            if !all.iter().any(|l| l.eq_ignore_ascii_case(label)) {
                all.push(label.clone());
            }
        }
        all.sort_by_key(|l| l.to_lowercase());
        let create = inbox::label_to_create(&all, &typed);
        let mut list = div().id("panel-labels-list").max_h(px(200.0)).overflow_y_scroll().flex().flex_col();
        for (ix, label) in inbox::label_choices(&all, &typed).into_iter().enumerate() {
            let on = current.iter().any(|l| l.eq_ignore_ascii_case(&label));
            let name = label.clone();
            let press = Self::act(cx, move |this, _, cx| this.toggle_panel_label(&name, cx));
            list = list.child(Self::pressable(
                div()
                    .id(("panel-labels-option", ix))
                    .debug_selector(move || format!("panel-labels-option-{ix}"))
                    .flex()
                    .items_center()
                    .gap_2()
                    .h(px(28.0))
                    .px_2()
                    .rounded_md()
                    .cursor_pointer()
                    .hover(|s| s.bg(ui::field_hover_fill()))
                    .role(gpui::Role::Button)
                    .aria_label(if on { format!("{label}, on this item") } else { label.clone() })
                    .text_size(crate::ui::tpx(13.0))
                    .child(div().size(px(14.0)).flex_none().when(on, |d| d.child(gpui::svg().path("icons/check.svg").size(px(14.0)).text_color(rgb(p.accent)))))
                    .child(div().flex_1().min_w_0().truncate().child(SharedString::from(label))),
                press,
            ));
        }
        if let Some(new) = create {
            let name = new.clone();
            let press = Self::act(cx, move |this, _, cx| {
                this.toggle_panel_label(&name, cx);
                if let Some(panel) = this.panel.as_ref() {
                    panel.label.update(cx, |input, cx| {
                        input.take_text(cx);
                    });
                }
            });
            list = list.child(Self::pressable(
                div()
                    .id("panel-labels-create")
                    .debug_selector(|| "panel-labels-create".to_string())
                    .flex()
                    .items_center()
                    .gap_2()
                    .h(px(28.0))
                    .px_2()
                    .rounded_md()
                    .cursor_pointer()
                    .hover(|s| s.bg(ui::field_hover_fill()))
                    .role(gpui::Role::Button)
                    .text_size(crate::ui::tpx(13.0))
                    .text_color(rgb(p.accent))
                    .child(gpui::svg().path("icons/plus.svg").size(px(14.0)).flex_none().text_color(rgb(p.accent)))
                    .child(div().flex_1().min_w_0().truncate().child(SharedString::from(format!("Create \"{new}\"")))),
                press,
            ));
        }
        div()
            .id("panel-labels-menu")
            .debug_selector(|| "panel-labels-menu".to_string())
            .w(px(240.0))
            .flex()
            .flex_col()
            .gap_1p5()
            .p_2()
            .rounded(px(10.0))
            .bg(ui::popover_bg())
            .border_1()
            .border_color(ui::popover_edge())
            .shadow_lg()
            .child(Self::field(&panel.label))
            .child(list)
            .into_any_element()
    }

    /// A small button such as Open, Focus or one of the form's choices.
    fn small_button(id: impl Into<gpui::ElementId>, label: impl Into<SharedString>, chosen: bool) -> gpui::Stateful<gpui::Div> {
        let p = ui::palette();
        div()
            .id(id)
            .flex()
            .flex_none()
            .items_center()
            .gap_1()
            .px_2p5()
            .h(px(24.0))
            .rounded_md()
            .bg(ui::quiet_fill())
            .border_1()
            .border_color(if chosen { rgb(p.accent) } else { gpui::rgba(0) })
            .text_size(crate::ui::tpx(12.0))
            .cursor_pointer()
            .hover(|s| s.bg(ui::field_hover_fill()))
            .role(gpui::Role::Button)
            .child(label.into())
    }

    /// A choice on the Add a task form: Today, Tomorrow, the date and Label. A blue outline marks the chosen one.
    fn form_chip(id: impl Into<gpui::ElementId>, label: impl Into<SharedString>, chosen: bool) -> gpui::Stateful<gpui::Div> {
        let p = ui::palette();
        div()
            .id(id)
            .flex()
            .flex_none()
            .items_center()
            .px(px(10.0))
            .h(px(28.0))
            .rounded(px(7.0))
            .bg(ui::quiet_fill())
            .border_2()
            .border_color(if chosen { rgb(p.accent) } else { gpui::rgba(0) })
            .text_size(crate::ui::tpx(13.0))
            .cursor_pointer()
            .hover(|s| s.bg(ui::field_hover_fill()))
            .role(gpui::Role::Button)
            .child(label.into())
    }

    /// The Open or Focus button with its arrow.
    fn arrow_button(id: impl Into<gpui::ElementId>, label: &'static str) -> gpui::Stateful<gpui::Div> {
        let p = ui::palette();
        Self::small_button(id, label, false)
            .h(px(20.0))
            .px_2()
            .text_size(crate::ui::tpx(11.0))
            .child(gpui::svg().path("icons/arrow-up-right.svg").size(px(10.0)).text_color(rgb(p.text)))
    }

    /// A square icon button on a row: the date and the remove button.
    fn icon_button(id: impl Into<gpui::ElementId>, icon: &'static str, action: RowAction, title: &str) -> gpui::Stateful<gpui::Div> {
        let p = ui::palette();
        let name = action.name(title);
        div()
            .id(id)
            .flex()
            .flex_none()
            .items_center()
            .justify_center()
            .size(px(24.0))
            .rounded_md()
            .cursor_pointer()
            .hover(|s| s.bg(ui::field_hover_fill()))
            .role(gpui::Role::Button)
            .aria_label(name.clone())
            .tooltip(ui::tooltip(name))
            .child(gpui::svg().path(icon).size(px(14.0)).text_color(rgb(p.text)))
    }

    fn field(input: &Entity<TextInput>) -> gpui::Div {
        div().px_3().py_1p5().rounded_md().bg(crate::ui::field_fill()).text_sm().child(input.clone())
    }

    /// A group heading: an icon, the title in capitals and the count.
    fn heading(title: &str, count: usize, icon: Option<&'static str>, colour: u32) -> gpui::Div {
        let p = ui::palette();
        div()
            .flex_none()
            .pt_2()
            .px_1()
            .flex()
            .items_center()
            .gap_1p5()
            .text_size(crate::ui::tpx(11.0))
            .font_weight(gpui::FontWeight::MEDIUM)
            .text_color(gpui::rgba((p.muted << 8) | 0xcc))
            .when_some(icon, |d, icon| d.child(gpui::svg().path(icon).size(px(13.0)).text_color(rgb(colour))))
            .child(SharedString::from(title.to_uppercase()))
            .child(div().font_weight(gpui::FontWeight::NORMAL).opacity(0.7).child(SharedString::from(count.to_string())))
    }

    /// The checkbox of a row: an empty circle, or a green check once ticked.
    fn checkbox(&self, id: impl Into<gpui::ElementId>, task: &Task, ticked: bool, cx: &mut Context<Self>) -> gpui::Stateful<gpui::Div> {
        let p = ui::palette();
        let task_id = task.id.clone();
        let action = if ticked { RowAction::Reopen } else { RowAction::Tick };
        let press = Self::act(cx, move |this, _, cx| if ticked { this.reopen(&task_id, cx) } else { this.tick(&task_id, cx) });
        let name = action.name(&task.title);
        let key = task.id.clone();
        let boxed = div()
            .id(id)
            .debug_selector(move || format!("inbox-check-{key}"))
            .size(px(18.0))
            .flex_none()
            .flex()
            .items_center()
            .justify_center()
            .rounded_full()
            .cursor_pointer()
            .role(gpui::Role::CheckBox)
            .aria_label(name.clone())
            .aria_toggled(if ticked { gpui::Toggled::True } else { gpui::Toggled::False })
            .tooltip(ui::tooltip(name))
            .when(!ticked, |d| d.border_1().border_color(rgb(p.muted)).hover(|s| s.bg(ui::field_hover_fill())))
            .when(ticked, |d| d.child(gpui::svg().path("icons/check.svg").size(px(16.0)).text_color(rgb(p.good))));
        Self::pressable(boxed, press)
    }

    fn row(&self, ix: usize, task: &Task, ticked: bool, now: i64, window: &Window, cx: &mut Context<Self>) -> gpui::Stateful<gpui::Div> {
        let p = ui::palette();
        let id = task.id.clone();
        let url = inbox::open_url(task).map(str::to_string);
        let due = inbox::due_text(task.due.as_deref(), now, local_offset());
        let second = inbox::second_text(task, self.filter.group_by, now);
        let handle = self.row_focus.get(&task.id).cloned();
        let focused = handle.as_ref().is_some_and(|h| h.contains_focused(window, cx));
        let menu_open = self.due_row.as_deref() == Some(task.id.as_str());
        let active = !ticked && (focused || menu_open || self.hover.as_deref() == Some(task.id.as_str()));
        let selected = self.panel.as_ref().is_some_and(|panel| panel.id == task.id);
        let (open_id, hover_id, details_id, date_id, remove_id) = (id.clone(), id.clone(), id.clone(), id.clone(), id.clone());
        let details = Self::act(cx, move |this, _, cx| this.open_details(&details_id, cx));
        let mut row = div()
            .id(("task", ix))
            .debug_selector(move || format!("task-row-{ix}"))
            .flex_none()
            .flex()
            .items_center()
            .gap_3()
            .px_3()
            .h(px(36.0))
            .rounded(px(8.0))
            .bg(if selected || active { ui::field_hover_fill() } else { ui::card_fill() })
            .cursor_pointer()
            .on_hover(cx.listener(move |this, hovered: &bool, _, cx| {
                if *hovered {
                    this.hover = Some(hover_id.clone());
                    cx.notify();
                } else if this.hover.as_deref() == Some(hover_id.as_str()) {
                    this.hover = None;
                    cx.notify();
                }
            }))
            .on_click(cx.listener(move |this, _, _, cx| this.open_details(&open_id, cx)));
        if let Some(handle) = &handle {
            row = row.track_focus(handle);
        }
        let title = div()
            .id(("title", ix))
            .flex_shrink(1.0)
            .min_w_0()
            .truncate()
            .text_size(crate::ui::tpx(13.0))
            .font_weight(gpui::FontWeight::MEDIUM)
            .when(ticked, |d| d.line_through().text_color(rgb(p.muted)))
            .role(gpui::Role::Button)
            .aria_label(RowAction::Details.name(&task.title))
            .child(SharedString::from(task.title.clone()));
        row.child(self.checkbox(("check", ix), task, ticked, cx))
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .items_center()
                    .gap_2()
                    .overflow_hidden()
                    .child(Self::pressable(title, details))
                    .child(
                        div()
                            .flex_shrink(6.0)
                            .min_w_0()
                            .truncate()
                            .text_size(crate::ui::tpx(12.0))
                            .text_color(rgb(p.muted))
                            .child(SharedString::from(second)),
                    ),
            )
            .children(task.labels.iter().map(|l| self.chip(SharedString::from(l.clone()))))
            .when_some(url, |row, url| {
                let open = Self::act(cx, move |_, _, _| open_in_browser(&url));
                row.child(Self::pressable(
                    Self::arrow_button(("open", ix), "Open").aria_label(RowAction::Open.name(&task.title)),
                    open,
                ))
            })
            .when(active, |row| {
                let toggle_id = date_id.clone();
                let date = Self::act(cx, move |this, _, cx| {
                    this.due_row = if this.due_row.as_deref() == Some(toggle_id.as_str()) { None } else { Some(toggle_id.clone()) };
                    this.calendar = None;
                    cx.notify();
                });
                let remove = Self::act(cx, move |this, _, cx| this.remove(&remove_id, cx));
                let close = Self::act(cx, |this, _, cx| {
                    this.due_row = None;
                    this.calendar = None;
                    cx.notify();
                });
                let panel = menu_open.then(|| self.due_panel(&date_id, cx));
                let button = Self::pressable(Self::icon_button(("date", ix), "icons/calendar.svg", RowAction::ChangeDue, &task.title), date);
                row.child(ui::dropdown(("date-overlay", ix), button, ui::Edge::Right, panel, move |window, app| close(window, app)).flex_none())
                    .child(Self::pressable(Self::icon_button(("remove", ix), "icons/x.svg", RowAction::Remove, &task.title).debug_selector(move || format!("inbox-remove-{ix}")), remove))
            })
            .when(!active, |row| match due {
                Some(due) => row.child(
                    div()
                        .flex_none()
                        .min_w(px(48.0))
                        .flex()
                        .justify_end()
                        .text_size(crate::ui::tpx(12.0))
                        .text_color(rgb(if due.overdue { p.bad } else { p.muted }))
                        .child(SharedString::from(due.text)),
                ),
                None => row,
            })
    }

    /// The panel under a row's date button or the panel's Due row: Today, Tomorrow, Pick a date and No due date, or the calendar once
    /// Pick a date was pressed.
    fn due_panel(&self, id: &str, cx: &mut Context<Self>) -> gpui::AnyElement {
        if self.calendar.as_ref().is_some_and(|c| c.target == CalendarFor::Due(id.to_string())) {
            return self.calendar_panel(cx);
        }
        let mut choices = div()
            .id("due-menu")
            .w(px(180.0))
            .flex()
            .flex_col()
            .gap_1()
            .p_2()
            .rounded(px(10.0))
            .bg(ui::popover_bg())
            .border_1()
            .border_color(ui::popover_edge())
            .shadow_lg();
        let options: [(&'static str, Option<DueChoice>); 3] =
            [("Today", Some(DueChoice::Today)), ("Tomorrow", Some(DueChoice::Tomorrow)), ("No due date", None)];
        for (ix, (label, choice)) in options.into_iter().enumerate() {
            let target = id.to_string();
            let press = Self::act(cx, move |this, _, cx| this.change_due(&target, choice.clone(), cx));
            choices = choices.child(Self::pressable(Self::small_button(("due-choice", ix), label, false).w_full(), press));
            if ix == 1 {
                let target = id.to_string();
                let pick = Self::act(cx, move |this, _, cx| this.open_calendar(CalendarFor::Due(target.clone()), cx));
                choices = choices.child(Self::pressable(Self::small_button("due-pick", "Pick a date", false).debug_selector(|| "due-pick".to_string()).w_full(), pick));
            }
        }
        choices.into_any_element()
    }

    /// The month calendar of the Pick a date popup: the month and its arrows, Mo to Su, the weeks with other months dimmed, today in a
    /// gray circle and the chosen day in a blue one, and a No date link.
    fn calendar_panel(&self, cx: &mut Context<Self>) -> gpui::AnyElement {
        let p = ui::palette();
        let Some(calendar) = &self.calendar else { return div().into_any_element() };
        let chosen = self.calendar_chosen(&calendar.target, cx).unwrap_or_default();
        let grid = calendar_grid::month_grid(calendar.year, calendar.month, &self.today(), &chosen);
        let arrow = |id: &'static str, icon: &'static str, name: &'static str, delta: i32, cx: &mut Context<Self>| {
            let press = Self::act(cx, move |this, _, cx| this.step_calendar(delta, cx));
            Self::pressable(
                div()
                    .id(id)
                    .flex()
                    .flex_none()
                    .items_center()
                    .justify_center()
                    .size(px(24.0))
                    .rounded_md()
                    .cursor_pointer()
                    .hover(|s| s.bg(ui::field_hover_fill()))
                    .role(gpui::Role::Button)
                    .aria_label(name)
                    .child(gpui::svg().path(icon).size(px(12.0)).text_color(rgb(p.text))),
                press,
            )
        };
        let cell = || div().w(px(32.0)).h(px(28.0)).flex().flex_none().items_center().justify_center();
        let mut panel = div()
            .id("calendar")
            .debug_selector(|| "calendar".to_string())
            .w(px(260.0))
            .flex()
            .flex_col()
            .gap_2()
            .p_3()
            .rounded(px(10.0))
            .bg(ui::popover_bg())
            .border_1()
            .border_color(ui::popover_edge())
            .shadow_lg()
            .text_color(rgb(p.text))
            .child(
                div()
                    .flex()
                    .items_center()
                    .child(
                        div().flex_1().text_size(crate::ui::tpx(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(SharedString::from(grid.title.clone())),
                    )
                    .child(arrow("cal-prev", "icons/chevron-left.svg", "Previous month", -1, cx))
                    .child(arrow("cal-next", "icons/chevron-right.svg", "Next month", 1, cx)),
            )
            .child(div().flex().justify_center().child(div().flex().children(calendar_grid::WEEKDAY_HEADERS.map(|name| {
                cell().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(name)
            }))));
        let mut weeks = div().flex().flex_col().items_center();
        for (row, week) in grid.weeks.iter().enumerate() {
            let mut line = div().flex();
            for (col, day) in week.iter().enumerate() {
                let key = day.day.clone();
                let press = Self::act(cx, {
                    let key = key.clone();
                    move |this, _, cx| this.pick_day(key.clone(), cx)
                });
                let circle = div()
                    .size(px(26.0))
                    .flex()
                    .items_center()
                    .justify_center()
                    .rounded_full()
                    .text_size(crate::ui::tpx(13.0))
                    .when(!day.in_month, |d| d.opacity(0.35))
                    .when(day.today && !day.chosen, |d| d.bg(ui::field_hover_fill()))
                    .when(day.chosen, |d| d.bg(rgb(p.accent)).text_color(rgb(p.on_accent)))
                    .child(SharedString::from(day.number.to_string()));
                line = line.child(Self::pressable(
                    cell()
                        .id(("cal-day", row * 7 + col))
                        .debug_selector(move || format!("cal-day-{key}"))
                        .cursor_pointer()
                        .role(gpui::Role::Button)
                        .aria_label(SharedString::from(day.day.clone()))
                        .child(circle),
                    press,
                ));
            }
            weeks = weeks.child(line);
        }
        panel = panel.child(weeks);
        let clear = Self::act(cx, |this, _, cx| this.clear_day(cx));
        panel
            .child(Self::pressable(
                div()
                    .id("cal-clear")
                    .debug_selector(|| "cal-clear".to_string())
                    .text_size(crate::ui::tpx(13.0))
                    .text_color(rgb(p.accent))
                    .cursor_pointer()
                    .role(gpui::Role::Button)
                    .aria_label("No date")
                    .child("No date"),
                clear,
            ))
            .into_any_element()
    }

    fn needs_row(&self, ix: usize, entry: &NeedsYouEntry, on_server_computer: bool, cx: &mut Context<Self>) -> gpui::Stateful<gpui::Div> {
        let p = ui::palette();
        let icon = match entry.kind.as_str() {
            "terminal" => "icons/dash-terminal.svg",
            "agent_prompt" => "icons/agent-hand.svg",
            _ => "icons/eye.svg",
        };
        let url = entry.url.clone().filter(|u| u.starts_with("https://") || u.starts_with("http://"));
        let focus_terminal = matches!(entry.kind.as_str(), "terminal" | "agent_prompt");
        let id = entry.id.clone();
        let button = if focus_terminal {
            let press = Self::act(cx, move |this, _, cx| this.state.read(cx).focus_needs_you(&id));
            let help = if on_server_computer {
                "Brings the terminal forward."
            } else {
                "Brings the terminal forward on the server's computer."
            };
            Some(Self::pressable(
                Self::arrow_button(("needs-action", ix), "Focus").aria_label(format!("Focus {}", entry.title)).tooltip(ui::tooltip(help)),
                press,
            ))
        } else {
            url.map(|url| {
                let press = Self::act(cx, move |_, _, _| open_in_browser(&url));
                Self::pressable(Self::arrow_button(("needs-action", ix), "Open").aria_label(format!("Open {}", entry.title)), press)
            })
        };
        div()
            .id(("needs", ix))
            .flex_none()
            .flex()
            .items_center()
            .gap_3()
            .px_3()
            .h(px(36.0))
            .rounded(px(8.0))
            .bg(ui::card_fill())
            .child(gpui::svg().path(icon).size(px(16.0)).flex_none().text_color(rgb(p.text)))
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .items_center()
                    .gap_2()
                    .overflow_hidden()
                    .child(
                        div()
                            .flex_shrink(1.0)
                            .min_w_0()
                            .truncate()
                            .text_size(crate::ui::tpx(13.0))
                            .font_weight(gpui::FontWeight::MEDIUM)
                            .child(SharedString::from(entry.title.clone())),
                    )
                    .child(
                        div()
                            .flex_shrink(2.0)
                            .min_w_0()
                            .truncate()
                            .text_size(crate::ui::tpx(12.0))
                            .text_color(rgb(p.muted))
                            .child(SharedString::from(entry.detail.clone())),
                    ),
            )
            .children(button)
    }

    fn resolved_row(&self, ix: usize, item: &ResolvedItem) -> gpui::Stateful<gpui::Div> {
        let p = ui::palette();
        let when = item.resolved.as_deref().and_then(|t| inbox::clock(t, local_offset())).unwrap_or_default();
        div()
            .id(("resolved", ix))
            .flex_none()
            .flex()
            .items_center()
            .gap_3()
            .px_3()
            .h(px(36.0))
            .rounded(px(8.0))
            .bg(ui::card_fill())
            .child(
                div()
                    .size(px(18.0))
                    .flex_none()
                    .flex()
                    .items_center()
                    .justify_center()
                    .child(gpui::svg().path("icons/check.svg").size(px(16.0)).text_color(rgb(p.good))),
            )
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .items_center()
                    .gap_2()
                    .overflow_hidden()
                    .child(
                        div()
                            .flex_shrink(1.0)
                            .min_w_0()
                            .truncate()
                            .text_size(crate::ui::tpx(13.0))
                            .font_weight(gpui::FontWeight::MEDIUM)
                            .line_through()
                            .text_color(rgb(p.muted))
                            .child(SharedString::from(item.title.clone())),
                    )
                    .child(
                        div()
                            .flex_shrink(2.0)
                            .min_w_0()
                            .truncate()
                            .text_size(crate::ui::tpx(12.0))
                            .text_color(rgb(p.muted))
                            .child(SharedString::from(inbox::resolved_text(item))),
                    ),
            )
            .child(div().flex_none().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child(SharedString::from(when)))
    }

    /// The Add a task line, or the short form once it is open.
    fn add_area(&self, cx: &mut Context<Self>) -> gpui::AnyElement {
        let p = ui::palette();
        let edge = ui::field_edge();
        if !self.adding {
            let open = Self::act(cx, |this, window, cx| this.open_add(window, cx));
            let line = div()
                .id("add-task")
                .flex_none()
                .flex()
                .items_center()
                .gap_3()
                .px_3()
                .h(px(40.0))
                .rounded(px(8.0))
                .border_1()
                .border_color(edge)
                .text_size(crate::ui::tpx(13.0))
                .text_color(rgb(p.muted))
                .cursor_pointer()
                .hover(|s| s.bg(ui::card_fill()))
                .track_focus(&self.add_line)
                .role(gpui::Role::Button)
                .aria_label("Add a task")
                .child(gpui::svg().path("icons/plus.svg").size(px(14.0)).text_color(rgb(p.text)))
                .child("Add a task");
            return Self::pressable(line, open).into_any_element();
        }
        let form = self.typed_form(cx);
        let can_add = form.can_add();
        let due_now = form.due.clone();
        let chip = |ix: usize, label: &'static str, choice: DueChoice, cx: &mut Context<Self>| {
            let chosen = due_now.as_ref() == Some(&choice);
            let target = choice.clone();
            let press = Self::act(cx, move |this, _, cx| this.pick_add_due(target.clone(), cx));
            Self::pressable(Self::form_chip(("add-due", ix), label, chosen), press)
        };
        let picked = match &due_now {
            Some(DueChoice::Date(day)) => Some(day.clone()),
            _ => None,
        };
        let pick_label = picked.as_deref().map_or_else(|| "Pick a date".to_string(), calendar_grid::short_day);
        let calendar_open = self.calendar.as_ref().is_some_and(|c| c.target == CalendarFor::Add);
        let pick = Self::act(cx, |this, _, cx| {
            if this.calendar.as_ref().is_some_and(|c| c.target == CalendarFor::Add) {
                this.calendar = None;
                cx.notify();
            } else {
                this.open_calendar(CalendarFor::Add, cx);
            }
        });
        let close_calendar = Self::act(cx, |this, _, cx| {
            this.calendar = None;
            cx.notify();
        });
        let label_toggle = Self::act(cx, |this, window, cx| {
            this.add_label_open = !this.add_label_open;
            if this.add_label_open {
                window.focus(&this.add_label.read(cx).focus_handle(cx), cx);
            }
            cx.notify();
        });
        let close_label = Self::act(cx, |this, _, cx| {
            this.add_label_open = false;
            cx.notify();
        });
        let cancel = Self::act(cx, |this, _, cx| this.cancel_add(cx));
        let add = Self::act(cx, |this, _, cx| this.submit_add(cx));
        let used: Vec<String> = inbox::all_labels(&self.state.read(cx).tasks.shown());
        let calendar = calendar_open.then(|| self.calendar_panel(cx));
        let label_panel = self.add_label_open.then(|| {
            let mut picker = div()
                .id("add-label-picker")
                .w(px(240.0))
                .flex()
                .flex_col()
                .gap_2()
                .p_3()
                .rounded(px(10.0))
                .bg(ui::popover_bg())
                .border_1()
                .border_color(ui::popover_edge())
                .shadow_lg()
                .child(Self::field(&self.add_label));
            let mut suggestions = div().flex().flex_wrap().gap_1p5();
            let mut any = false;
            for (ix, label) in used.into_iter().filter(|l| !self.form.labels.iter().any(|f| f.eq_ignore_ascii_case(l))).take(8).enumerate() {
                let name = label.clone();
                let press = Self::act(cx, move |this, _, cx| {
                    this.form.add_labels(&name);
                    cx.notify();
                });
                any = true;
                suggestions = suggestions.child(Self::pressable(Self::form_chip(("add-used", ix), label, false).h(px(22.0)).px_2().text_size(crate::ui::tpx(11.5)), press));
            }
            if any {
                picker = picker.child(suggestions);
            }
            picker.into_any_element()
        });
        let mut chips = div()
            .flex_1()
            .min_w_0()
            .flex()
            .flex_wrap()
            .items_center()
            .gap_2()
            .child(chip(0, "Today", DueChoice::Today, cx))
            .child(chip(1, "Tomorrow", DueChoice::Tomorrow, cx))
            .child(
                ui::dropdown(
                    "add-pick-overlay",
                    Self::pressable(Self::form_chip("add-pick", pick_label, picked.is_some()).debug_selector(|| "add-pick".to_string()), pick),
                    ui::Edge::Left,
                    calendar,
                    move |window, app| close_calendar(window, app),
                )
                .flex_none(),
            )
            .child(
                ui::dropdown(
                    "add-label-overlay",
                    Self::pressable(Self::form_chip("add-label", "Label", false), label_toggle),
                    ui::Edge::Left,
                    label_panel,
                    move |window, app| close_label(window, app),
                )
                .flex_none(),
            );
        for (ix, label) in self.form.labels.iter().enumerate() {
            let name = label.clone();
            let press = Self::act(cx, move |this, _, cx| {
                this.form.labels.retain(|l| *l != name);
                cx.notify();
            });
            chips = chips.child(Self::pressable(
                div()
                    .id(("add-labeled", ix))
                    .flex()
                    .flex_none()
                    .items_center()
                    .gap_1()
                    .px_2p5()
                    .h(px(26.0))
                    .rounded_full()
                    .bg(gpui::rgba((p.accent << 8) | 0x2e))
                    .text_size(crate::ui::tpx(12.0))
                    .font_weight(gpui::FontWeight::SEMIBOLD)
                    .cursor_pointer()
                    .role(gpui::Role::Button)
                    .aria_label(format!("Remove the label {label}"))
                    .child(SharedString::from(label.clone()))
                    .child(gpui::svg().path("icons/x.svg").size(px(9.0)).text_color(rgb(p.text))),
                press,
            ));
        }
        let submit = {
            let button = div()
                .id("add-submit")
                .px_3()
                .h(px(28.0))
                .flex()
                .items_center()
                .rounded(px(6.0))
                .text_size(crate::ui::tpx(13.0))
                .role(gpui::Role::Button)
                .aria_label("Add task")
                .child("Add task");
            if can_add {
                Self::pressable(button.bg(rgb(p.accent)).text_color(rgb(p.on_accent)).cursor_pointer(), add).into_any_element()
            } else {
                // Disabled while the title is blank: no press, and it is not a tab stop.
                button.bg(ui::field_fill()).text_color(rgb(p.muted)).opacity(0.6).into_any_element()
            }
        };
        let buttons = div()
            .flex()
            .flex_none()
            .items_center()
            .gap_3()
            .h(px(28.0))
            .child(Self::pressable(
                div().id("add-cancel").flex().items_center().cursor_pointer().role(gpui::Role::Button).text_size(crate::ui::tpx(13.0)).child("Cancel"),
                cancel,
            ))
            .child(submit);
        div()
            .id("add-form")
            .debug_selector(|| "add-form".to_string())
            .flex_none()
            .flex()
            .flex_col()
            .gap(px(10.0))
            .px_4()
            .py_3()
            .rounded(px(10.0))
            .border_1()
            .border_color(edge)
            .bg(ui::card_fill())
            .on_key_down(cx.listener(|this, event: &gpui::KeyDownEvent, _, cx| {
                if event.keystroke.key == "escape" {
                    cx.stop_propagation();
                    if !this.close_top_overlay(cx) {
                        this.cancel_add(cx);
                    }
                }
            }))
            .child(div().text_size(crate::ui::tpx(14.0)).child(self.add_title.clone()))
            .child(div().text_size(crate::ui::tpx(13.0)).text_color(rgb(p.muted)).child(self.add_notes.clone()))
            .child(div().flex().items_start().gap_3().child(chips).child(buttons))
            .into_any_element()
    }

    /// The details panel beside the list: where the item came from, its checkbox and title, the description, Due, Labels and Source,
    /// and Remove from Inbox.
    fn details(&self, task: &Task, ticked: bool, now: i64, window: &Window, cx: &mut Context<Self>) -> gpui::AnyElement {
        let p = ui::palette();
        let Some(panel) = &self.panel else { return div().into_any_element() };
        let origin = task.sources.first().and_then(|s| s.label.clone()).filter(|l| !l.is_empty());
        let found = task.created.as_deref().and_then(|c| inbox::arrived(c, now)).map(|w| w.to_lowercase());
        let origin = match (origin, found) {
            (Some(from), Some(when)) => Some(format!("{from}, {when}")),
            (from, when) => from.or(when),
        };
        let id = task.id.clone();
        let close = Self::act(cx, |this, _, cx| this.close_details(cx));
        let remove = {
            let id = id.clone();
            Self::act(cx, move |this, _, cx| this.remove(&id, cx))
        };
        let due = inbox::due_text(task.due.as_deref(), now, local_offset());
        let due_open = panel.due_menu;
        let toggle_due = {
            let id = id.clone();
            Self::act(cx, move |this, _, cx| {
                if let Some(panel) = this.panel.as_mut().filter(|panel| panel.id == id) {
                    panel.due_menu = !panel.due_menu;
                }
                this.calendar = None;
                cx.notify();
            })
        };
        let close_due = Self::act(cx, |this, _, cx| {
            this.calendar = None;
            if let Some(panel) = this.panel.as_mut() {
                panel.due_menu = false;
            }
            cx.notify();
        });
        let row = |icon: &'static str, name: &'static str| {
            div()
                .flex()
                .items_center()
                .gap_3()
                .px_3()
                .min_h(px(40.0))
                .text_size(crate::ui::tpx(13.0))
                .child(gpui::svg().path(icon).size(px(14.0)).flex_none().text_color(rgb(p.muted)))
                .child(div().w(px(56.0)).flex_none().text_color(rgb(p.muted)).child(name))
        };
        let divider = || div().h(px(1.0)).bg(ui::field_edge());
        let due_value = Self::pressable(
            div()
                .id("panel-due")
                .debug_selector(|| "panel-due".to_string())
                .flex()
                .items_center()
                .justify_end()
                .gap_1p5()
                .h(px(28.0))
                .rounded_md()
                .cursor_pointer()
                .role(gpui::Role::Button)
                .aria_label("Change the due date")
                .text_color(rgb(if due.as_ref().is_some_and(|d| d.overdue) { p.bad } else { p.text }))
                .child(SharedString::from(due.as_ref().map(|d| d.text.clone()).unwrap_or_else(|| "No due date".into())))
                .child(gpui::svg().path("icons/chevron-down.svg").size(px(11.0)).text_color(rgb(p.muted))),
            toggle_due,
        );
        let due_menu = (due_open && !ticked).then(|| self.due_panel(&task.id, cx));
        let due_cell = ui::dropdown("panel-due-overlay", due_value, ui::Edge::Right, due_menu, move |window, app| close_due(window, app))
            .flex_1()
            .flex()
            .justify_end();
        let mut card = div().flex_none().flex().flex_col().rounded(px(10.0)).bg(ui::card_fill());
        card = card.child(row("icons/calendar.svg", "Due").child(if ticked { div().flex_1().into_any_element() } else { due_cell.into_any_element() }));
        let shown_labels = effective_labels(panel.sent_labels.as_ref(), &task.labels);
        let mut labels = div().flex_1().flex().flex_wrap().items_center().justify_end().gap_1p5();
        for (ix, label) in shown_labels.iter().enumerate() {
            let name = label.clone();
            let press = Self::act(cx, move |this, _, cx| this.toggle_panel_label(&name, cx));
            labels = labels.child(Self::pressable(
                self.label_chip(label.clone()).id(("panel-label", ix)).debug_selector(move || format!("panel-label-{ix}")).cursor_pointer().role(gpui::Role::Button).aria_label(format!("Remove the label {label}")),
                press,
            ));
        }
        if !ticked {
            let toggle = Self::act(cx, |this, window, cx| {
                if let Some(panel) = this.panel.as_mut() {
                    panel.adding_label = !panel.adding_label;
                    if panel.adding_label {
                        window.focus(&panel.label.read(cx).focus_handle(cx), cx);
                    }
                }
                cx.notify();
            });
            let close = Self::act(cx, |this, _, cx| {
                if let Some(panel) = this.panel.as_mut() {
                    panel.adding_label = false;
                }
                cx.notify();
            });
            let add_text = if shown_labels.is_empty() { "Add a label" } else { "Add" };
            let trigger = Self::pressable(
                div()
                    .id("panel-add-label")
                    .debug_selector(|| "panel-add-label".to_string())
                    .text_color(rgb(p.accent))
                    .cursor_pointer()
                    .role(gpui::Role::Button)
                    .aria_label("Add a label")
                    .child(add_text),
                toggle,
            );
            let menu = panel.adding_label.then(|| self.label_picker(&shown_labels, cx));
            labels = labels.child(ui::dropdown("panel-labels-overlay", trigger, ui::Edge::Right, menu, move |window, app| close(window, app)).flex_none());
        }
        card = card.child(divider()).child(row("icons/tag.svg", "Labels").child(labels));
        if let Some(url) = inbox::open_url(task).map(str::to_string) {
            let open = Self::act(cx, move |_, _, _| open_in_browser(&url));
            card = card.child(divider()).child(row("icons/arrow-up-right.svg", "Source").child(
                div().flex_1().flex().justify_end().child(Self::pressable(
                    div()
                        .id("panel-open-source")
                        .text_color(rgb(p.accent))
                        .cursor_pointer()
                        .role(gpui::Role::Button)
                        .aria_label("Open source")
                        .child("Open source"),
                    open,
                )),
            ));
        }
        let mut body = div()
            .id("task-panel-body")
            .flex_1()
            .min_h_0()
            .overflow_y_scroll()
            .flex()
            .flex_col()
            .gap(px(14.0))
            .px_4()
            .child(
                div()
                    .flex()
                    .items_start()
                    .gap_3()
                    .child(div().pt(px(2.0)).child(self.checkbox("panel-check", task, ticked, cx)))
                    .child(if ticked {
                        div()
                            .flex_1()
                            .min_w_0()
                            .text_size(crate::ui::tpx(15.0))
                            .font_weight(gpui::FontWeight::SEMIBOLD)
                            .line_through()
                            .text_color(rgb(p.muted))
                            .whitespace_normal()
                            .child(SharedString::from(task.title.clone()))
                    } else {
                        div().flex_1().min_w_0().overflow_hidden().text_size(crate::ui::tpx(15.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(panel.title.clone())
                    }),
            );
        if ticked {
            if !task.notes.trim().is_empty() {
                body = body.child(div().text_size(crate::ui::tpx(13.0)).child(SharedString::from(task.notes.clone())));
            }
        } else {
            body = body.child(div().text_size(crate::ui::tpx(13.0)).child(panel.notes.clone()));
        }
        body = body.child(card);
        if task.sources.len() > 1 {
            let mut sources = div().flex_none().flex().flex_col().rounded(px(10.0)).bg(ui::card_fill());
            for (ix, source) in task.sources.iter().enumerate() {
                let label = source.label.clone().filter(|l| !l.is_empty()).unwrap_or_else(|| source.kind.clone());
                sources = sources.child(
                    div()
                        .flex()
                        .items_center()
                        .px_3()
                        .min_h(px(32.0))
                        .text_size(crate::ui::tpx(13.0))
                        .when(ix > 0, |d| d.border_t_1().border_color(ui::field_edge()))
                        .child(div().flex_1().min_w_0().truncate().child(SharedString::from(label))),
                );
            }
            body = body.child(sources);
        }
        let width = self.shown_panel_width(window);
        let handle = div()
            .id("task-panel-resize")
            .debug_selector(|| "task-panel-resize".to_string())
            .absolute()
            .top_0()
            .left(px(-4.0))
            .w(px(9.0))
            .h_full()
            .occlude()
            .cursor(gpui::CursorStyle::ResizeLeftRight)
            .on_mouse_down(
                gpui::MouseButton::Left,
                cx.listener(move |this, event: &gpui::MouseDownEvent, _, cx| {
                    this.panel_drag = Some(PanelDrag { start_x: f32::from(event.position.x), start_width: width, width });
                    cx.notify();
                }),
            );
        div()
            .id("task-panel")
            .debug_selector(|| "task-panel".to_string())
            .relative()
            .w(px(width))
            .flex_none()
            .h_full()
            .flex()
            .flex_col()
            .gap(px(14.0))
            .py_4()
            .border_l_1()
            .border_color(ui::divider())
            .child(handle)
            .child(
                div()
                    .flex_none()
                    .flex()
                    .items_center()
                    .gap_2()
                    .px_4()
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .truncate()
                            .text_size(crate::ui::tpx(12.0))
                            .text_color(rgb(p.muted))
                            .child(SharedString::from(origin.unwrap_or_default())),
                    )
                    .child(Self::pressable(
                        div()
                            .id("panel-close")
                            .flex()
                            .flex_none()
                            .items_center()
                            .justify_center()
                            .size(px(24.0))
                            .rounded_md()
                            .cursor_pointer()
                            .hover(|s| s.bg(ui::field_hover_fill()))
                            .role(gpui::Role::Button)
                            .aria_label("Close the details")
                            .tooltip(ui::tooltip("Close the details"))
                            .child(gpui::svg().path("icons/x.svg").size(px(14.0)).text_color(rgb(p.text))),
                        close,
                    )),
            )
            .child(body)
            .when(!ticked, |panel| {
                panel.child(
                    div().flex_none().px_4().child(Self::pressable(
                        div()
                            .id("panel-remove")
                            .flex()
                            .items_center()
                            .gap_2()
                            .h(px(32.0))
                            .px_2()
                            .rounded_md()
                            .cursor_pointer()
                            .role(gpui::Role::Button)
                            .aria_label("Remove from Inbox")
                            .text_size(crate::ui::tpx(13.0))
                            .child(gpui::svg().path("icons/trash.svg").size(px(14.0)).text_color(rgb(p.text)))
                            .child("Remove from Inbox"),
                        remove,
                    )),
                )
            })
            .into_any_element()
    }

    /// The width the details panel is drawn at: the drag's, or the saved one, kept inside the limits for the room there is.
    fn shown_panel_width(&self, window: &Window) -> f32 {
        let total = match ui::content_width() {
            w if w > 0.0 => w,
            _ => f32::from(window.viewport_size().width),
        };
        ironpet_shell_core::tasks::clamp_panel_width(self.panel_drag.map_or(self.panel_width, |d| d.width), total)
    }

    /// The width of the pane the list draws in: the area beside the sidebar less the details panel when it is open. The list's side
    /// padding comes from this, so the list keeps its column beside the panel.
    fn list_pane_width(&self, window: &Window) -> f32 {
        let total = match ui::content_width() {
            w if w > 0.0 => w,
            _ => f32::from(window.viewport_size().width),
        };
        if self.panel.is_some() {
            total - self.shown_panel_width(window)
        } else {
            total
        }
    }

    /// The pointer moved during a drag of the panel's edge: the panel grows as the pointer goes left.
    fn drag_panel(&mut self, x: f32, window: &Window, cx: &mut Context<Self>) {
        let total = match ui::content_width() {
            w if w > 0.0 => w,
            _ => f32::from(window.viewport_size().width),
        };
        if let Some(drag) = self.panel_drag.as_mut() {
            drag.width = ironpet_shell_core::tasks::clamp_panel_width(drag.start_width - (x - drag.start_x), total);
            cx.notify();
        }
    }

    /// The pointer let go: the width is kept in this computer's settings.
    fn end_panel_drag(&mut self, cx: &mut Context<Self>) {
        if let Some(drag) = self.panel_drag.take() {
            self.panel_width = drag.width;
            self.state.read(cx).set_inbox_panel_width(drag.width);
            cx.notify();
        }
    }

    fn menu_panel(&self, menu: Menu, labels: Vec<String>, cx: &mut Context<Self>) -> gpui::Div {
        let p = ui::palette();
        let mut panel = div()
            .debug_selector(|| "inbox-menu".to_string())
            .flex()
            .flex_col()
            .gap_1()
            .p_1()
            .w(px(200.0))
            .rounded_md()
            .bg(ui::popover_bg())
            .border_1()
            .border_color(ui::popover_edge())
            .shadow_md();
        match menu {
            Menu::Group => {
                for (ix, group) in GroupBy::ALL.into_iter().enumerate() {
                    let colour = if group == self.filter.group_by { p.accent } else { p.text };
                    panel = panel.child(Self::pressable(
                        ui::button(("group", ix), group.label(), colour),
                        Self::act(cx, move |this, _, cx| {
                            this.filter.group_by = group;
                            this.state.read(cx).set_inbox_grouping(group);
                            this.menu = None;
                            cx.notify();
                        }),
                    ));
                }
            }
            Menu::Labels => {
                let all = self.filter.label.is_none();
                panel = panel.child(Self::pressable(
                    ui::button("label-all", "All labels", if all { p.accent } else { p.text }),
                    Self::act(cx, |this, _, cx| {
                        this.filter.label = None;
                        this.menu = None;
                        cx.notify();
                    }),
                ));
                for (ix, label) in labels.into_iter().enumerate() {
                    let chosen = self.filter.label.as_deref() == Some(label.as_str());
                    let pick = label.clone();
                    panel = panel.child(Self::pressable(
                        ui::button(("label", ix), label, if chosen { p.accent } else { p.text }),
                        Self::act(cx, move |this, _, cx| {
                            this.filter.label = Some(pick.clone());
                            this.menu = None;
                            cx.notify();
                        }),
                    ));
                }
            }
        }
        panel
    }
}

impl Focusable for TasksView {
    fn focus_handle(&self, _cx: &gpui::App) -> FocusHandle {
        self.focus.clone()
    }
}

/// Opens a web address in the person's browser, or a mailto address in the mail app. Any other address does nothing.
pub(crate) fn open_in_browser(url: &str) {
    if !ironpet_shell_core::transcript::link_is_openable(url) {
        return;
    }
    #[cfg(target_os = "macos")]
    let _ = std::process::Command::new("open").arg(url).spawn();
    #[cfg(windows)]
    // Not `cmd /C start`: cmd would read `&` and `%VAR%` in a host-supplied address as commands.
    let _ = std::process::Command::new("rundll32")
        .args(["url.dll,FileProtocolHandler", url])
        .spawn();
    #[cfg(not(any(target_os = "macos", windows)))]
    let _ = std::process::Command::new("xdg-open").arg(url).spawn();
}

/// Opens `path` with the system's default program, or shows it in the file manager. Only for a path on this computer.
pub(crate) fn open_local_path(path: &str, reveal: bool) {
    let path = if let Some(rest) = path.strip_prefix("~/") {
        std::env::var_os("HOME").map(|h| std::path::Path::new(&h).join(rest)).unwrap_or_else(|| path.into())
    } else {
        path.into()
    };
    #[cfg(target_os = "macos")]
    {
        let mut command = std::process::Command::new("open");
        if reveal {
            command.arg("-R");
        }
        let _ = command.arg(&path).spawn();
    }
    #[cfg(windows)]
    {
        let mut command = std::process::Command::new("explorer");
        if reveal {
            command.arg(format!("/select,{}", path.display()));
        } else {
            command.arg(&path);
        }
        let _ = command.spawn();
    }
    #[cfg(not(any(target_os = "macos", windows)))]
    {
        let target = if reveal { path.parent().unwrap_or(&path).to_path_buf() } else { path };
        let _ = std::process::Command::new("xdg-open").arg(target).spawn();
    }
}

impl Render for TasksView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        if std::mem::take(&mut self.refocus_add) {
            window.focus(&self.add_line, cx);
        }
        let p = ui::palette();
        let now = self.now();
        self.filter.search = self.search.read(cx).text().to_string();
        let (all, loaded, status, open, needs, resolved, on_server): (
            Vec<Task>,
            bool,
            SharedString,
            usize,
            Option<Vec<NeedsYouEntry>>,
            Option<Vec<ResolvedItem>>,
            bool,
        ) = {
            let state = self.state.read(cx);
            let model = &state.tasks;
            (
                model.shown(),
                model.loaded(),
                state.connection_notice().or_else(|| model.error().map(str::to_string)).unwrap_or_default().into(),
                model.open_count(),
                model.needs_you().map(<[NeedsYouEntry]>::to_vec),
                model.resolved_today().map(|rows| rows.into_iter().cloned().collect()),
                model.on_server_computer(),
            )
        };
        let ticked: Vec<bool> = all.iter().map(|t| self.state.read(cx).tasks.is_ticked(&t.id)).collect();
        let is_ticked = |id: &str| all.iter().zip(&ticked).any(|(t, done)| *done && t.id == id);
        for task in &all {
            if !self.row_focus.contains_key(&task.id) {
                let handle = cx.focus_handle();
                self.row_focus.insert(task.id.clone(), handle);
            }
        }
        // An item that is gone, for example done on another device, closes its panel.
        if self.panel.as_ref().is_some_and(|panel| open_item_is_gone(Some(&panel.id), loaded, all.iter().map(|t| t.id.as_str()))) {
            self.panel = None;
        }
        let groups = inbox::groups(&all, &self.filter, now, local_offset());
        let labels = inbox::all_labels(&all);
        let empty = if !loaded {
            "Loading tasks"
        } else if all.is_empty() {
            "No tasks"
        } else {
            "No task matches"
        };
        let group_label = self.filter.group_by.label();
        let label_text = self.filter.label.clone().unwrap_or_else(|| "Labels".into());
        let menu = self.menu;
        // A preview asks for a scroll position. The list can scroll only after it has been laid out once, so it waits for a frame.
        if let Some(y) = self.scroll_to {
            if self.list_scroll.max_offset().y > px(0.0) {
                self.list_scroll.set_offset(gpui::point(px(0.0), -px(y)));
                self.scroll_to = None;
            } else {
                cx.notify();
            }
        }

        let mut list = div()
            .id("task-list")
            .debug_selector(|| "task-list".to_string())
            .track_scroll(&self.list_scroll)
            .flex_1()
            .min_h_0()
            .overflow_y_scroll()
            .px(ui::gutter_in(self.list_pane_width(window), 768.0, 12.0))
            // The title bar floats over the list, so the first row starts below it and scrolls up under it.
            .pt(ui::under_header(12.0))
            .pb_4()
            .flex()
            .flex_col()
            .gap_2()
            .child(self.add_area(cx));
        if let Some(rows) = &needs {
            list = list.child(Self::heading("Needs you", rows.len(), Some("icons/alerts.svg"), p.muted));
            for (ix, entry) in rows.iter().enumerate() {
                list = list.child(self.needs_row(ix, entry, on_server, cx));
            }
        }
        if groups.is_empty() {
            list = list.child(div().text_sm().text_color(rgb(p.muted)).child(empty));
        }
        let mut ix = 0;
        for group in &groups {
            if !group.title.is_empty() {
                let icon = match group.title.as_str() {
                    "Overdue" => Some("icons/exclamation-triangle.svg"),
                    "Today" | "Tomorrow" | "This week" | "Later" => Some("icons/calendar.svg"),
                    "No due date" => Some("icons/tray.svg"),
                    "You" => Some("icons/person.svg"),
                    "Watcher" => Some("icons/eye.svg"),
                    "Chat" => Some("icons/bubble.svg"),
                    "Email" => Some("icons/envelope-open.svg"),
                    "Screen capture" => Some("icons/screen.svg"),
                    "Meeting" => Some("icons/transcripts.svg"),
                    _ => None,
                };
                let colour = if group.title == "Overdue" { p.warn } else { p.muted };
                let open_here = group.tasks.iter().filter(|t| !is_ticked(&t.id)).count();
                list = list.child(Self::heading(&group.title, open_here, icon, colour));
            }
            for task in &group.tasks {
                let done = is_ticked(&task.id);
                list = list.child(self.row(ix, task, done, now, window, cx));
                ix += 1;
            }
        }
        if let Some(rows) = resolved.as_ref().filter(|rows| !rows.is_empty()) {
            let open_now = self.resolved_open;
            let toggle = Self::act(cx, |this, _, cx| {
                this.resolved_open = !this.resolved_open;
                cx.notify();
            });
            let heading = div()
                .id("resolved-heading")
                .flex_none()
                .flex()
                .items_center()
                .gap_1p5()
                .pt_2()
                .px_1()
                .cursor_pointer()
                .role(gpui::Role::Button)
                .aria_label("Resolved today")
                .aria_expanded(open_now)
                .child(
                    gpui::svg()
                        .path(if open_now { "icons/chevron-down.svg" } else { "icons/chevron-right.svg" })
                        .size(px(12.0))
                        .text_color(rgb(p.muted)),
                )
                .child(Self::heading("Resolved today", rows.len(), None, p.muted).pt_0().px_0());
            list = list.child(Self::pressable(heading, toggle));
            if open_now {
                for (rix, item) in rows.iter().enumerate() {
                    list = list.child(self.resolved_row(rix, item));
                }
            }
        }

        let panel_task = self.panel.as_ref().and_then(|panel| all.iter().find(|t| t.id == panel.id)).cloned();
        let panel_ticked = panel_task.as_ref().is_some_and(|t| is_ticked(&t.id));
        let details = panel_task.as_ref().map(|task| self.details(task, panel_ticked, now, window, cx));

        let close_menu = Self::act(cx, |this, _, cx| {
            this.menu = None;
            cx.notify();
        });
        let group_panel = (menu == Some(Menu::Group)).then(|| self.menu_panel(Menu::Group, Vec::new(), cx).into_any_element());
        let labels_panel = (menu == Some(Menu::Labels)).then(|| self.menu_panel(Menu::Labels, labels.clone(), cx).into_any_element());
        let search_squeezed = details.is_some() && {
            let total = match ui::content_width() {
                w if w > 0.0 => w,
                _ => f32::from(window.viewport_size().width),
            };
            total - self.shown_panel_width(window) < 430.0
        };
        let header = ui::view_header("Inbox")
            .child(div().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child(format!("{open} open")))
            .child(
                ui::dropdown(
                    "group-overlay",
                    Self::pressable(
                        Self::menu_button("group-menu", "icons/calendar.svg", group_label).role(gpui::Role::Button).aria_label("Group the Inbox"),
                        Self::act(cx, move |this, _, cx| {
                            this.menu = (menu != Some(Menu::Group)).then_some(Menu::Group);
                            cx.notify();
                        }),
                    ),
                    ui::Edge::Left,
                    group_panel,
                    {
                        let close = close_menu.clone();
                        move |window, app| close(window, app)
                    },
                )
                .flex_none(),
            )
            .child(div().flex_1())
            .child(
                ui::dropdown(
                    "labels-overlay",
                    Self::pressable(
                        Self::menu_button("labels-menu", "icons/tag.svg", if details.is_some() { SharedString::default() } else { label_text.clone().into() })
                            .role(gpui::Role::Button)
                            .aria_label("Filter by label"),
                        Self::act(cx, move |this, _, cx| {
                            this.menu = (menu != Some(Menu::Labels)).then_some(Menu::Labels);
                            cx.notify();
                        }),
                    ),
                    ui::Edge::Left,
                    labels_panel,
                    move |window, app| close_menu(window, app),
                )
                .flex_none(),
            )
            // With the panel open the list can be too narrow for the search box. It leaves the bar then, so no sliver of it shows.
            .children((!search_squeezed).then(|| {
                ui::search_box(self.search.clone())
                    .debug_selector(|| "inbox-search".to_string())
                    .when(details.is_some(), |b| b.w(px(92.0)).min_w(px(88.0)))
            }));

        div()
            .id("tasks")
            .debug_selector(|| "inbox".to_string())
            .track_focus(&self.focus)
            .size_full()
            .relative()
            .flex()
            .text_color(rgb(p.text))
            .on_key_down(cx.listener(|this, event: &gpui::KeyDownEvent, window, cx| {
                // Tab and Shift-Tab walk the controls of the list and the panel. Escape closes the Add form from any control on the page.
                match (event.keystroke.key.as_str(), event.keystroke.modifiers.shift) {
                    ("tab", false) => window.focus_next(cx),
                    ("tab", true) => window.focus_prev(cx),
                    ("escape", _) if this.close_top_overlay(cx) => {}
                    ("escape", _) if this.adding => this.cancel_add(cx),
                    _ => return,
                }
                cx.stop_propagation();
            }))
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .h_full()
                    .relative()
                    .flex()
                    .flex_col()
                    .gap_2()
                    .child(list)
                    .children(ui::status_line(status))
                    .child(ui::pinned(header)),
            )
            .children(details)
            .when(self.panel_drag.is_some(), |root| {
                // While the edge is dragged, a layer over the window takes the pointer, so it may leave the edge.
                root.child(
                    div()
                        .id("task-panel-drag")
                        .absolute()
                        .top_0()
                        .left_0()
                        .size_full()
                        .occlude()
                        .cursor(gpui::CursorStyle::ResizeLeftRight)
                        .on_mouse_move(cx.listener(|this, event: &gpui::MouseMoveEvent, window, cx| this.drag_panel(f32::from(event.position.x), window, cx)))
                        .on_mouse_up(gpui::MouseButton::Left, cx.listener(|this, _: &gpui::MouseUpEvent, _, cx| this.end_panel_drag(cx)))
                        .on_mouse_up_out(gpui::MouseButton::Left, cx.listener(|this, _: &gpui::MouseUpEvent, _, cx| this.end_panel_drag(cx))),
                )
            })
    }
}

/// Whether the open item has left the list, for example because it was done on another device. Until the list has loaded nothing is
/// gone.
fn open_item_is_gone<'a>(opened: Option<&str>, loaded: bool, mut ids: impl Iterator<Item = &'a str>) -> bool {
    loaded && opened.is_some_and(|open| !ids.any(|id| id == open))
}

/// The local zone in seconds east of UTC, for the Inbox's day buckets.
fn local_offset() -> i32 {
    use chrono::Offset;
    chrono::Local::now().offset().fix().local_minus_utc()
}

#[cfg(test)]
mod gone_tests {
    use super::{effective_labels, open_item_is_gone};

    #[test]
    fn labels_just_sent_stay_until_the_list_shows_them_even_when_an_older_list_arrives() {
        let l = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        let sent = (std::time::Instant::now(), l(&["a", "b"]));
        assert_eq!(effective_labels(Some(&sent), &l(&["a"])), l(&["a", "b"]), "a list for the first click arrived: b stays");
        assert_eq!(effective_labels(Some(&sent), &l(&["a", "b"])), l(&["a", "b"]));
        assert_eq!(effective_labels(None, &l(&["a"])), l(&["a"]));
        let old = (std::time::Instant::now() - std::time::Duration::from_secs(6), l(&["a", "b"]));
        assert_eq!(effective_labels(Some(&old), &l(&["a"])), l(&["a"]), "a refused edit stops showing after a few seconds");
    }

    #[test]
    fn an_open_item_that_left_the_list_closes_its_page() {
        let ids = ["a", "b"];
        assert!(!open_item_is_gone(Some("a"), true, ids.into_iter()), "still listed");
        assert!(open_item_is_gone(Some("c"), true, ids.into_iter()), "done on another device");
        assert!(!open_item_is_gone(Some("c"), false, ids.into_iter()), "the list has not loaded yet");
        assert!(!open_item_is_gone(None, true, ids.into_iter()), "no page is open");
        assert!(open_item_is_gone(Some("a"), true, std::iter::empty()), "the list is empty now");
    }
}

#[cfg(test)]
mod view_tests {
    use std::sync::mpsc::{channel, Receiver};

    use gpui::TestAppContext;
    use ironpet_shell_core::inbox::GroupBy;
    use ironpet_shell_core::models::Task;
    use ironpet_shell_core::tasks::{DueChoice, NewTask, TaskCommand, TasksOutcome};

    use super::*;
    use crate::backend::{Command, Update};

    /// A view over two open items, a clock at Sunday 2026-12-13 noon UTC, and the commands the view sends.
    fn view(cx: &mut TestAppContext) -> (Entity<TasksView>, Entity<AppState>, Receiver<Command>, &mut gpui::VisualTestContext) {
        let (tx, rx) = channel();
        let state = cx.new(|_| AppState::new(tx));
        let tasks: Vec<Task> = vec![
            serde_json::from_str(r#"{"id":"t1","title":"Reply to Sam","due":"2026-12-13","created":"2026-12-13T11:00:00Z","sources":[{"kind":"email","url":"https://example.com/m/1"}]}"#).unwrap(),
            serde_json::from_str(r#"{"id":"t2","title":"Call the bank","created":"2026-12-13T10:00:00Z"}"#).unwrap(),
        ];
        state.update(cx, |state, cx| state.apply(Update::Tasks(TasksOutcome::loaded(tasks)), cx));
        let (view, vcx) = cx.add_window_view(|window, cx| {
            let mut view = TasksView::new(state.clone(), window, cx);
            view.now = inbox::epoch("2026-12-13T12:00:00Z");
            view
        });
        (view, state, rx, vcx)
    }

    fn sent(rx: &Receiver<Command>) -> Vec<TaskCommand> {
        rx.try_iter().filter_map(|c| if let Command::Tasks(t) = c { Some(t) } else { None }).filter(|t| *t != TaskCommand::Refresh).collect()
    }

    /// The list runs under the title bar and down to the window's bottom edge, and the bar spans the window while the list keeps
    /// its column.
    #[gpui::test]
    fn the_inbox_list_runs_under_the_title_bar_to_the_bottom_edge(cx: &mut TestAppContext) {
        let (_view, _state, _rx, vcx) = view(cx);
        crate::ui::set_content_width(1400.0);
        vcx.simulate_resize(gpui::size(px(1400.0), px(700.0)));
        vcx.run_until_parked();
        let bar = vcx.debug_bounds("title-bar").expect("the title bar is drawn");
        let list = vcx.debug_bounds("task-list").expect("the list is drawn");
        assert_eq!(bar.size.width, px(1400.0), "the bar spans the window");
        assert_eq!(list.top(), bar.top(), "the list scrolls under the bar");
        assert_eq!(list.bottom(), px(700.0), "the list reaches the window's bottom edge");
        crate::ui::set_content_width(0.0);
    }

    /// With the details panel open on a 1,400 px window the list keeps its column: its width follows the list pane, not the window.
    #[gpui::test]
    fn the_inbox_list_keeps_its_width_beside_the_details_panel(cx: &mut TestAppContext) {
        let (view, _state, _rx, vcx) = view(cx);
        crate::ui::set_content_width(1400.0);
        vcx.simulate_resize(gpui::size(px(1400.0), px(700.0)));
        view.update(vcx, |view, cx| {
            view.panel_width = 500.0;
            view.open_details("t1", cx);
        });
        vcx.run_until_parked();
        let (list, panel) = (vcx.debug_bounds("task-list").unwrap(), vcx.debug_bounds("task-panel").unwrap());
        let pane = f32::from(panel.left());
        assert_eq!(pane, 900.0, "the pane is the window less the 500 px panel");
        // The scroll area is the pane wide; its padding leaves the 768 px column. The first row shows the width.
        let row = vcx.debug_bounds("task-row-0").expect("a row is drawn");
        assert!(f32::from(row.size.width) >= (pane - 32.0).min(768.0), "the list is {:?} wide in a {pane} px pane", row.size.width);
        assert_eq!(list.size.width, px(pane));
        // The old rule took the padding from the window and left about 200 px.
        assert_eq!(ui::gutter_in(pane, 768.0, 12.0), px(66.0));
        crate::ui::set_content_width(0.0);
    }

    #[gpui::test]
    fn the_date_button_changes_the_due_day_without_opening_the_details(cx: &mut TestAppContext) {
        let (view, _state, rx, vcx) = view(cx);
        view.update(vcx, |view, cx| {
            view.due_row = Some("t1".into());
            view.change_due("t1", Some(DueChoice::Tomorrow), cx);
            assert!(view.panel.is_none(), "no panel opened");
            assert!(view.due_row.is_none(), "the date menu closed");
        });
        assert_eq!(sent(&rx), [TaskCommand::SetDue("t1".into(), Some("2026-12-14".into()))]);
        view.update(vcx, |view, cx| view.change_due("t2", None, cx));
        assert_eq!(sent(&rx), [TaskCommand::SetDue("t2".into(), None)]);
    }

    #[gpui::test]
    fn an_untouched_panel_saves_nothing(cx: &mut TestAppContext) {
        let (view, _state, rx, vcx) = view(cx);
        view.update(vcx, |view, cx| {
            view.open_details("t2", cx);
            view.close_details(cx);
        });
        assert!(sent(&rx).is_empty());
    }

    #[gpui::test]
    fn the_details_panel_opens_beside_the_list_and_a_due_change_in_it_sends_the_edit(cx: &mut TestAppContext) {
        let (view, _state, rx, vcx) = view(cx);
        view.update(vcx, |view, cx| {
            view.open_details("t1", cx);
            assert_eq!(view.panel.as_ref().map(|p| p.id.as_str()), Some("t1"));
            view.change_due("t1", Some(DueChoice::Tomorrow), cx);
            assert!(view.panel.is_some(), "the list and the panel stay");
        });
        assert_eq!(sent(&rx), [TaskCommand::SetDue("t1".into(), Some("2026-12-14".into()))]);
    }

    #[gpui::test]
    fn an_edited_title_and_description_are_saved_through_the_edit_route(cx: &mut TestAppContext) {
        let (view, _state, rx, vcx) = view(cx);
        view.update(vcx, |view, cx| {
            view.open_details("t2", cx);
            let panel = view.panel.as_ref().unwrap();
            panel.title.update(cx, |input, cx| input.set_text("Call the bank today", cx));
            panel.notes.update(cx, |input, cx| input.set_text("About the card", cx));
            view.flush_panel(cx);
        });
        let edits = sent(&rx);
        assert_eq!(edits.len(), 1);
        let TaskCommand::Edit(id, edit) = &edits[0] else { panic!("{edits:?}") };
        assert_eq!((id.as_str(), edit.title.as_str(), edit.notes.as_str()), ("t2", "Call the bank today", "About the card"));
    }

    /// The view with two items that have labels: t1 has "work" and "finance", t2 has "home".
    fn labelled_view(cx: &mut TestAppContext) -> (Entity<TasksView>, Receiver<Command>, &mut gpui::VisualTestContext) {
        let (view, state, rx, vcx) = view(cx);
        let tasks: Vec<Task> = vec![
            serde_json::from_str(r#"{"id":"t1","title":"Reply to Sam","labels":["work","finance"],"created":"2026-12-13T11:00:00Z"}"#).unwrap(),
            serde_json::from_str(r#"{"id":"t2","title":"Call the bank","labels":["home"],"created":"2026-12-13T10:00:00Z"}"#).unwrap(),
        ];
        state.update(vcx, |state, cx| state.apply(Update::Tasks(TasksOutcome::loaded(tasks)), cx));
        crate::ui::set_content_width(1000.0);
        vcx.simulate_resize(gpui::size(px(1000.0), px(700.0)));
        view.update(vcx, |view, cx| view.open_details("t1", cx));
        vcx.run_until_parked();
        (view, rx, vcx)
    }

    fn edited_labels(rx: &Receiver<Command>) -> Vec<Vec<String>> {
        sent(rx).into_iter().filter_map(|c| if let TaskCommand::Edit(_, edit) = c { Some(edit.labels) } else { None }).collect()
    }

    #[gpui::test]
    fn the_labels_row_shows_chips_and_an_add_link_that_opens_a_floating_picker_with_check_marks(cx: &mut TestAppContext) {
        let (view, _rx, vcx) = labelled_view(cx);
        assert!(vcx.debug_bounds("panel-label-0").is_some() && vcx.debug_bounds("panel-label-1").is_some(), "both labels are chips");
        assert!(vcx.debug_bounds("panel-label-2").is_none());
        let (add, due, panel) = (vcx.debug_bounds("panel-add-label").expect("the Add link"), vcx.debug_bounds("panel-due").unwrap(), vcx.debug_bounds("task-panel").unwrap());
        click(vcx, "panel-add-label");
        let menu = vcx.debug_bounds("panel-labels-menu").expect("the picker opens");
        assert!(menu.top() >= add.bottom(), "it hangs below the row: {menu:?} under {add:?}");
        assert_eq!(vcx.debug_bounds("panel-due"), Some(due), "it floats: nothing in the panel moved");
        assert_eq!(vcx.debug_bounds("task-panel"), Some(panel));
        // Every label of the inbox is listed, sorted: finance, home, work. The item has finance and work.
        for name in ["panel-labels-option-0", "panel-labels-option-1", "panel-labels-option-2"] {
            assert!(vcx.debug_bounds(name).is_some(), "{name}");
        }
        assert!(vcx.debug_bounds("panel-labels-option-3").is_none());
        let on = view.read_with(vcx, |view, cx| view.panel_labels(cx));
        assert_eq!(on, ["work", "finance"]);
        crate::ui::set_content_width(0.0);
    }

    #[gpui::test]
    fn clicking_labels_toggles_them_at_once_and_two_quick_clicks_both_stick(cx: &mut TestAppContext) {
        let (view, rx, vcx) = labelled_view(cx);
        click(vcx, "panel-add-label");
        click(vcx, "panel-labels-option-0"); // finance: off
        assert_eq!(view.read_with(vcx, |view, cx| view.panel_labels(cx)), ["work"], "the chips changed before the server answered");
        click(vcx, "panel-labels-option-1"); // home: on, with no list in between
        assert_eq!(view.read_with(vcx, |view, cx| view.panel_labels(cx)), ["work", "home"]);
        assert_eq!(edited_labels(&rx), [vec!["work".to_string()], vec!["work".to_string(), "home".to_string()]]);
        assert!(vcx.debug_bounds("panel-label-1").is_some(), "the chips redrew");
        crate::ui::set_content_width(0.0);
    }

    #[gpui::test]
    fn typing_filters_the_picker_and_create_adds_a_new_label(cx: &mut TestAppContext) {
        let (view, rx, vcx) = labelled_view(cx);
        click(vcx, "panel-add-label");
        view.update(vcx, |view, cx| view.panel.as_ref().unwrap().label.update(cx, |input, cx| input.set_text("hom", cx)));
        vcx.run_until_parked();
        assert!(vcx.debug_bounds("panel-labels-option-0").is_some() && vcx.debug_bounds("panel-labels-option-1").is_none(), "only home matches");
        assert!(vcx.debug_bounds("panel-labels-create").is_some(), "hom is not a label yet");
        view.update(vcx, |view, cx| view.panel.as_ref().unwrap().label.update(cx, |input, cx| input.set_text("errands", cx)));
        vcx.run_until_parked();
        assert!(vcx.debug_bounds("panel-labels-option-0").is_none(), "nothing matches");
        click(vcx, "panel-labels-create");
        assert_eq!(edited_labels(&rx), [vec!["work".to_string(), "finance".to_string(), "errands".to_string()]]);
        assert_eq!(view.read_with(vcx, |view, cx| view.panel_labels(cx)), ["work", "finance", "errands"]);
        crate::ui::set_content_width(0.0);
    }

    #[gpui::test]
    fn escape_and_a_click_outside_close_the_label_picker_and_escape_keeps_the_panel(cx: &mut TestAppContext) {
        let (view, _rx, vcx) = labelled_view(cx);
        click(vcx, "panel-add-label");
        assert!(vcx.debug_bounds("panel-labels-menu").is_some());
        vcx.simulate_keystrokes("escape");
        assert!(vcx.debug_bounds("panel-labels-menu").is_none(), "Esc closed the picker");
        assert!(view.read_with(vcx, |view, _| view.panel.is_some()), "and left the panel open");
        click(vcx, "panel-add-label");
        assert!(vcx.debug_bounds("panel-labels-menu").is_some());
        vcx.simulate_click(gpui::point(px(100.0), px(600.0)), gpui::Modifiers::none());
        vcx.run_until_parked();
        assert!(vcx.debug_bounds("panel-labels-menu").is_none(), "a click outside closed the picker");
        crate::ui::set_content_width(0.0);
    }

    #[gpui::test]
    fn add_task_sends_the_title_notes_due_day_and_labels_and_a_blank_title_sends_nothing(cx: &mut TestAppContext) {
        let (view, _state, rx, vcx) = view(cx);
        view.update(vcx, |view, cx| {
            view.adding = true;
            view.submit_add(cx);
            assert!(view.adding, "a blank title keeps the form open");
            view.add_title.update(cx, |input, cx| input.set_text("Book a room", cx));
            view.add_notes.update(cx, |input, cx| input.set_text("for the team day", cx));
            view.pick_add_due(DueChoice::Tomorrow, cx);
            view.form.add_labels("team");
            view.submit_add(cx);
            assert!(!view.adding);
        });
        assert_eq!(
            sent(&rx),
            [TaskCommand::Add(NewTask {
                title: "Book a room".into(),
                notes: "for the team day".into(),
                due: Some("2026-12-14".into()),
                labels: vec!["team".into()],
            })]
        );
    }

    #[gpui::test]
    fn cancel_sends_nothing_and_clears_the_form(cx: &mut TestAppContext) {
        let (view, _state, rx, vcx) = view(cx);
        view.update(vcx, |view, cx| {
            view.adding = true;
            view.add_title.update(cx, |input, cx| input.set_text("Book a room", cx));
            view.pick_add_due(DueChoice::Today, cx);
            view.cancel_add(cx);
            assert!(!view.adding);
            assert_eq!(view.add_title.read(cx).text(), "");
            assert_eq!(view.form.due, None);
        });
        assert!(sent(&rx).is_empty());
    }

    #[gpui::test]
    fn ticking_sends_accept_at_once_and_reopen_only_for_a_ticked_item(cx: &mut TestAppContext) {
        let (view, state, rx, vcx) = view(cx);
        view.update(vcx, |view, cx| view.reopen("t1", cx));
        assert!(sent(&rx).is_empty(), "an open item has nothing to reopen");
        view.update(vcx, |view, cx| view.tick("t1", cx));
        assert_eq!(sent(&rx), [TaskCommand::Complete("t1".into())]);
        state.read_with(vcx, |state, _| {
            assert_eq!(state.open_tasks(), 1);
            assert!(state.tasks.is_ticked("t1"));
        });
        view.update(vcx, |view, cx| view.reopen("t1", cx));
        assert_eq!(sent(&rx), [TaskCommand::Reopen("t1".into())]);
    }

    /// A button inside a row acts alone: the click does not also open the row's details.
    #[gpui::test]
    fn the_remove_and_tick_buttons_of_a_row_do_not_open_its_details(cx: &mut TestAppContext) {
        let (view, _state, rx, vcx) = view(cx);
        vcx.simulate_resize(gpui::size(px(900.0), px(700.0)));
        // The remove button shows while the pointer is over the row.
        view.update(vcx, |view, cx| {
            view.hover = Some("t1".into());
            cx.notify();
        });
        vcx.run_until_parked();
        click(vcx, "inbox-remove-0");
        assert!(view.update(vcx, |view, _| view.panel.is_none()), "Remove did not open the details");
        assert!(matches!(sent(&rx).as_slice(), [TaskCommand::Delete(_)]), "Remove deleted the item");
        click(vcx, "inbox-check-t2");
        assert!(view.update(vcx, |view, _| view.panel.is_none()), "the tick did not open the details");
        assert!(matches!(sent(&rx).as_slice(), [TaskCommand::Complete(_)]), "the tick completed the item");
    }

    #[gpui::test]
    fn remove_sends_the_reject_route_and_closes_its_panel(cx: &mut TestAppContext) {
        let (view, _state, rx, vcx) = view(cx);
        view.update(vcx, |view, cx| {
            view.open_details("t2", cx);
            view.remove("t2", cx);
            assert!(view.panel.is_none());
        });
        assert_eq!(sent(&rx), [TaskCommand::Delete("t2".into())]);
    }

    /// Focuses the view's root, so a key press reaches its handlers, and opens the Add a task form.
    fn open_form(view: &Entity<TasksView>, vcx: &mut gpui::VisualTestContext, width: f32, height: f32) {
        crate::ui::set_content_width(width);
        vcx.simulate_resize(gpui::size(px(width), px(height)));
        view.update_in(vcx, |view, window, cx| {
            view.adding = true;
            window.focus(&view.focus, cx);
        });
        vcx.run_until_parked();
    }

    fn click(vcx: &mut gpui::VisualTestContext, selector: &'static str) {
        let bounds = vcx.debug_bounds(selector).unwrap_or_else(|| panic!("{selector} is drawn"));
        vcx.simulate_click(bounds.center(), gpui::Modifiers::none());
        vcx.run_until_parked();
    }

    #[gpui::test]
    fn the_labels_menu_floats_under_its_button_and_the_form_and_list_keep_their_bounds(cx: &mut TestAppContext) {
        let (view, _state, _rx, vcx) = view(cx);
        open_form(&view, vcx, 1000.0, 700.0);
        let (form, list) = (vcx.debug_bounds("add-form").unwrap(), vcx.debug_bounds("task-list").unwrap());
        click(vcx, "labels-menu");
        let (button, menu) = (vcx.debug_bounds("labels-menu").unwrap(), vcx.debug_bounds("inbox-menu").expect("the menu is drawn"));
        assert!(menu.top() >= button.bottom(), "the menu hangs below the button: {menu:?} under {button:?}");
        assert_eq!(menu.left(), button.left(), "the menu lines up with the button's left edge");
        assert_eq!(vcx.debug_bounds("add-form"), Some(form), "the form did not move");
        assert_eq!(vcx.debug_bounds("task-list"), Some(list), "the list did not move");
        crate::ui::set_content_width(0.0);
    }

    #[gpui::test]
    fn escape_and_a_click_outside_close_the_labels_menu_and_escape_does_not_cancel_the_form(cx: &mut TestAppContext) {
        let (view, _state, _rx, vcx) = view(cx);
        open_form(&view, vcx, 1000.0, 700.0);
        click(vcx, "labels-menu");
        assert!(vcx.debug_bounds("inbox-menu").is_some());
        vcx.simulate_keystrokes("escape");
        assert!(vcx.debug_bounds("inbox-menu").is_none(), "Esc closed the menu");
        assert!(view.read_with(vcx, |view, _| view.adding), "and only the menu: the form stays open");
        click(vcx, "labels-menu");
        assert!(vcx.debug_bounds("inbox-menu").is_some());
        vcx.simulate_click(gpui::point(px(500.0), px(600.0)), gpui::Modifiers::none());
        vcx.run_until_parked();
        assert!(vcx.debug_bounds("inbox-menu").is_none(), "a click outside closed the menu");
        // The button closes the menu it opened, and does not open it again.
        click(vcx, "labels-menu");
        click(vcx, "labels-menu");
        assert!(vcx.debug_bounds("inbox-menu").is_none(), "a second press on the button closes the menu");
        vcx.simulate_keystrokes("escape");
        assert!(!view.read_with(vcx, |view, _| view.adding), "with no overlay open, Esc cancels the form");
        crate::ui::set_content_width(0.0);
    }

    #[gpui::test]
    fn an_overlay_stays_inside_a_small_window(cx: &mut TestAppContext) {
        let (view, _state, _rx, vcx) = view(cx);
        open_form(&view, vcx, 640.0, 330.0);
        let window = gpui::Bounds::new(gpui::point(px(0.0), px(0.0)), gpui::size(px(640.0), px(330.0)));
        click(vcx, "labels-menu");
        let menu = vcx.debug_bounds("inbox-menu").expect("the menu is drawn");
        assert!(window.contains(&menu.origin) && window.contains(&menu.bottom_right()), "the menu fits the window: {menu:?}");
        vcx.simulate_keystrokes("escape");
        click(vcx, "add-pick");
        let calendar = vcx.debug_bounds("calendar").expect("the calendar is drawn");
        assert!(window.contains(&calendar.origin) && window.contains(&calendar.bottom_right()), "the calendar fits the window: {calendar:?}");
        crate::ui::set_content_width(0.0);
    }

    #[gpui::test]
    fn a_day_in_the_calendar_sets_the_form_date_and_closes_the_popup(cx: &mut TestAppContext) {
        let (view, _state, _rx, vcx) = view(cx);
        open_form(&view, vcx, 1000.0, 700.0);
        click(vcx, "add-pick");
        let (button, calendar) = (vcx.debug_bounds("add-pick").unwrap(), vcx.debug_bounds("calendar").expect("the calendar opens"));
        assert!(calendar.top() >= button.bottom(), "the calendar hangs below Pick a date");
        // The clock is 2026-12-13, so December 2026 shows, and the 24th is in it.
        click(vcx, "cal-day-2026-12-24");
        assert!(vcx.debug_bounds("calendar").is_none(), "a click on a day closes the popup");
        assert_eq!(view.read_with(vcx, |view, _| view.form.due.clone()), Some(DueChoice::Date("2026-12-24".into())));
        // Opened again, it shows that day, and No date clears it.
        click(vcx, "add-pick");
        click(vcx, "cal-clear");
        assert_eq!(view.read_with(vcx, |view, _| view.form.due.clone()), None);
        crate::ui::set_content_width(0.0);
    }

    #[gpui::test]
    fn escape_closes_the_calendar_and_leaves_the_date_alone(cx: &mut TestAppContext) {
        let (view, _state, _rx, vcx) = view(cx);
        open_form(&view, vcx, 1000.0, 700.0);
        view.update(vcx, |view, cx| view.pick_add_due(DueChoice::Tomorrow, cx));
        click(vcx, "add-pick");
        assert!(vcx.debug_bounds("calendar").is_some());
        vcx.simulate_keystrokes("escape");
        assert!(vcx.debug_bounds("calendar").is_none(), "Esc closed the calendar");
        assert_eq!(view.read_with(vcx, |view, _| view.form.due.clone()), Some(DueChoice::Tomorrow), "the date did not change");
        assert!(view.read_with(vcx, |view, _| view.adding), "the form stays open");
        crate::ui::set_content_width(0.0);
    }

    #[gpui::test]
    fn a_day_picked_in_the_details_panel_sets_the_items_due_day(cx: &mut TestAppContext) {
        let (view, _state, rx, vcx) = view(cx);
        crate::ui::set_content_width(1000.0);
        vcx.simulate_resize(gpui::size(px(1000.0), px(700.0)));
        view.update(vcx, |view, cx| view.open_details("t2", cx));
        vcx.run_until_parked();
        click(vcx, "panel-due");
        click(vcx, "due-pick");
        assert!(vcx.debug_bounds("calendar").is_some(), "Pick a date shows the calendar under the Due row");
        click(vcx, "cal-day-2026-12-20");
        assert_eq!(sent(&rx), [TaskCommand::SetDue("t2".into(), Some("2026-12-20".into()))]);
        assert!(vcx.debug_bounds("calendar").is_none());
        crate::ui::set_content_width(0.0);
    }

    #[gpui::test]
    fn the_search_box_stays_inside_the_list_column_with_the_details_panel_open(cx: &mut TestAppContext) {
        let (view, _state, _rx, vcx) = view(cx);
        // A 780 point window with the 160 point sidebar leaves 620 points for the list and the panel.
        crate::ui::set_content_width(620.0);
        vcx.simulate_resize(gpui::size(px(620.0), px(700.0)));
        view.update(vcx, |view, cx| view.open_details("t2", cx));
        vcx.run_until_parked();
        let panel = vcx.debug_bounds("task-panel").unwrap();
        if let Some(search) = vcx.debug_bounds("inbox-search") {
            assert!(search.right() <= panel.left(), "the search box ends before the panel: {search:?} and {panel:?}");
        }
        // In a wide window it stays.
        crate::ui::set_content_width(1200.0);
        vcx.simulate_resize(gpui::size(px(1200.0), px(700.0)));
        vcx.run_until_parked();
        assert!(vcx.debug_bounds("inbox-search").is_some(), "the search box shows when there is room");
        crate::ui::set_content_width(0.0);
    }

    #[gpui::test]
    fn the_details_panel_opens_340_wide_and_its_edge_resizes_it_within_the_limits_and_keeps_the_width(cx: &mut TestAppContext) {
        let (view, _state, _rx, vcx) = view(cx);
        crate::ui::set_content_width(1000.0);
        vcx.simulate_resize(gpui::size(px(1000.0), px(700.0)));
        view.update(vcx, |view, cx| view.open_details("t2", cx));
        vcx.run_until_parked();
        assert_eq!(vcx.debug_bounds("task-panel").unwrap().size.width, px(340.0), "the default width");
        view.update_in(vcx, |view, window, cx| {
            view.panel_drag = Some(PanelDrag { start_x: 660.0, start_width: 340.0, width: 340.0 });
            view.drag_panel(560.0, window, cx);
            assert_eq!(view.panel_drag.unwrap().width, 440.0, "the width follows the pointer");
            view.drag_panel(0.0, window, cx);
            assert_eq!(view.panel_drag.unwrap().width, 560.0, "and stops at 560");
            view.drag_panel(1000.0, window, cx);
            assert_eq!(view.panel_drag.unwrap().width, 260.0, "and at 260");
            view.drag_panel(300.0, window, cx);
            view.end_panel_drag(cx);
            assert_eq!(view.panel_width, 560.0);
        });
        vcx.run_until_parked();
        assert_eq!(vcx.debug_bounds("task-panel").unwrap().size.width, px(560.0));
        // Closed and opened again, the panel keeps the width.
        view.update(vcx, |view, cx| {
            view.close_details(cx);
            view.open_details("t2", cx);
        });
        vcx.run_until_parked();
        assert_eq!(vcx.debug_bounds("task-panel").unwrap().size.width, px(560.0));
        crate::ui::set_content_width(0.0);
    }

    #[gpui::test]
    fn the_screen_draws_with_a_row_hovered_a_date_menu_a_form_and_a_panel_open(cx: &mut TestAppContext) {
        let (view, _state, _rx, vcx) = view(cx);
        view.update(vcx, |view, cx| {
            view.hover = Some("t1".into());
            view.due_row = Some("t1".into());
            view.adding = true;
            view.open_details("t2", cx);
            view.filter.group_by = GroupBy::Source;
        });
        vcx.run_until_parked();
    }
}
