//! The tasks screen's model: the host's inbox items, and the calls that change them.

use crate::client::{Client, ClientError};
use crate::models::{NeedsYouEntry, ResolvedItem, Task};

/// What the tasks screen does against the host. `Client` implements it, and a test implements it with a fake.
pub trait TasksApi {
    fn tasks(&self) -> Result<Vec<Task>, ClientError>;
    fn add_task(&self, new: &NewTask) -> Result<(), ClientError>;
    fn complete_task(&self, id: &str) -> Result<(), ClientError>;
    /// Makes a done item open again. The answer is the new item.
    fn reopen_task(&self, id: &str) -> Result<Task, ClientError>;
    fn delete_task(&self, id: &str) -> Result<(), ClientError>;
    fn edit_task(&self, id: &str, edit: &TaskEdit) -> Result<(), ClientError>;
    fn resolved_today(&self) -> Result<Vec<ResolvedItem>, ClientError>;
    fn needs_you(&self) -> Result<Vec<NeedsYouEntry>, ClientError>;
    fn focus_needs_you(&self, id: &str) -> Result<(), ClientError>;
    /// Whether this app may act on the computer the host runs on, so Focus brings a terminal forward in front of the person.
    fn on_server_computer(&self) -> bool;
}

/// The edit form: the item's title, notes, due date and labels. A blank due date clears the date.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TaskEdit {
    pub title: String,
    pub notes: String,
    pub due: String,
    pub labels: Vec<String>,
}

impl TaskEdit {
    /// The form for an item, filled with what it has now.
    pub fn from_task(task: &Task) -> Self {
        Self {
            title: task.title.clone(),
            notes: task.notes.clone(),
            due: task.due.clone().unwrap_or_default(),
            labels: task.labels.clone(),
        }
    }

    /// Splits "car, errands" into labels, dropping blanks and repeats.
    pub fn parse_labels(text: &str) -> Vec<String> {
        let mut labels: Vec<String> = Vec::new();
        for label in text.split(',').map(str::trim).filter(|l| !l.is_empty()) {
            if !labels.iter().any(|l| l.eq_ignore_ascii_case(label)) {
                labels.push(label.to_string());
            }
        }
        labels
    }

    /// The host refuses an empty title.
    pub fn is_valid(&self) -> bool {
        !self.title.trim().is_empty()
    }
}

/// A new item from the Add a task form. The due date is `yyyy-MM-dd`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct NewTask {
    pub title: String,
    pub notes: String,
    pub due: Option<String>,
    pub labels: Vec<String>,
}

/// The due chips of the Add a task form and of the details panel.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DueChoice {
    Today,
    Tomorrow,
    /// A day typed or picked, as `yyyy-MM-dd`.
    Date(String),
}

impl DueChoice {
    /// The `yyyy-MM-dd` of the choice, for the day `now` falls on in the zone `offset_secs` east of UTC.
    pub fn day(&self, now: i64, offset_secs: i32) -> String {
        let today = crate::timeline::day_key(now, offset_secs);
        match self {
            Self::Today => today,
            Self::Tomorrow => crate::timeline::shift_day(&today, 1).unwrap_or(today),
            Self::Date(day) => day.clone(),
        }
    }
}

/// Whether `text` is a real `yyyy-MM-dd` day.
pub fn is_day(text: &str) -> bool {
    text.len() == 10 && crate::timeline::shift_day(text, 0).as_deref() == Some(text)
}

/// The short form under "Add a task": a title, notes, one due choice and labels. Nothing is picked when it opens.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AddForm {
    pub title: String,
    pub notes: String,
    pub due: Option<DueChoice>,
    pub labels: Vec<String>,
}

impl AddForm {
    /// Picks a due chip. A second click on the same chip clears it.
    pub fn choose_due(&mut self, choice: DueChoice) {
        self.due = if self.due.as_ref() == Some(&choice) { None } else { Some(choice) };
    }

    /// Adds labels typed as "car, errands", skipping repeats.
    pub fn add_labels(&mut self, text: &str) {
        for label in TaskEdit::parse_labels(text) {
            if !self.labels.iter().any(|l| l.eq_ignore_ascii_case(&label)) {
                self.labels.push(label);
            }
        }
    }

    /// Add task is disabled while the title is blank.
    pub fn can_add(&self) -> bool {
        !self.title.trim().is_empty()
    }

    /// What Add task sends, or `None` while the title is blank. A typed day that is not a date sends no due date.
    pub fn to_new_task(&self, now: i64, offset_secs: i32) -> Option<NewTask> {
        if !self.can_add() {
            return None;
        }
        let due = self.due.as_ref().map(|c| c.day(now, offset_secs)).filter(|d| is_day(d));
        Some(NewTask { title: self.title.trim().to_string(), notes: self.notes.trim().to_string(), due, labels: self.labels.clone() })
    }
}

