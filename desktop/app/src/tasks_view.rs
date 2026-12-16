//! The Inbox screen: the host's items grouped by source or date, with a labels filter, a search field, a circle to complete an item,
//! label chips, relative times, an Open button for an item with a link and an edit form. The Mac Inbox is the reference.

use gpui::{
    div, prelude::*, px, rgb, Context, Entity, FocusHandle, Focusable, SharedString, Window,
};
use ironpet_shell_core::inbox::{self, GroupBy, InboxFilter};
use ironpet_shell_core::models::Task;
use ironpet_shell_core::tasks::{TaskEdit, TasksModel};

use crate::state::AppState;
use crate::text_input::{InputEvent, TextInput};
use crate::ui;

/// The menu that is open under the header.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Menu {
    Group,
    Labels,
}

/// The edit form of one item.
struct Editing {
    id: String,
    title: Entity<TextInput>,
    notes: Entity<TextInput>,
    due: Entity<TextInput>,
    labels: Entity<TextInput>,
}

pub struct TasksView {
    state: Entity<AppState>,
    /// The field behind the Add task button.
    add: Entity<TextInput>,
    adding: bool,
    search: Entity<TextInput>,
    focus: FocusHandle,
    filter: InboxFilter,
    menu: Option<Menu>,
    editing: Option<Editing>,
    /// Seconds since 1970 for the relative times. The previews fix it so a capture does not change from one run to the next.
    now: Option<i64>,
}

impl TasksView {
    pub fn new(state: Entity<AppState>, _window: &mut Window, cx: &mut Context<Self>) -> Self {
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
        state.read(cx).refresh_lists();
        let add = cx.new(|cx| TextInput::new("Add a task and press Enter", cx));
        cx.subscribe(&add, |this, input, event: &InputEvent, cx| match event {
            InputEvent::Submit => {
                let draft = input.read(cx).text().to_string();
                if this.state.read(cx).add_task(&draft) {
                    input.update(cx, |input, cx| {
                        input.take_text(cx);
                    });
                    this.adding = false;
                }
                cx.notify();
            }
        })
        .detach();
        let search = cx.new(|cx| TextInput::new("Search", cx));
        // The list narrows as the person types, so the field's text is read when the view draws.
        cx.observe(&search, |_, _, cx| cx.notify()).detach();
        Self {
            state,
            add,
            adding: false,
            search,
            focus: cx.focus_handle(),
            filter: InboxFilter::default(),
            menu: None,
            editing: None,
            now: None,
        }
    }

    /// A view with a fixed clock, a grouping and an item in the edit form, for previews.
    #[cfg(feature = "previews")]
    pub fn for_preview(
        state: Entity<AppState>,
        window: &mut Window,
        now: i64,
        group_by: GroupBy,
        edit: Option<&str>,
        cx: &mut Context<Self>,
    ) -> Self {
        let mut view = Self::new(state, window, cx);
        view.now = Some(now);
        view.filter.group_by = group_by;
        if let Some(id) = edit {
            let task = view.state.read(cx).tasks.tasks().iter().find(|t| t.id == id).cloned();
            if let Some(task) = task {
                view.begin_edit(&task, cx);
            }
        }
        view
    }

    fn now(&self) -> i64 {
        self.now.unwrap_or_else(inbox::now)
    }

