//! The Inbox screen: the host's items as a task list, as the Mac's Inbox is. A header with the count, the grouping menu, Labels and
//! Search. An Add a task line that opens a short form. Needs you at the top, then the groups with a checkbox on each row, and Resolved
//! today at the bottom. A row shows its date and remove buttons under the pointer or the keyboard focus, and its details open in a
//! panel beside the list.

use std::collections::HashMap;
use std::rc::Rc;

use gpui::{div, prelude::*, px, rgb, App, Context, Entity, FocusHandle, Focusable, SharedString, Window};
use ironpet_shell_core::inbox::{self, GroupBy, InboxFilter, RowAction};
use ironpet_shell_core::models::{NeedsYouEntry, ResolvedItem, Task};
use ironpet_shell_core::tasks::{is_day, AddForm, DueChoice, TaskEdit};

use crate::state::AppState;
use crate::text_input::{InputEvent, TextInput};
use crate::ui;

/// The menu that is open under the header.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Menu {
    Group,
    Labels,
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
    adding_label: bool,
}

pub struct TasksView {
    state: Entity<AppState>,
    /// The list's scroll position, and a position a preview asks for once the list has been laid out.
    list_scroll: gpui::ScrollHandle,
    scroll_to: Option<f32>,
    /// The Add a task form: its fields, and the choices it keeps.
    add_title: Entity<TextInput>,
    add_notes: Entity<TextInput>,
    add_date: Entity<TextInput>,
    add_label: Entity<TextInput>,
    adding: bool,
    /// The Add a task line's focus, and whether the form just closed and gives the focus back to it.
    add_line: FocusHandle,
    refocus_add: bool,
    form: AddForm,
    add_picks_date: bool,
    add_label_open: bool,
    search: Entity<TextInput>,
    focus: FocusHandle,
    filter: InboxFilter,
    menu: Option<Menu>,
    /// The details panel beside the list.
    panel: Option<Panel>,
    /// The row whose date menu is open, and the field it types a day in.
    due_row: Option<String>,
    due_picks_date: bool,
    due_date: Entity<TextInput>,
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
}