/// The Inbox details panel's width when the person has not dragged it.
pub const PANEL_WIDTH: f32 = 340.0;
pub const PANEL_MIN: f32 = 260.0;
pub const PANEL_MAX: f32 = 560.0;
/// The list beside the panel never gets narrower than this.
pub const LIST_MIN: f32 = 320.0;

/// The panel width for a drag or a saved value: 260 to 560 px, and never so wide that the list in the `total` px beside it drops under
/// 320 px. A window too narrow for both keeps the panel at its least.
pub fn clamp_panel_width(width: f32, total: f32) -> f32 {
    let most = PANEL_MAX.min(total - LIST_MIN).max(PANEL_MIN);
    width.clamp(PANEL_MIN, most)
}

/// The width a saved value gives the panel: the default when nothing is saved.
pub fn saved_panel_width(saved: Option<u16>, total: f32) -> f32 {
    clamp_panel_width(saved.map_or(PANEL_WIDTH, f32::from), total)
}

/// What the host said about a part the app reads on the side. An older host answers 404, and the screen hides the part.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub enum Feed<T> {
    /// Not read yet, or the last read failed. The screen keeps what it had.
    #[default]
    Unread,
    /// The host does not have the route.
    Unsupported,
    Loaded(T),
}

impl<T> Feed<T> {
    fn from_result(result: Result<T, ClientError>) -> Self {
        match result {
            Ok(value) => Self::Loaded(value),
            Err(ClientError::Api { status: 404, .. }) => Self::Unsupported,
            Err(_) => Self::Unread,
        }
    }
}

