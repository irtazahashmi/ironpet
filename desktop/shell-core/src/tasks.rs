//! The tasks screen's model: the host's inbox items, and the calls that change them.

use crate::client::{Client, ClientError};
use crate::models::Task;

/// What the tasks screen does against the host. `Client` implements it, and a test implements it with a fake.
pub trait TasksApi {
    fn tasks(&self) -> Result<Vec<Task>, ClientError>;
    fn add_task(&self, title: &str) -> Result<(), ClientError>;
    fn complete_task(&self, id: &str) -> Result<(), ClientError>;
    fn delete_task(&self, id: &str) -> Result<(), ClientError>;
}

impl TasksApi for Client {
    fn tasks(&self) -> Result<Vec<Task>, ClientError> {
        Client::tasks(self)
    }
    fn add_task(&self, title: &str) -> Result<(), ClientError> {
        Client::add_task(self, title)
    }
    fn complete_task(&self, id: &str) -> Result<(), ClientError> {
        Client::complete_task(self, id)
    }
    fn delete_task(&self, id: &str) -> Result<(), ClientError> {
        Client::delete_task(self, id)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TaskCommand {
    Refresh,
    Add(String),
    Complete(String),
    Delete(String),
}

/// Runs one command and reads the list again, so the screen always shows what the host holds. A failed change still reads the list.
/// The error is the text the screen shows.
pub fn run_task_command(api: &dyn TasksApi, command: TaskCommand) -> TasksOutcome {
    let failure = match command {
        TaskCommand::Refresh => None,
        TaskCommand::Add(title) => api.add_task(&title).err(),
        TaskCommand::Complete(id) => api.complete_task(&id).err(),
        TaskCommand::Delete(id) => api.delete_task(&id).err(),
    };
    TasksOutcome {
        tasks: api.tasks().map_err(|e| e.to_string()),
        change_error: failure.map(|e| e.to_string()),
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TasksOutcome {
    pub tasks: Result<Vec<Task>, String>,
    pub change_error: Option<String>,
}

/// What the tasks window draws from.
#[derive(Debug, Default)]
pub struct TasksModel {
    tasks: Vec<Task>,
    loaded: bool,
    error: Option<String>,
}

impl TasksModel {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn apply(&mut self, outcome: TasksOutcome) {
        self.error = outcome.change_error;
        match outcome.tasks {
            Ok(tasks) => {
                self.tasks = tasks;
                self.loaded = true;
            }
            // Keep the list on screen when only the read failed, and say why.
            Err(e) => self.error = self.error.take().or(Some(e)),
        }
    }

    /// The title to send for a typed draft, or `None` when it is blank. The host would refuse an empty title.
    pub fn title_to_add(draft: &str) -> Option<String> {
        let title = draft.trim();
        (!title.is_empty()).then(|| title.to_string())
    }

    pub fn tasks(&self) -> &[Task] {
        &self.tasks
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
        parts.join(" · ")
    }
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;

    use super::*;

    /// An inbox in memory that records every call in order.
    struct FakeApi {
        tasks: RefCell<Vec<Task>>,
        calls: RefCell<Vec<String>>,
        fail_changes: bool,
        fail_read: bool,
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

    fn task(id: &str, title: &str) -> Task {
        Task {
            id: id.into(),
            title: title.into(),
            due: None,
            notes: String::new(),
            labels: vec![],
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
        fn add_task(&self, title: &str) -> Result<(), ClientError> {
            self.change(format!("add {title}"))?;
            let id = format!("n{}", self.tasks.borrow().len());
            self.tasks.borrow_mut().push(task(&id, title));
            Ok(())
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
        model.apply(run_task_command(&api, TaskCommand::Add("Buy milk".into())));
        assert_eq!(titles(&model), ["Call Sam", "Buy milk"]);
        assert_eq!(*api.calls.borrow(), ["add Buy milk", "list"]);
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
}
