//! The automations screen's model: the host's automations with their schedule and state, and pause and resume.

use crate::client::{Client, ClientError};
use crate::models::Automation;

/// What the automations screen does against the host. `Client` implements it, and a test implements it with a fake.
pub trait AutomationsApi {
    fn automations(&self) -> Result<Vec<Automation>, ClientError>;
    fn set_automation_enabled(&self, id: &str, enabled: bool) -> Result<(), ClientError>;
}

impl AutomationsApi for Client {
    fn automations(&self) -> Result<Vec<Automation>, ClientError> {
        Client::automations(self)
    }
    fn set_automation_enabled(&self, id: &str, enabled: bool) -> Result<(), ClientError> {
        Client::set_automation_enabled(self, id, enabled)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AutomationCommand {
    Refresh,
    SetEnabled { id: String, enabled: bool },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AutomationsOutcome {
    pub automations: Result<Vec<Automation>, String>,
    pub change_error: Option<String>,
}

/// Runs one command and reads the list again. A failed change still reads the list.
pub fn run_automation_command(
    api: &dyn AutomationsApi,
    command: AutomationCommand,
) -> AutomationsOutcome {
    let failure = match command {
        AutomationCommand::Refresh => None,
        AutomationCommand::SetEnabled { id, enabled } => {
            api.set_automation_enabled(&id, enabled).err()
        }
    };
    AutomationsOutcome {
        automations: api.automations().map_err(|e| e.to_string()),
        change_error: failure.map(|e| e.to_string()),
    }
}

/// The button on an automation's row: its label and the state it sets.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RowAction {
    pub label: &'static str,
    pub set_enabled: bool,
}

/// One row of the screen, as text.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AutomationRow {
    pub id: String,
    pub name: String,
    /// The schedule, as the host words it.
    pub schedule: String,
    /// `Active`, `Paused` or a line about waiting for approval.
    pub state: String,
    /// The last run and the next one, when the host sent them.
    pub runs: String,
    /// `None` while the host waits for the user to approve the automation. Only the host can answer that.
    pub action: Option<RowAction>,
}

pub fn row(automation: &Automation) -> AutomationRow {
    let state = match automation.approval.as_deref() {
        Some("pending") => "Waiting for approval on the host".to_string(),
        Some(_) => "Rejected on the host".to_string(),
        None if automation.enabled => "Active".to_string(),
        None => "Paused".to_string(),
    };
    let action = match (automation.approval.as_deref(), automation.enabled) {
        (Some(_), _) => None,
        (None, true) => Some(RowAction {
            label: "Pause",
            set_enabled: false,
        }),
        (None, false) => Some(RowAction {
            label: "Resume",
            set_enabled: true,
        }),
    };
    let mut runs = Vec::new();
    if let Some(last) = &automation.last_run {
        runs.push(format!("Last run: {}", last.outcome));
    }
    if let (true, Some(next)) = (
        automation.enabled && automation.approval.is_none(),
        automation.next_run.as_deref(),
    ) {
        // The host writes UTC with a trailing Z. Say so, because the time would otherwise read as local.
        let utc = if next.ends_with('Z') { " UTC" } else { "" };
        runs.push(format!(
            "Next: {}{utc}",
            next.replace('T', " ").trim_end_matches('Z')
        ));
    }
    AutomationRow {
        id: automation.id.clone(),
        name: automation.name.clone(),
        schedule: automation.trigger.clone(),
        state,
        runs: runs.join(" · "),
        action,
    }
}

/// What the automations window draws from.
#[derive(Debug, Default)]
pub struct AutomationsModel {
    automations: Vec<Automation>,
    loaded: bool,
    error: Option<String>,
}

impl AutomationsModel {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn apply(&mut self, outcome: AutomationsOutcome) {
        self.error = outcome.change_error;
        match outcome.automations {
            Ok(list) => {
                self.automations = list;
                self.loaded = true;
            }
            Err(e) => self.error = self.error.take().or(Some(e)),
        }
    }

    pub fn rows(&self) -> Vec<AutomationRow> {
        self.automations.iter().map(row).collect()
    }

    pub fn loaded(&self) -> bool {
        self.loaded
    }

    pub fn error(&self) -> Option<&str> {
        self.error.as_deref()
    }
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;

    use super::*;
    use crate::models::AutomationRun;