impl TasksApi for Client {
    fn tasks(&self) -> Result<Vec<Task>, ClientError> {
        Client::tasks(self)
    }
    fn add_task(&self, new: &NewTask) -> Result<(), ClientError> {
        Client::add_task(self, new)
    }
    fn complete_task(&self, id: &str) -> Result<(), ClientError> {
        Client::complete_task(self, id)
    }
    fn reopen_task(&self, id: &str) -> Result<Task, ClientError> {
        Client::reopen_task(self, id)
    }
    fn delete_task(&self, id: &str) -> Result<(), ClientError> {
        Client::delete_task(self, id)
    }
    fn edit_task(&self, id: &str, edit: &TaskEdit) -> Result<(), ClientError> {
        Client::edit_task(self, id, edit)
    }
    fn resolved_today(&self) -> Result<Vec<ResolvedItem>, ClientError> {
        Client::resolved_today(self)
    }
    fn needs_you(&self) -> Result<Vec<NeedsYouEntry>, ClientError> {
        Client::needs_you(self)
    }
    fn focus_needs_you(&self, id: &str) -> Result<(), ClientError> {
        Client::focus_needs_you(self, id)
    }
    fn on_server_computer(&self) -> bool {
        self.device_me().map(|me| me.same_machine).unwrap_or(false)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TaskCommand {
    Refresh,
    Add(NewTask),
    Complete(String),
    /// Makes a done item open again. Only an item ticked in this visit offers it.
    Reopen(String),
    Delete(String),
    Edit(String, TaskEdit),
    /// Changes only the due date: `None` clears it, otherwise `yyyy-MM-dd`.
    SetDue(String, Option<String>),
    /// Brings a Needs you terminal forward on the host's computer.
    FocusNeedsYou(String),
}

/// The words the screen shows when the host has no reopen route.
pub const REOPEN_NEEDS_UPDATE: &str = "The server needs the latest ironpet to reopen a task.";

fn reopen_failure(error: ClientError) -> String {
    match error {
        ClientError::Api { status: 404, .. } => REOPEN_NEEDS_UPDATE.to_string(),
        // The host's own words, such as "This task can't be reopened any more."
        ClientError::Api { status: 409, message, .. } => message,
        other => other.to_string(),
    }
}

/// Runs one command and reads the list again, so the screen always shows what the host holds. A failed change still reads the list.
/// A refresh also reads Needs you and Resolved today.
/// The error is the text the screen shows.
pub fn run_task_command(api: &dyn TasksApi, command: TaskCommand) -> TasksOutcome {
    // Only a refresh reads Needs you and Resolved today. A change does not touch either, and the host limits a device to a short burst of
    // requests, so a tick that read four lists would run into it after a few quick ticks.
    let reads_sides = matches!(command, TaskCommand::Refresh);
    let mut reopened = None;
    let mut completed_failed = None;
    let mut reopen_failed = None;
    let failure = match command {
        TaskCommand::Refresh => None,
        TaskCommand::Add(new) => api.add_task(&new).err().map(|e| e.to_string()),
        TaskCommand::Complete(id) => {
            let failed = api.complete_task(&id).err();
            if failed.is_some() {
                completed_failed = Some(id);
            }
            failed.map(|e| e.to_string())
        }
        TaskCommand::Reopen(id) => match api.reopen_task(&id) {
            Ok(item) => {
                reopened = Some((id, item));
                None
            }
            Err(e) => {
                reopen_failed = Some(id);
                Some(reopen_failure(e))
            }
        },
        TaskCommand::Delete(id) => api.delete_task(&id).err().map(|e| e.to_string()),
        TaskCommand::Edit(id, edit) => api.edit_task(&id, &edit).err().map(|e| e.to_string()),
        TaskCommand::SetDue(id, due) => match api.tasks() {
            Ok(items) => match items.iter().find(|t| t.id == id) {
                Some(item) => {
                    let mut edit = TaskEdit::from_task(item);
                    edit.due = due.unwrap_or_default();
                    api.edit_task(&id, &edit).err().map(|e| e.to_string())
                }
                None => Some("That task is no longer in the Inbox.".to_string()),
            },
            Err(e) => Some(e.to_string()),
        },
        TaskCommand::FocusNeedsYou(id) => api.focus_needs_you(&id).err().map(|e| e.to_string()),
    };
    let tasks = api.tasks().map_err(|e| e.to_string());
    let needs_you = if reads_sides { Feed::from_result(api.needs_you()) } else { Feed::Unread };
    let on_server_computer = matches!(&needs_you, Feed::Loaded(rows) if rows.iter().any(|r| r.kind == "terminal" || r.kind == "agent_prompt"))
        && api.on_server_computer();
    TasksOutcome {
        tasks,
        change_error: failure,
        resolved: if reads_sides { Feed::from_result(api.resolved_today()) } else { Feed::Unread },
        needs_you,
        on_server_computer,
        reopened,
        completed_failed,
        reopen_failed,
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TasksOutcome {
    pub tasks: Result<Vec<Task>, String>,
    pub change_error: Option<String>,
    pub resolved: Feed<Vec<ResolvedItem>>,
    pub needs_you: Feed<Vec<NeedsYouEntry>>,
    /// A Needs you terminal comes forward on this computer, so the row has no "on the server's computer" note.
    pub on_server_computer: bool,
    /// The item a reopen made, with the id of the done item it replaces.
    pub reopened: Option<(String, Task)>,
    /// The id of an item whose tick the host refused.
    pub completed_failed: Option<String>,
    /// The id of an item the host would not reopen.
    pub reopen_failed: Option<String>,
}

impl TasksOutcome {
    /// An answer that holds only the open items.
    pub fn loaded(tasks: Vec<Task>) -> Self {
        Self {
            tasks: Ok(tasks),
            change_error: None,
            resolved: Feed::Unread,
            needs_you: Feed::Unread,
            on_server_computer: false,
            reopened: None,
            completed_failed: None,
            reopen_failed: None,
        }
    }
}

/// What the tasks window draws from.
#[derive(Debug, Default)]
pub struct TasksModel {
    tasks: Vec<Task>,
    loaded: bool,
    error: Option<String>,
    resolved: Feed<Vec<ResolvedItem>>,
    needs_you: Feed<Vec<NeedsYouEntry>>,
    on_server_computer: bool,
    /// The items ticked during this visit, as they were. They stay in their place, crossed out, until the person leaves the Inbox.
    ticked: Vec<Task>,
}

impl TasksModel {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn apply(&mut self, outcome: TasksOutcome) {
        self.error = outcome.change_error;
        if let Some(id) = &outcome.completed_failed {
            self.ticked.retain(|t| t.id != *id);
        }
        match outcome.tasks {
            Ok(tasks) => {
                self.tasks = tasks;
                self.loaded = true;
            }
            // Keep the list on screen when only the read failed, and say why.
            Err(e) => self.error = self.error.take().or(Some(e)),
        }
        if let Some((old, item)) = outcome.reopened {
            // The reopened item takes the ticked row's place: the row goes, and the item is in the list the host sent.
            self.ticked.retain(|t| t.id != old);
            if !self.tasks.iter().any(|t| t.id == item.id) {
                self.tasks.push(item);
            }
        }
        let read_sides_unread = matches!(outcome.needs_you, Feed::Unread);
        match outcome.resolved {
            Feed::Unread => {}
            feed => self.resolved = feed,
        }
        match outcome.needs_you {
            Feed::Unread => {}
            feed => self.needs_you = feed,
        }
        if !read_sides_unread {
            self.on_server_computer = outcome.on_server_computer;
        }
    }

    /// The title to send for a typed draft, or `None` when it is blank. The host would refuse an empty title.
    pub fn title_to_add(draft: &str) -> Option<String> {
        let title = draft.trim();
        (!title.is_empty()).then(|| title.to_string())
    }

    /// The open items the host sent.
    pub fn tasks(&self) -> &[Task] {
        &self.tasks
    }

    /// What the list draws: the open items and, in their old place, the ones ticked in this visit.
    pub fn shown(&self) -> Vec<Task> {
        let mut all = self.tasks.clone();
        all.extend(self.ticked.iter().filter(|t| !self.tasks.iter().any(|o| o.id == t.id)).cloned());
        all
    }

    /// Ticks an open item: its row stays, crossed out, and the counts drop. False when no such open item is listed. The caller sends
    /// `TaskCommand::Complete` at once, so a quit never loses the tick.
    pub fn tick(&mut self, id: &str) -> bool {
        if self.is_ticked(id) {
            return false;
        }
        match self.tasks.iter().find(|t| t.id == id) {
            Some(task) => {
                self.ticked.push(task.clone());
                true
            }
            None => false,
        }
    }

    pub fn is_ticked(&self, id: &str) -> bool {
        self.ticked.iter().any(|t| t.id == id)
    }

    /// The count the header, the group headings and the sidebar show: open items that are not ticked.
    pub fn open_count(&self) -> usize {
        self.tasks.iter().filter(|t| !self.is_ticked(&t.id)).count()
    }

    /// The person left the Inbox. Ticked items go to Resolved today when the list is read again.
    pub fn end_visit(&mut self) -> bool {
        !std::mem::take(&mut self.ticked).is_empty()
    }

    /// Resolved today without the items ticked in this visit. `None` when the host has no such route.
    pub fn resolved_today(&self) -> Option<Vec<&ResolvedItem>> {
        match &self.resolved {
            Feed::Loaded(rows) => Some(rows.iter().filter(|r| !self.is_ticked(&r.id)).collect()),
            _ => None,
        }
    }

    /// The Needs you rows. `None` when the host has no such route or nothing waits.
    pub fn needs_you(&self) -> Option<&[NeedsYouEntry]> {
        match &self.needs_you {
            Feed::Loaded(rows) if !rows.is_empty() => Some(rows),
            _ => None,
        }
    }

    pub fn on_server_computer(&self) -> bool {
        self.on_server_computer
    }

    pub fn loaded(&self) -> bool {
        self.loaded
    }

    pub fn error(&self) -> Option<&str> {
        self.error.as_deref()
    }

    /// The line under a task's title: its due date, then its labels.
    pub fn detail(task: &Task) -> String {
        let mut parts = Vec::new();
        if let Some(due) = task.due.as_deref().filter(|d| !d.is_empty()) {
            parts.push(format!("Due {due}"));
        }
        parts.extend(task.labels.iter().cloned());
        parts.join(" \u{b7} ")
    }
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;

    use super::*;

    #[test]
    fn add_task_is_disabled_for_a_blank_title_and_enabled_once_it_has_text() {
        let mut form = AddForm::default();
        assert!(!form.can_add());
        form.title = "   ".into();
        assert!(!form.can_add(), "spaces are blank");
        assert_eq!(form.to_new_task(0, 0), None);
        form.title = "Book a room".into();
        assert!(form.can_add());
        assert!(form.to_new_task(0, 0).is_some());
    }

    #[test]
    fn the_panel_width_stays_within_260_and_560_and_leaves_the_list_320() {
        assert_eq!(clamp_panel_width(100.0, 1400.0), PANEL_MIN);
        assert_eq!(clamp_panel_width(900.0, 1400.0), PANEL_MAX);
        assert_eq!(clamp_panel_width(400.0, 1400.0), 400.0);
        // In a 700 px column the panel can take at most 380 px.
        assert_eq!(clamp_panel_width(560.0, 700.0), 380.0);
        // A column too narrow for both keeps the panel at its least.
        assert_eq!(clamp_panel_width(560.0, 500.0), PANEL_MIN);
        assert_eq!(saved_panel_width(Some(9_999), 1400.0), PANEL_MAX);
        assert_eq!(saved_panel_width(Some(10), 1400.0), PANEL_MIN);
    }

    /// An inbox in memory that records every call in order.
    struct FakeApi {
        tasks: RefCell<Vec<Task>>,
        calls: RefCell<Vec<String>>,
        fail_changes: bool,
        fail_read: bool,
        /// What a reopen answers: an item, or the status the host refuses with.
        reopen: Result<(), u16>,
        resolved: Result<Vec<ResolvedItem>, u16>,
        needs_you: Result<Vec<NeedsYouEntry>, u16>,
    }

    impl FakeApi {
        fn new(titles: &[&str]) -> Self {
            Self {
                tasks: RefCell::new(
                    titles
                        .iter()
                        .enumerate()
                        .map(|(i, t)| task(&format!("t{i}"), t))
                        .collect(),
                ),
                calls: RefCell::new(Vec::new()),
                fail_changes: false,
                fail_read: false,
                reopen: Ok(()),
                resolved: Ok(Vec::new()),
                needs_you: Ok(Vec::new()),
            }
        }
        fn change(&self, call: String) -> Result<(), ClientError> {
            self.calls.borrow_mut().push(call);
            if self.fail_changes {
                Err(ClientError::Transport("down".into()))
            } else {
                Ok(())
            }
        }
    }

    fn api_error(status: u16, message: &str) -> ClientError {
        ClientError::Api { status, code: String::new(), message: message.into(), retry_after: None }
    }

    fn task(id: &str, title: &str) -> Task {
        Task {
            id: id.into(),
            title: title.into(),
            due: None,
            ..Default::default()
        }
    }

    impl TasksApi for FakeApi {
        fn tasks(&self) -> Result<Vec<Task>, ClientError> {
            self.calls.borrow_mut().push("list".into());
            if self.fail_read {
                return Err(ClientError::Transport("down".into()));
            }
            Ok(self.tasks.borrow().clone())
        }
        fn add_task(&self, new: &NewTask) -> Result<(), ClientError> {
            self.change(format!("add {} | {} | {:?} | {}", new.title, new.notes, new.due, new.labels.join(",")))?;
            let id = format!("n{}", self.tasks.borrow().len());
            let mut item = task(&id, &new.title);
            item.notes = new.notes.clone();
            item.due = new.due.clone();
            item.labels = new.labels.clone();
            self.tasks.borrow_mut().push(item);
            Ok(())
        }
        fn reopen_task(&self, id: &str) -> Result<Task, ClientError> {
            self.calls.borrow_mut().push(format!("reopen {id}"));
            match self.reopen {
                Ok(()) => {
                    let item = task(&format!("{id}-again"), "Reopened");
                    self.tasks.borrow_mut().push(item.clone());
                    Ok(item)
                }
                Err(status) => Err(api_error(status, "This task can't be reopened any more.")),
            }
        }
        fn resolved_today(&self) -> Result<Vec<ResolvedItem>, ClientError> {
            self.resolved.clone().map_err(|s| api_error(s, "x"))
        }
        fn needs_you(&self) -> Result<Vec<NeedsYouEntry>, ClientError> {
            self.needs_you.clone().map_err(|s| api_error(s, "x"))
        }
        fn focus_needs_you(&self, id: &str) -> Result<(), ClientError> {
            self.change(format!("focus {id}"))
        }
        fn on_server_computer(&self) -> bool {
            true
        }
        fn complete_task(&self, id: &str) -> Result<(), ClientError> {
            self.change(format!("complete {id}"))?;
            self.tasks.borrow_mut().retain(|t| t.id != id);
            Ok(())
        }
        fn delete_task(&self, id: &str) -> Result<(), ClientError> {
            self.change(format!("delete {id}"))?;
            self.tasks.borrow_mut().retain(|t| t.id != id);
            Ok(())
        }
        fn edit_task(&self, id: &str, edit: &TaskEdit) -> Result<(), ClientError> {
            self.change(format!("edit {id} {}", edit.title))?;
            for t in self.tasks.borrow_mut().iter_mut().filter(|t| t.id == id) {
                t.title = edit.title.clone();
                t.labels = edit.labels.clone();
            }
            Ok(())
        }
    }

    fn titles(model: &TasksModel) -> Vec<&str> {
        model.tasks().iter().map(|t| t.title.as_str()).collect()
    }

    #[test]
    fn refresh_lists_the_hosts_tasks() {
        let api = FakeApi::new(&["Call Sam", "Ship the build"]);
        let mut model = TasksModel::new();
        assert!(!model.loaded());
        model.apply(run_task_command(&api, TaskCommand::Refresh));
        assert!(model.loaded());
        assert_eq!(titles(&model), ["Call Sam", "Ship the build"]);
        assert_eq!(*api.calls.borrow(), ["list"]);
    }

    #[test]
    fn add_sends_the_title_then_shows_the_new_list() {
        let api = FakeApi::new(&["Call Sam"]);
        let mut model = TasksModel::new();
        model.apply(run_task_command(&api, TaskCommand::Add(NewTask { title: "Buy milk".into(), ..Default::default() })));
        assert_eq!(titles(&model), ["Call Sam", "Buy milk"]);
        assert_eq!(*api.calls.borrow(), ["add Buy milk |  | None | ", "list"]);
        assert_eq!(api.tasks.borrow().len(), 2, "the host holds the new task");
    }

    #[test]
    fn complete_and_delete_leave_the_list() {
        let api = FakeApi::new(&["A", "B", "C"]);
        let mut model = TasksModel::new();
        model.apply(run_task_command(&api, TaskCommand::Complete("t0".into())));
        assert_eq!(titles(&model), ["B", "C"]);
        model.apply(run_task_command(&api, TaskCommand::Delete("t2".into())));
        assert_eq!(titles(&model), ["B"]);
        assert_eq!(
            *api.calls.borrow(),
            ["complete t0", "list", "delete t2", "list"]
        );
    }

    #[test]
    fn a_failed_change_shows_the_error_and_the_real_list() {
        let mut api = FakeApi::new(&["A"]);
        api.fail_changes = true;
        let mut model = TasksModel::new();
        model.apply(run_task_command(&api, TaskCommand::Complete("t0".into())));
        assert_eq!(titles(&model), ["A"]);
        assert_eq!(model.error(), Some("cannot reach the host: down"));
        // The next successful call clears the error.
        api.fail_changes = false;
        model.apply(run_task_command(&api, TaskCommand::Refresh));
        assert_eq!(model.error(), None);
    }

    #[test]
    fn a_failed_read_keeps_the_list_on_screen() {
        let mut api = FakeApi::new(&["A"]);
        let mut model = TasksModel::new();
        model.apply(run_task_command(&api, TaskCommand::Refresh));
        api.fail_read = true;
        model.apply(run_task_command(&api, TaskCommand::Refresh));
        assert_eq!(titles(&model), ["A"]);
        assert!(model.error().is_some());
    }

    #[test]
    fn a_blank_draft_is_not_sent() {
        assert_eq!(TasksModel::title_to_add("   "), None);
        assert_eq!(TasksModel::title_to_add(""), None);
        assert_eq!(
            TasksModel::title_to_add("  Buy milk "),
            Some("Buy milk".into())
        );
    }

    #[test]
    fn the_detail_line_joins_due_date_and_labels() {
        let mut t = task("a", "A");
        assert_eq!(TasksModel::detail(&t), "");
        t.due = Some("Friday".into());
        t.labels = vec!["work".into(), "urgent".into()];
        assert_eq!(TasksModel::detail(&t), "Due Friday · work · urgent");
    }

    #[test]
    fn an_edit_is_sent_and_the_list_is_read_again() {
        let api = FakeApi::new(&["Call Sam"]);
        let mut model = TasksModel::new();
        let edit = TaskEdit { title: "Call Samantha".into(), labels: vec!["phone".into()], ..Default::default() };
        model.apply(run_task_command(&api, TaskCommand::Edit("t0".into(), edit)));
        assert_eq!(titles(&model), ["Call Samantha"]);
        assert_eq!(model.tasks()[0].labels, ["phone"]);
        assert_eq!(*api.calls.borrow(), ["edit t0 Call Samantha", "list"]);
    }

    #[test]
    fn the_form_starts_from_the_item_and_needs_a_title() {
        let task = Task { id: "t".into(), title: "A".into(), due: Some("Friday".into()), labels: vec!["x".into()], ..Default::default() };
        let form = TaskEdit::from_task(&task);
        assert_eq!((form.title.as_str(), form.due.as_str()), ("A", "Friday"));
        assert!(form.is_valid());
        assert!(!TaskEdit { title: "  ".into(), ..form }.is_valid());
    }

    #[test]
    fn labels_are_split_on_commas_without_blanks_or_repeats() {
        assert_eq!(TaskEdit::parse_labels(" car, errands ,,Car, "), ["car", "errands"]);
        assert!(TaskEdit::parse_labels("").is_empty());
    }
    fn open_tasks(api: &FakeApi) -> TasksModel {
        let mut model = TasksModel::new();
        model.apply(run_task_command(api, TaskCommand::Refresh));
        api.calls.borrow_mut().clear();
        model
    }

    #[test]
    fn a_ticked_item_stays_in_place_crossed_out_and_the_counts_drop() {
        let api = FakeApi::new(&["A", "B"]);
        let mut model = open_tasks(&api);
        assert_eq!(model.open_count(), 2);
        assert!(model.tick("t0"));
        assert!(!model.tick("t0"), "a second tick does nothing");
        model.apply(run_task_command(&api, TaskCommand::Complete("t0".into())));
        assert_eq!(*api.calls.borrow(), ["complete t0", "list"]);
        assert_eq!(titles(&model), ["B"], "the host no longer lists it");
        let shown: Vec<_> = model.shown().iter().map(|t| t.title.clone()).collect();
        assert_eq!(shown, ["B", "A"], "the ticked row is still drawn");
        assert!(model.is_ticked("t0"));
        assert_eq!(model.open_count(), 1);
    }

    #[test]
    fn a_tick_the_host_refused_leaves_the_row_open() {
        let mut api = FakeApi::new(&["A"]);
        let mut model = open_tasks(&api);
        model.tick("t0");
        api.fail_changes = true;
        model.apply(run_task_command(&api, TaskCommand::Complete("t0".into())));
        assert!(!model.is_ticked("t0"));
        assert_eq!(model.open_count(), 1);
        assert!(model.error().is_some());
    }

    #[test]
    fn items_ticked_in_a_visit_join_resolved_today_when_the_person_leaves() {
        let mut api = FakeApi::new(&["A", "B"]);
        let resolved = |id: &str| ResolvedItem { id: id.into(), title: id.into(), ..Default::default() };
        api.resolved = Ok(vec![resolved("t0"), resolved("old")]);
        let mut model = open_tasks(&api);
        model.tick("t0");
        model.apply(run_task_command(&api, TaskCommand::Complete("t0".into())));
        let ids: Vec<_> = model.resolved_today().unwrap().iter().map(|r| r.id.clone()).collect();
        assert_eq!(ids, ["old"], "t0 waits until the visit ends");
        assert!(model.end_visit());
        let ids: Vec<_> = model.resolved_today().unwrap().iter().map(|r| r.id.clone()).collect();
        assert_eq!(ids, ["t0", "old"]);
        assert!(!model.end_visit(), "nothing was ticked since");
        assert_eq!(model.shown().len(), 1, "the crossed-out row is gone");
    }

    #[test]
    fn reopen_sends_the_route_and_the_new_item_takes_the_ticked_rows_place() {
        let api = FakeApi::new(&["A", "B"]);
        let mut model = open_tasks(&api);
        model.tick("t0");
        model.apply(run_task_command(&api, TaskCommand::Complete("t0".into())));
        api.calls.borrow_mut().clear();
        model.apply(run_task_command(&api, TaskCommand::Reopen("t0".into())));
        assert_eq!(*api.calls.borrow(), ["reopen t0", "list"]);
        assert!(!model.is_ticked("t0"));
        assert_eq!(model.open_count(), 2, "B and the reopened item");
        assert!(model.tasks().iter().any(|t| t.id == "t0-again"));
        assert_eq!(model.error(), None);
    }

    #[test]
    fn a_reopen_answer_shows_even_when_the_list_cannot_be_read() {
        let mut api = FakeApi::new(&["A"]);
        let mut model = open_tasks(&api);
        api.fail_read = true;
        model.apply(run_task_command(&api, TaskCommand::Reopen("t0".into())));
        assert!(model.tasks().iter().any(|t| t.id == "t0-again"));
    }

    #[test]
    fn a_host_without_reopen_says_so_and_the_row_stays_done() {
        let mut api = FakeApi::new(&["A"]);
        let mut model = open_tasks(&api);
        model.tick("t0");
        model.apply(run_task_command(&api, TaskCommand::Complete("t0".into())));
        api.reopen = Err(404);
        model.apply(run_task_command(&api, TaskCommand::Reopen("t0".into())));
        assert_eq!(model.error(), Some("The server needs the latest ironpet to reopen a task."));
        assert!(model.is_ticked("t0"));
        assert_eq!(model.open_count(), 0);
    }

    #[test]
    fn a_reopen_the_host_refuses_shows_the_hosts_error_and_the_row_stays_done() {
        let mut api = FakeApi::new(&["A"]);
        let mut model = open_tasks(&api);
        model.tick("t0");
        model.apply(run_task_command(&api, TaskCommand::Complete("t0".into())));
        api.reopen = Err(409);
        model.apply(run_task_command(&api, TaskCommand::Reopen("t0".into())));
        assert_eq!(model.error(), Some("This task can't be reopened any more."));
        assert!(model.is_ticked("t0"));
    }

    #[test]
    fn an_older_host_hides_needs_you_and_resolved_today_without_an_error() {
        let mut api = FakeApi::new(&["A"]);
        api.resolved = Err(404);
        api.needs_you = Err(404);
        let mut model = TasksModel::new();
        model.apply(run_task_command(&api, TaskCommand::Refresh));
        assert!(model.resolved_today().is_none());
        assert!(model.needs_you().is_none());
        assert_eq!(model.error(), None);
        assert_eq!(titles(&model), ["A"]);
    }

    #[test]
    fn a_failed_side_read_keeps_what_the_screen_had() {
        let mut api = FakeApi::new(&["A"]);
        let entry = NeedsYouEntry { id: "n1".into(), kind: "terminal".into(), title: "web-app".into(), ..Default::default() };
        api.needs_you = Ok(vec![entry]);
        let mut model = TasksModel::new();
        model.apply(run_task_command(&api, TaskCommand::Refresh));
        assert_eq!(model.needs_you().map(|r| r.len()), Some(1));
        assert!(model.on_server_computer());
        api.needs_you = Err(500);
        model.apply(run_task_command(&api, TaskCommand::Refresh));
        assert_eq!(model.needs_you().map(|r| r.len()), Some(1), "a 500 is not a missing route");
        assert_eq!(model.error(), None);
    }

    #[test]
    fn needs_you_is_hidden_when_nothing_waits() {
        let api = FakeApi::new(&["A"]);
        let model = open_tasks(&api);
        assert!(model.needs_you().is_none());
    }

    #[test]
    fn focus_asks_the_host_and_reads_the_list_again() {
        let api = FakeApi::new(&["A"]);
        let mut model = open_tasks(&api);
        model.apply(run_task_command(&api, TaskCommand::FocusNeedsYou("n1".into())));
        assert_eq!(*api.calls.borrow(), ["focus n1", "list"]);
    }

    #[test]
    fn a_due_change_sends_the_edit_with_the_items_own_fields() {
        let api = FakeApi::new(&["Call Sam"]);
        api.tasks.borrow_mut()[0].notes = "Q4".into();
        api.tasks.borrow_mut()[0].labels = vec!["work".into()];
        let mut model = open_tasks(&api);
        model.apply(run_task_command(&api, TaskCommand::SetDue("t0".into(), Some("2026-12-15".into()))));
        assert_eq!(*api.calls.borrow(), ["list", "edit t0 Call Sam", "list"]);
        let item = &model.tasks()[0];
        assert_eq!((item.title.as_str(), item.notes.as_str(), item.labels.len()), ("Call Sam", "Q4", 1));
        let gone = run_task_command(&api, TaskCommand::SetDue("zz".into(), None));
        assert_eq!(gone.change_error.as_deref(), Some("That task is no longer in the Inbox."));
    }

    #[test]
    fn the_short_form_needs_a_title_and_one_due_choice_that_a_second_click_clears() {
        let mut form = AddForm::default();
        assert!(!form.can_add());
        assert_eq!(form.to_new_task(0, 0), None, "a blank title sends nothing");
        form.title = "   ".into();
        assert_eq!(form.to_new_task(0, 0), None);
        form.title = " Book a room ".into();
        assert!(form.can_add());
        assert_eq!(form.due, None, "nothing is picked when the form opens");
        form.choose_due(DueChoice::Today);
        form.choose_due(DueChoice::Tomorrow);
        assert_eq!(form.due, Some(DueChoice::Tomorrow), "one choice at a time");
        form.choose_due(DueChoice::Tomorrow);
        assert_eq!(form.due, None, "a second click clears it");
    }

    #[test]
    fn add_task_sends_title_notes_the_due_day_and_labels() {
        // Sunday 2026-12-13 at noon UTC.
        let now = crate::inbox::epoch("2026-12-13T12:00:00Z").unwrap();
        let mut form = AddForm { title: "Book a room".into(), notes: " for the team day ".into(), ..Default::default() };
        form.choose_due(DueChoice::Tomorrow);
        form.add_labels("work, Work, team");
        let new = form.to_new_task(now, 0).unwrap();
        assert_eq!(new.due.as_deref(), Some("2026-12-14"));
        assert_eq!((new.title.as_str(), new.notes.as_str()), ("Book a room", "for the team day"));
        assert_eq!(new.labels, ["work", "team"]);
        let api = FakeApi::new(&[]);
        let mut model = TasksModel::new();
        model.apply(run_task_command(&api, TaskCommand::Add(new)));
        assert_eq!(*api.calls.borrow(), ["add Book a room | for the team day | Some(\"2026-12-14\") | work,team", "list"]);
        assert_eq!(model.tasks()[0].due.as_deref(), Some("2026-12-14"));
    }

    #[test]
    fn the_local_zone_decides_which_day_tomorrow_is() {
        let now = crate::inbox::epoch("2026-12-13T23:30:00Z").unwrap();
        assert_eq!(DueChoice::Tomorrow.day(now, 0), "2026-12-14");
        assert_eq!(DueChoice::Tomorrow.day(now, 7200), "2026-12-15");
        assert_eq!(DueChoice::Date("2026-12-20".into()).day(now, 0), "2026-12-20");
    }

    #[test]
    fn a_typed_day_must_be_a_real_date() {
        assert!(is_day("2026-12-31"));
        assert!(!is_day("2026-12-32"));
        assert!(!is_day("Friday"));
        assert!(!is_day("2026-1-5"));
        let form = AddForm { title: "x".into(), due: Some(DueChoice::Date("soon".into())), ..Default::default() };
        assert_eq!(form.to_new_task(0, 0).unwrap().due, None);
    }
}