    fn begin_edit(&mut self, task: &Task, cx: &mut Context<Self>) {
        let form = TaskEdit::from_task(task);
        let field = |text: &str, placeholder: &'static str, cx: &mut Context<Self>| {
            let text = text.to_string();
            cx.new(|cx| {
                let mut input = TextInput::new(placeholder, cx);
                input.set_text(&text, cx);
                input
            })
        };
        let editing = Editing {
            id: task.id.clone(),
            title: field(&form.title, "Title", cx),
            notes: field(&form.notes, "Notes", cx),
            due: field(&form.due, "Due date", cx),
            labels: field(&form.labels.join(", "), "Labels, separated by commas", cx),
        };
        self.editing = Some(editing);
        self.menu = None;
        cx.notify();
    }

    fn save_edit(&mut self, cx: &mut Context<Self>) {
        let Some(editing) = &self.editing else { return };
        let edit = TaskEdit {
            title: editing.title.read(cx).text().to_string(),
            notes: editing.notes.read(cx).text().to_string(),
            due: editing.due.read(cx).text().to_string(),
            labels: TaskEdit::parse_labels(editing.labels.read(cx).text()),
        };
        if edit.is_valid() {
            self.state.read(cx).edit_task(&editing.id, edit);
            self.editing = None;
        }
        cx.notify();
    }

    /// A menu in the header: an icon, the choice and a chevron, with no frame.
    fn menu_button(id: &'static str, icon: &'static str, label: impl Into<SharedString>) -> gpui::Stateful<gpui::Div> {
        let p = ui::palette();
        div()
            .id(id)
            .flex()
            .items_center()
            .gap_1p5()
            .h(px(24.0))
            .px_1p5()
            .min_w(px(24.0))
            .overflow_hidden()
            .whitespace_nowrap()
            .rounded_md()
            .text_size(px(13.0))
            .font_weight(gpui::FontWeight::SEMIBOLD)
            .cursor_pointer()
            .hover(|s| s.bg(rgb(p.hover_bg)))
            .child(gpui::svg().path(icon).size(px(14.0)).text_color(rgb(p.text)))
            .child(label.into())
            .child(gpui::svg().path("icons/chevron-down.svg").size(px(11.0)).text_color(rgb(p.muted)))
    }

    fn chip(&self, label: SharedString) -> gpui::Div {
        div()
            .px_2p5()
            .h(px(20.0))
            .flex()
            .items_center()
            .rounded_full()
            .bg(rgb(ui::palette().chip_bg))
            .text_size(px(11.0))
            .text_color(rgb(ui::palette().chip_text))
            .child(label)
    }

    fn field(input: &Entity<TextInput>) -> gpui::Div {
        div()
            .px_3()
            .py_1p5()
            .rounded_md()
            .bg(rgb(ui::palette().field_bg))
            .text_sm()
            .child(input.clone())
    }

    fn edit_form(&self, editing: &Editing, cx: &mut Context<Self>) -> gpui::Div {
        let id = editing.id.clone();
        div()
            .flex_none()
            .flex()
            .flex_col()
            .gap_2()
            .p_3()
            .rounded(px(8.0))
            .bg(crate::ui::card_fill())
            .child(Self::field(&editing.title))
            .child(Self::field(&editing.notes))
            .child(Self::field(&editing.due))
            .child(Self::field(&editing.labels))
            .child(
                div()
                    .flex()
                    .gap_2()
                    .child(
                        ui::button("save-edit", "Save", ui::palette().accent)
                            .on_click(cx.listener(|this, _, _, cx| this.save_edit(cx))),
                    )
                    .child(
                        ui::button("cancel-edit", "Cancel", ui::palette().muted).on_click(
                            cx.listener(|this, _, _, cx| {
                                this.editing = None;
                                cx.notify();
                            }),
                        ),
                    )
                    .child(div().flex_1())
                    .child(
                        ui::button("delete-edit", "Delete", ui::palette().bad).on_click(
                            cx.listener(move |this, _, _, cx| {
                                this.state.read(cx).delete_task(&id);
                                this.editing = None;
                                cx.notify();
                            }),
                        ),
                    ),
            )
    }

    fn row(&self, ix: usize, task: &Task, now: i64, cx: &mut Context<Self>) -> gpui::Stateful<gpui::Div> {
        let p = ui::palette();
        let done_id = task.id.clone();
        let edit_task = task.clone();
        let url = inbox::open_url(task).map(str::to_string);
        let due = task
            .due
            .as_deref()
            .filter(|d| !d.is_empty())
            .map(|d| SharedString::from(format!("Due {d}")));
        let ago = task
            .created
            .as_deref()
            .and_then(|c| inbox::ago(c, now))
            .map(SharedString::from);
        div()
            .id(("task", ix))
            .flex_none()
            .flex()
            .items_center()
            .gap_3()
            .px_3()
            .h(px(34.0))
            .rounded(px(8.0))
            .bg(crate::ui::card_fill())
            .child(
                div()
                    .id(("complete", ix))
                    .size(px(18.0))
                    .flex_none()
                    .rounded_full()
                    .border_1()
                    .border_color(rgb(p.muted))
                    .cursor_pointer()
                    .hover(|s| s.bg(rgb(p.field_hover)))
                    .on_click(cx.listener(move |this, _, _, cx| {
                        this.state.read(cx).complete_task(&done_id)
                    })),
            )
            .child(
                div()
                    .id(("title", ix))
                    .flex_1()
                    .min_w_0()
                    .text_size(px(13.0))
                    .font_weight(gpui::FontWeight::SEMIBOLD)
                    .cursor_pointer()
                    .overflow_hidden()
                    .whitespace_nowrap()
                    .text_ellipsis()
                    .child(SharedString::from(task.title.clone()))
                    .on_click(cx.listener(move |this, _, _, cx| this.begin_edit(&edit_task, cx))),
            )
            .children(task.labels.iter().map(|l| self.chip(SharedString::from(l.clone()))))
            .when_some(due, |row, due| {
                row.child(div().text_size(px(11.0)).text_color(rgb(p.muted)).child(due))
            })
            .when_some(ago, |row, ago| {
                row.child(div().text_size(px(11.0)).text_color(rgb(p.muted)).child(ago))
            })
            .when_some(url, |row, url| {
                row.child(
                    div()
                        .id(("open", ix))
                        .flex()
                        .items_center()
                        .gap_1()
                        .px_2()
                        .h(px(20.0))
                        .rounded_md()
                        .bg(rgb(p.field_bg))
                        .text_size(px(11.0))
                        .cursor_pointer()
                        .hover(|s| s.bg(rgb(p.field_hover)))
                        .child("Open")
                        .child(gpui::svg().path("icons/arrow-up-right.svg").size(px(10.0)).text_color(rgb(p.text)))
                        .on_click(move |_, _, _| open_in_browser(&url)),
                )
            })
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
            .bg(rgb(p.field_bg));
        match menu {
            Menu::Group => {
                for (ix, group) in GroupBy::ALL.into_iter().enumerate() {
                    let colour = if group == self.filter.group_by { p.accent } else { p.text };
                    panel = panel.child(
                        ui::button(("group", ix), group.label(), colour).on_click(cx.listener(
                            move |this, _, _, cx| {
                                this.filter.group_by = group;
                                this.menu = None;
                                cx.notify();
                            },
                        )),
                    );
                }
            }
            Menu::Labels => {
                let all = self.filter.label.is_none();
                panel = panel.child(
                    ui::button("label-all", "All labels", if all { p.accent } else { p.text })
                        .on_click(cx.listener(|this, _, _, cx| {
                            this.filter.label = None;
                            this.menu = None;
                            cx.notify();
                        })),
                );
                for (ix, label) in labels.into_iter().enumerate() {
                    let chosen = self.filter.label.as_deref() == Some(label.as_str());
                    let pick = label.clone();
                    panel = panel.child(
                        ui::button(("label", ix), label, if chosen { p.accent } else { p.text })
                            .on_click(cx.listener(move |this, _, _, cx| {
                                this.filter.label = Some(pick.clone());
                                this.menu = None;
                                cx.notify();
                            })),
                    );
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

/// Opens a web address in the person's browser.
pub(crate) fn open_in_browser(url: &str) {
    if !(url.starts_with("https://") || url.starts_with("http://")) {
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

impl Render for TasksView {
    fn render(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let now = self.now();
        self.filter.search = self.search.read(cx).text().to_string();
        let (all, loaded, status): (Vec<Task>, bool, SharedString) = {
            let state = self.state.read(cx);
            let model: &TasksModel = &state.tasks;
            (
                model.tasks().to_vec(),
                model.loaded(),
                state
                    .connection_notice()
                    .or_else(|| model.error().map(str::to_string))
                    .unwrap_or_default()
                    .into(),
            )
        };
        let open = all.len();
        let groups = inbox::groups(&all, &self.filter, now, local_offset());
        let labels = inbox::all_labels(&all);
        let empty = if !loaded {
            "Loading tasks"
        } else if open == 0 {
            "No tasks"
        } else {
            "No task matches"
        };
        let group_label = self.filter.group_by.label();
        let label_text = self.filter.label.clone().unwrap_or_else(|| "Labels".into());
        let menu = self.menu;

        let mut list = div()
            .id("task-list")
            .flex_1()
            .overflow_y_scroll()
            .px_3()
            .flex()
            .flex_col()
            .gap_2();
        if groups.is_empty() {
            list = list.child(div().text_sm().text_color(rgb(p.muted)).child(empty));
        }
        let mut ix = 0;
        for group in &groups {
            if !group.title.is_empty() {
                let icon = match group.title.as_str() {
                    "You" => Some("icons/person.svg"),
                    "Watcher" => Some("icons/eye.svg"),
                    "Chat" => Some("icons/bubble.svg"),
                    "Screen capture" => Some("icons/screen.svg"),
                    "Meeting" => Some("icons/transcripts.svg"),
                    _ => None,
                };
                list = list.child(
                    div()
                        .pt_2()
                        .flex()
                        .items_center()
                        .gap_1p5()
                        .text_size(px(10.0))
                        .font_weight(gpui::FontWeight::MEDIUM)
                        .text_color(gpui::rgba((p.muted << 8) | 0xcc))
                        .when_some(icon, |d, icon| {
                            d.child(gpui::svg().path(icon).size(px(12.0)).text_color(rgb(p.muted)))
                        })
                        .child(SharedString::from(group.title.to_uppercase()))
                        .child(
                            div()
                                .font_weight(gpui::FontWeight::NORMAL)
                                .opacity(0.7)
                                .child(SharedString::from(group.tasks.len().to_string())),
                        ),
                );
            }
            for task in &group.tasks {
                let editing_this = self.editing.as_ref().is_some_and(|e| e.id == task.id);
                list = match (&self.editing, editing_this) {
                    (Some(editing), true) => list.child(self.edit_form(editing, cx)),
                    _ => list.child(self.row(ix, task, now, cx)),
                };
                ix += 1;
            }
        }

        div()
            .id("tasks")
            .track_focus(&self.focus)
            .size_full()
            .flex()
            .flex_col()
            .gap_2()
            .text_color(rgb(p.text))
            .child(
                ui::view_header("Inbox")
                    .child(div().text_size(px(12.0)).text_color(rgb(p.muted)).child(format!("{open} open")))
                    .child(
                        Self::menu_button("group-menu", "icons/stack.svg", group_label).on_click(cx.listener(
                            move |this, _, _, cx| {
                                this.menu = (menu != Some(Menu::Group)).then_some(Menu::Group);
                                cx.notify();
                            },
                        )),
                    )
                    .child(div().flex_1())
                    .child(
                        Self::menu_button("labels-menu", "icons/tag.svg", label_text).on_click(cx.listener(
                            move |this, _, _, cx| {
                                this.menu = (menu != Some(Menu::Labels)).then_some(Menu::Labels);
                                cx.notify();
                            },
                        )),
                    )
                    .child(
                        div()
                            .id("add-task")
                            .flex()
                            .items_center()
                            .gap_1()
                            .px_2()
                            .h(px(22.0))
                            .rounded_md()
                            .flex_none()
                            .bg(rgb(ui::button_fill()))
                            .border_1()
                            .border_color(if ui::mode() == ironpet_shell_core::theme::Mode::Light { gpui::rgba(0x00000026) } else { gpui::rgba((p.accent << 8) | 0x40) })
                            .text_size(px(12.0))
                            .cursor_pointer()
                            .hover(|s| s.bg(rgb(p.field_hover)))
                            .child(gpui::svg().path("icons/plus.svg").size(px(11.0)).text_color(rgb(p.text)))
                            .child("Add task")
                            .on_click(cx.listener(|this, _, window, cx| {
                                this.adding = !this.adding;
                                if this.adding {
                                    window.focus(&this.add.read(cx).focus_handle(cx), cx);
                                }
                                cx.notify();
                            })),
                    )
                    .child(ui::search_box(self.search.clone())),
            )
            .when_some(menu, |col, m| col.child(self.menu_panel(m, labels, cx)))
            .when(self.adding, |col| {
                col.child(div().px_3().child(Self::field(&self.add)))
            })
            .child(list)
            .child(
                div()
                    .px_3()
                    .h(px(24.0))
                    .text_xs()
                    .text_color(rgb(p.bad))
                    .child(status),
            )
    }
}

/// The local zone in seconds east of UTC, for the Inbox's day buckets.
fn local_offset() -> i32 {
    use chrono::Offset;
    chrono::Local::now().offset().fix().local_minus_utc()
}