    fn automation(id: &str, enabled: bool) -> Automation {
        Automation {
            id: id.into(),
            name: format!("Job {id}"),
            enabled,
            trigger: "daily at 09:00".into(),
            next_run: Some("2026-12-13T09:00:00Z".into()),
            last_run: Some(AutomationRun {
                outcome: "ok".into(),
            }),
            approval: None,
        }
    }

    struct FakeApi {
        list: RefCell<Vec<Automation>>,
        calls: RefCell<Vec<String>>,
        fail: bool,
    }

    impl AutomationsApi for FakeApi {
        fn automations(&self) -> Result<Vec<Automation>, ClientError> {
            self.calls.borrow_mut().push("list".into());
            Ok(self.list.borrow().clone())
        }
        fn set_automation_enabled(&self, id: &str, enabled: bool) -> Result<(), ClientError> {
            self.calls.borrow_mut().push(format!("set {id} {enabled}"));
            if self.fail {
                return Err(ClientError::Api {
                    status: 409,
                    code: "conflict".into(),
                    message: "waiting for approval".into(),
                    retry_after: None,
                });
            }
            for a in self.list.borrow_mut().iter_mut().filter(|a| a.id == id) {
                a.enabled = enabled;
            }
            Ok(())
        }
    }

    fn fake(fail: bool) -> FakeApi {
        FakeApi {
            list: RefCell::new(vec![automation("a1", true), automation("a2", false)]),
            calls: RefCell::new(Vec::new()),
            fail,
        }
    }

    #[test]
    fn rows_show_schedule_state_and_runs() {
        let mut model = AutomationsModel::new();
        model.apply(run_automation_command(
            &fake(false),
            AutomationCommand::Refresh,
        ));
        let rows = model.rows();
        assert_eq!(rows[0].name, "Job a1");
        assert_eq!(rows[0].schedule, "daily at 09:00");
        assert_eq!(rows[0].state, "Active");
        assert_eq!(rows[0].runs, "Last run: ok · Next: 2026-12-13 09:00:00 UTC");
        assert_eq!(rows[1].state, "Paused");
        assert_eq!(rows[1].runs, "Last run: ok", "a paused job has no next run");
    }

    #[test]
    fn the_button_flips_the_state() {
        let mut model = AutomationsModel::new();
        model.apply(run_automation_command(
            &fake(false),
            AutomationCommand::Refresh,
        ));
        let rows = model.rows();
        assert_eq!(
            rows[0].action,
            Some(RowAction {
                label: "Pause",
                set_enabled: false
            })
        );
        assert_eq!(
            rows[1].action,
            Some(RowAction {
                label: "Resume",
                set_enabled: true
            })
        );
    }

    #[test]
    fn pause_and_resume_go_to_the_host_and_the_list_follows() {
        let api = fake(false);
        let mut model = AutomationsModel::new();
        model.apply(run_automation_command(
            &api,
            AutomationCommand::SetEnabled {
                id: "a1".into(),
                enabled: false,
            },
        ));
        assert_eq!(model.rows()[0].state, "Paused");
        model.apply(run_automation_command(
            &api,
            AutomationCommand::SetEnabled {
                id: "a1".into(),
                enabled: true,
            },
        ));
        assert_eq!(model.rows()[0].state, "Active");
        assert_eq!(
            *api.calls.borrow(),
            ["set a1 false", "list", "set a1 true", "list"]
        );
    }

    #[test]
    fn an_automation_waiting_for_approval_has_no_button() {
        let mut a = automation("a3", true);
        a.approval = Some("pending".into());
        let r = row(&a);
        assert_eq!(r.state, "Waiting for approval on the host");
        assert_eq!(r.action, None);
        assert_eq!(r.runs, "Last run: ok", "it will not run before approval");
        a.approval = Some("rejected".into());
        assert_eq!(row(&a).state, "Rejected on the host");
    }

    #[test]
    fn a_refused_change_shows_the_hosts_message() {
        let api = fake(true);
        let mut model = AutomationsModel::new();
        model.apply(run_automation_command(
            &api,
            AutomationCommand::SetEnabled {
                id: "a1".into(),
                enabled: false,
            },
        ));
        assert_eq!(
            model.error(),
            Some("the host answered 409: waiting for approval")
        );
        assert_eq!(model.rows()[0].state, "Active");
    }
}