impl TasksView {
    pub fn new(state: Entity<AppState>, _window: &mut Window, cx: &mut Context<Self>) -> Self {
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
        state.read(cx).refresh_lists();
        let group_by = state.read(cx).inbox_grouping();
        let add_title = cx.new(|cx| TextInput::new("Add a task", cx));
        cx.subscribe(&add_title, |this, _, event: &InputEvent, cx| {
            if matches!(event, InputEvent::Submit) {
                this.submit_add(cx);
            }
        })
        .detach();
        let add_notes = cx.new(|cx| TextInput::new("Notes", cx));
        let add_date = cx.new(|cx| TextInput::new("yyyy-MM-dd", cx));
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
        for input in [&add_title, &add_notes, &add_date, &add_label] {
            cx.observe(input, |_, _, cx| cx.notify()).detach();
        }
        let due_date = cx.new(|cx| TextInput::new("yyyy-MM-dd", cx));
        cx.subscribe(&due_date, |this, input, event: &InputEvent, cx| {
            if matches!(event, InputEvent::Submit) {
                let day = input.read(cx).text().trim().to_string();
                if is_day(&day) {
                    if let Some(id) = this.due_row.clone() {
                        this.change_due(&id, Some(DueChoice::Date(day)), cx);
                    }
                }
            }
        })
        .detach();
        let search = cx.new(|cx| TextInput::new("Search", cx));
        // The list narrows as the person types, so the field's text is read when the view draws.
        cx.observe(&search, |_, _, cx| cx.notify()).detach();
        Self {
            state,
            add_title,
            add_notes,
            add_date,
            add_label,
            adding: false,
            add_line: cx.focus_handle().tab_stop(true),
            list_scroll: gpui::ScrollHandle::new(),
            scroll_to: None,
            refocus_add: false,
            form: AddForm::default(),
            add_picks_date: false,
            add_label_open: false,
            search,
            focus: cx.focus_handle(),
            filter: InboxFilter { group_by, ..Default::default() },
            menu: None,
            panel: None,
            due_row: None,
            due_picks_date: false,
            due_date,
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
        if let Some(id) = case.details {
            view.open_details(id, cx);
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
        for input in [&self.add_title, &self.add_notes, &self.add_date, &self.add_label] {
            input.update(cx, |input, cx| {
                input.take_text(cx);
            });
        }
        self.form = AddForm::default();
        self.adding = false;
        self.add_picks_date = false;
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
        if self.add_picks_date {
            let day = self.add_date.read(cx).text().trim().to_string();
            form.due = is_day(&day).then_some(DueChoice::Date(day));
        }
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
        self.add_picks_date = false;
        self.form.choose_due(choice);
        cx.notify();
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
        self.due_picks_date = false;
        if let Some(panel) = self.panel.as_mut().filter(|p| p.id == id) {
            panel.due_menu = false;
        }
        cx.notify();
    }

    // The details panel.

    fn open_details(&mut self, id: &str, cx: &mut Context<Self>) {
        self.flush_panel(cx);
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
        let label = cx.new(|cx| TextInput::new("Add a label", cx));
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
                this.add_panel_labels(&text, cx);
            }
        })
        .detach();
        self.panel = Some(Panel { id: task.id, title, notes, label, due_menu: false, adding_label: false });
        self.due_row = None;
        self.menu = None;
        cx.notify();
    }

    fn close_details(&mut self, cx: &mut Context<Self>) {
        self.flush_panel(cx);
        self.panel = None;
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
            labels: task.labels.clone(),
        };
        if edit.is_valid() && (edit.title != task.title || edit.notes != task.notes.trim()) {
            self.state.read(cx).edit_task(&task.id, edit);
        }
    }

    fn add_panel_labels(&mut self, text: &str, cx: &mut Context<Self>) {
        let Some(panel) = &self.panel else { return };
        let Some(task) = self.state.read(cx).tasks.tasks().iter().find(|t| t.id == panel.id).cloned() else { return };
        let mut edit = TaskEdit::from_task(&task);
        edit.labels.extend(TaskEdit::parse_labels(text));
        edit.labels = TaskEdit::parse_labels(&edit.labels.join(","));
        self.state.read(cx).edit_task(&task.id, edit);
        if let Some(panel) = self.panel.as_mut() {
            panel.adding_label = false;
        }
        cx.notify();
    }

    fn remove_panel_label(&mut self, label: &str, cx: &mut Context<Self>) {
        let Some(panel) = &self.panel else { return };
        let Some(task) = self.state.read(cx).tasks.tasks().iter().find(|t| t.id == panel.id).cloned() else { return };
        let mut edit = TaskEdit::from_task(&task);
        edit.labels.retain(|l| !l.eq_ignore_ascii_case(label));
        self.state.read(cx).edit_task(&task.id, edit);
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
            .on_click(move |_, window, cx| {
                cx.stop_propagation();
                press(window, cx)
            })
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
        let boxed = div()
            .id(id)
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
        let active = !ticked && (focused || self.hover.as_deref() == Some(task.id.as_str()));
        let selected = self.panel.as_ref().is_some_and(|panel| panel.id == task.id);
        let (open_id, hover_id, details_id, date_id, remove_id) = (id.clone(), id.clone(), id.clone(), id.clone(), id.clone());
        let details = Self::act(cx, move |this, _, cx| this.open_details(&details_id, cx));
        let mut row = div()
            .id(("task", ix))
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
                let date = Self::act(cx, move |this, _, cx| {
                    this.due_row = if this.due_row.as_deref() == Some(date_id.as_str()) { None } else { Some(date_id.clone()) };
                    this.due_picks_date = false;
                    cx.notify();
                });
                let remove = Self::act(cx, move |this, _, cx| this.remove(&remove_id, cx));
                row.child(Self::pressable(Self::icon_button(("date", ix), "icons/calendar.svg", RowAction::ChangeDue, &task.title), date))
                    .child(Self::pressable(Self::icon_button(("remove", ix), "icons/x.svg", RowAction::Remove, &task.title), remove))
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

    /// The choices under a row's date button or in the panel's Due row. A typed day goes through the field.
    fn due_choices(&self, id: &str, picking: bool, cx: &mut Context<Self>) -> gpui::Div {
        let mut choices = div().flex_none().flex().flex_wrap().items_center().gap_2().px_3().py_2();
        let options: [(&'static str, Option<DueChoice>); 3] =
            [("Today", Some(DueChoice::Today)), ("Tomorrow", Some(DueChoice::Tomorrow)), ("No due date", None)];
        for (ix, (label, choice)) in options.into_iter().enumerate() {
            let target = id.to_string();
            let press = Self::act(cx, move |this, _, cx| this.change_due(&target, choice.clone(), cx));
            choices = choices.child(Self::pressable(Self::small_button(("due-choice", ix), label, false), press));
        }
        let pick = Self::act(cx, |this, window, cx| {
            this.due_picks_date = true;
            window.focus(&this.due_date.read(cx).focus_handle(cx), cx);
            cx.notify();
        });
        choices = choices.child(Self::pressable(Self::small_button("due-pick", "Pick a date", picking), pick));
        if picking {
            choices = choices.child(div().w(px(120.0)).child(Self::field(&self.due_date)));
        }
        choices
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
            let chosen = due_now.as_ref() == Some(&choice) && !self.add_picks_date;
            let target = choice.clone();
            let press = Self::act(cx, move |this, _, cx| this.pick_add_due(target.clone(), cx));
            Self::pressable(Self::small_button(("add-due", ix), label, chosen), press)
        };
        let picked_date = matches!(due_now, Some(DueChoice::Date(_)));
        let pick_label = match &due_now {
            Some(DueChoice::Date(day)) if self.add_picks_date => format!("Pick a date: {day}"),
            _ => "Pick a date".to_string(),
        };
        let pick = Self::act(cx, |this, window, cx| {
            this.add_picks_date = !this.add_picks_date;
            if this.add_picks_date {
                this.form.due = None;
                window.focus(&this.add_date.read(cx).focus_handle(cx), cx);
            }
            cx.notify();
        });
        let label_toggle = Self::act(cx, |this, window, cx| {
            this.add_label_open = !this.add_label_open;
            if this.add_label_open {
                window.focus(&this.add_label.read(cx).focus_handle(cx), cx);
            }
            cx.notify();
        });
        let cancel = Self::act(cx, |this, _, cx| this.cancel_add(cx));
        let add = Self::act(cx, |this, _, cx| this.submit_add(cx));
        let used: Vec<String> = inbox::all_labels(&self.state.read(cx).tasks.shown());
        let mut chips = div()
            .flex()
            .flex_wrap()
            .items_center()
            .gap_2()
            .child(chip(0, "Today", DueChoice::Today, cx))
            .child(chip(1, "Tomorrow", DueChoice::Tomorrow, cx))
            .child(Self::pressable(Self::small_button("add-pick", pick_label, self.add_picks_date || picked_date), pick))
            .child(Self::pressable(Self::small_button("add-label", "Label", self.add_label_open || !self.form.labels.is_empty()), label_toggle));
        for (ix, label) in self.form.labels.iter().enumerate() {
            let name = label.clone();
            let press = Self::act(cx, move |this, _, cx| {
                this.form.labels.retain(|l| *l != name);
                cx.notify();
            });
            chips = chips.child(Self::pressable(
                Self::small_button(("add-labeled", ix), format!("{label} \u{d7}"), true).aria_label(format!("Remove the label {label}")),
                press,
            ));
        }
        let mut card = div()
            .id("add-form")
            .flex_none()
            .flex()
            .flex_col()
            .gap_2()
            .p_3()
            .rounded(px(8.0))
            .border_1()
            .border_color(edge)
            .bg(ui::card_fill())
            .on_key_down(cx.listener(|this, event: &gpui::KeyDownEvent, _, cx| {
                if event.keystroke.key == "escape" {
                    cx.stop_propagation();
                    this.cancel_add(cx);
                }
            }))
            .child(div().text_size(crate::ui::tpx(13.0)).child(self.add_title.clone()))
            .child(div().text_size(crate::ui::tpx(12.0)).child(self.add_notes.clone()))
            .child(chips);
        if self.add_picks_date {
            card = card.child(div().w(px(160.0)).child(Self::field(&self.add_date)));
        }
        if self.add_label_open {
            let mut picker = div().flex().flex_wrap().items_center().gap_2().child(div().w(px(220.0)).child(Self::field(&self.add_label)));
            for (ix, label) in used.into_iter().filter(|l| !self.form.labels.iter().any(|f| f.eq_ignore_ascii_case(l))).enumerate() {
                let name = label.clone();
                let press = Self::act(cx, move |this, _, cx| {
                    this.form.add_labels(&name);
                    cx.notify();
                });
                picker = picker.child(Self::pressable(Self::small_button(("add-used", ix), label, false), press));
            }
            card = card.child(picker);
        }
        card.child(
            div()
                .flex()
                .items_center()
                .justify_end()
                .gap_2()
                .child(Self::pressable(div().id("add-cancel").px_3().h(px(26.0)).flex().items_center().rounded_md().cursor_pointer().role(gpui::Role::Button).text_size(crate::ui::tpx(12.0)).child("Cancel"), cancel))
                .child({
                    let button = div()
                        .id("add-submit")
                        .px_3()
                        .h(px(26.0))
                        .flex()
                        .items_center()
                        .rounded_md()
                        .text_size(crate::ui::tpx(12.0))
                        .role(gpui::Role::Button)
                        .aria_label("Add task")
                        .child("Add task");
                    if can_add {
                        Self::pressable(button.bg(rgb(p.accent)).text_color(rgb(p.on_accent)).cursor_pointer(), add).into_any_element()
                    } else {
                        // Disabled while the title is blank: no press, and it is not a tab stop.
                        button.bg(ui::field_fill()).text_color(rgb(p.muted)).opacity(0.6).into_any_element()
                    }
                }),
        )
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
                this.due_picks_date = false;
                cx.notify();
            })
        };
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
                .flex_1()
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
        let mut card = div().flex_none().flex().flex_col().rounded(px(10.0)).bg(ui::card_fill());
        card = card.child(row("icons/calendar.svg", "Due").child(if ticked { div().flex_1().into_any_element() } else { due_value.into_any_element() }));
        if due_open && !ticked {
            card = card.child(self.due_choices(&task.id, self.due_picks_date, cx));
        }
        let mut labels = div().flex_1().flex().flex_wrap().items_center().justify_end().gap_1p5();
        for (ix, label) in task.labels.iter().enumerate() {
            let name = label.clone();
            let press = Self::act(cx, move |this, _, cx| this.remove_panel_label(&name, cx));
            labels = labels.child(Self::pressable(
                Self::small_button(("panel-label", ix), format!("{label} \u{d7}"), false).h(px(20.0)).aria_label(format!("Remove the label {label}")),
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
            labels = labels.child(Self::pressable(
                div()
                    .id("panel-add-label")
                    .text_color(rgb(p.accent))
                    .cursor_pointer()
                    .role(gpui::Role::Button)
                    .aria_label("Add a label")
                    .child("Add a label"),
                toggle,
            ));
        }
        card = card.child(divider()).child(row("icons/tag.svg", "Labels").child(labels));
        if panel.adding_label && !ticked {
            card = card.child(div().px_3().pb_2().child(Self::field(&panel.label)));
        }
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
                            .text_size(crate::ui::tpx(18.0))
                            .font_weight(gpui::FontWeight::SEMIBOLD)
                            .line_through()
                            .text_color(rgb(p.muted))
                            .whitespace_normal()
                            .child(SharedString::from(task.title.clone()))
                    } else {
                        div().flex_1().min_w_0().overflow_hidden().text_size(crate::ui::tpx(18.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(panel.title.clone())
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
        let _ = window;
        div()
            .id("task-panel")
            .w(px(230.0))
            .flex_none()
            .h_full()
            .flex()
            .flex_col()
            .gap(px(14.0))
            .py_4()
            .border_l_1()
            .border_color(ui::divider())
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

    fn menu_panel(&self, menu: Menu, labels: Vec<String>, cx: &mut Context<Self>) -> gpui::Div {
        let p = ui::palette();
        let mut panel = div()
            .flex()
            .flex_col()
            .gap_1()
            .mx_3()
            .p_1()
            .w(px(200.0))
            .rounded_md()
            .bg(ui::popover_bg())
            .border_1()
            .border_color(ui::popover_edge());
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
            .px(ui::gutter(12.0))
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
                if self.due_row.as_deref() == Some(task.id.as_str()) && !done {
                    list = list.child(
                        div()
                            .flex_none()
                            .rounded(px(8.0))
                            .bg(ui::popover_bg())
                            .border_1()
                            .border_color(ui::popover_edge())
                            .child(self.due_choices(&task.id, self.due_picks_date, cx)),
                    );
                }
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

        let header = ui::view_header("Inbox")
            .child(div().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child(format!("{open} open")))
            .child(Self::pressable(
                Self::menu_button("group-menu", "icons/calendar.svg", group_label).role(gpui::Role::Button).aria_label("Group the Inbox"),
                Self::act(cx, move |this, _, cx| {
                    this.menu = (menu != Some(Menu::Group)).then_some(Menu::Group);
                    cx.notify();
                }),
            ))
            .child(div().flex_1())
            .child(Self::pressable(
                Self::menu_button("labels-menu", "icons/tag.svg", if details.is_some() { SharedString::default() } else { label_text.clone().into() })
                    .role(gpui::Role::Button)
                    .aria_label("Filter by label"),
                Self::act(cx, move |this, _, cx| {
                    this.menu = (menu != Some(Menu::Labels)).then_some(Menu::Labels);
                    cx.notify();
                }),
            ))
            .child(ui::search_box(self.search.clone()).when(details.is_some(), |b| b.w(px(92.0)).min_w(px(88.0))));

        div()
            .id("tasks")
            .track_focus(&self.focus)
            .size_full()
            .flex()
            .text_color(rgb(p.text))
            .on_key_down(cx.listener(|this, event: &gpui::KeyDownEvent, window, cx| {
                // Tab and Shift-Tab walk the controls of the list and the panel. Escape closes the Add form from any control on the page.
                match (event.keystroke.key.as_str(), event.keystroke.modifiers.shift) {
                    ("tab", false) => window.focus_next(cx),
                    ("tab", true) => window.focus_prev(cx),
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
                    .child(ui::pinned(header))
                    .when_some(menu, |col, m| col.child(div().absolute().top(ui::under_header(0.0)).left_0().w_full().child(self.menu_panel(m, labels, cx)))),
            )
            .children(details)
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
    use super::open_item_is_gone;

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
