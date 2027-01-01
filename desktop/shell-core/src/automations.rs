//! The automations screen's model: the host's automations with their schedule and state, and pause and resume.

use crate::client::{Client, ClientError};
use std::collections::HashMap;

use crate::inbox;
use crate::models::{Automation, AutomationLog};

/// What the automations screen does against the host. `Client` implements it, and a test implements it with a fake.
pub trait AutomationsApi {
    fn automations(&self) -> Result<Vec<Automation>, ClientError>;
    fn set_automation_enabled(&self, id: &str, enabled: bool) -> Result<(), ClientError>;
    fn run_automation_now(&self, id: &str) -> Result<(), ClientError>;
    fn automation_log(&self, id: &str) -> Result<Vec<AutomationLog>, ClientError>;
    /// Approve and Reject answer the app on the server's own computer and any paired desktop app. A watch gets a refusal.
    fn approve_automation(&self, id: &str) -> Result<(), ClientError>;
    fn reject_automation(&self, id: &str) -> Result<(), ClientError>;
    /// Whether this app runs on the server's own computer or the server says it has full control, so the screen may offer Approve and Reject.
    fn on_server_computer(&self) -> bool;
}

impl AutomationsApi for Client {
    fn automations(&self) -> Result<Vec<Automation>, ClientError> {
        Client::automations(self)
    }
    fn set_automation_enabled(&self, id: &str, enabled: bool) -> Result<(), ClientError> {
        Client::set_automation_enabled(self, id, enabled)
    }
    fn run_automation_now(&self, id: &str) -> Result<(), ClientError> {
        Client::run_automation_now(self, id)
    }
    fn automation_log(&self, id: &str) -> Result<Vec<AutomationLog>, ClientError> {
        Client::automation_log(self, id)
    }
    fn approve_automation(&self, id: &str) -> Result<(), ClientError> {
        Client::approve_automation(self, id)
    }
    fn reject_automation(&self, id: &str) -> Result<(), ClientError> {
        Client::reject_automation(self, id)
    }
    fn on_server_computer(&self) -> bool {
        self.device_me().map(|me| me.may_act()).unwrap_or(false)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AutomationCommand {
    Refresh,
    SetEnabled { id: String, enabled: bool },
    RunNow(String),
    /// The person pressed Approve on an automation that waits.
    Approve(String),
    /// The person pressed Reject on an automation that waits. The host turns it off.
    Reject(String),
    /// Reads one automation's log, for the detail view.
    Logs(String),
}

#[derive(Debug, Clone, PartialEq)]
pub struct AutomationsOutcome {
    pub automations: Result<Vec<Automation>, String>,
    pub change_error: Option<String>,
    /// The log a `Logs` command read, with the automation it belongs to.
    pub log: Option<(String, Result<Vec<AutomationLog>, String>)>,
    /// This app is on the server's own computer or the server says it has full control, so a waiting automation shows Approve and Reject.
    pub on_server_computer: bool,
}

/// Runs one command and reads the list again. A failed change still reads the list.
pub fn run_automation_command(
    api: &dyn AutomationsApi,
    command: AutomationCommand,
) -> AutomationsOutcome {
    let mut log = None;
    let failure = match command {
        AutomationCommand::Refresh => None,
        AutomationCommand::SetEnabled { id, enabled } => {
            api.set_automation_enabled(&id, enabled).err()
        }
        AutomationCommand::RunNow(id) => api.run_automation_now(&id).err(),
        AutomationCommand::Approve(id) => api.approve_automation(&id).err(),
        AutomationCommand::Reject(id) => api.reject_automation(&id).err(),
        AutomationCommand::Logs(id) => {
            let entries = api.automation_log(&id).map_err(|e| e.to_string());
            log = Some((id, entries));
            None
        }
    };
    let automations = api.automations().map_err(|e| e.to_string());
    // Only a list with an automation that waits needs to know where the server is, so the other reads make no extra request.
    let waiting = automations.as_ref().is_ok_and(|list| list.iter().any(|a| a.approval.as_deref() == Some("pending")));
    AutomationsOutcome {
        automations,
        change_error: failure.map(|e| e.to_string()),
        log,
        on_server_computer: waiting && api.on_server_computer(),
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
    /// The switch is on: the automation is enabled and waits for nothing.
    pub enabled: bool,
    /// Approve and Reject are on the row: it waits for approval and this app is on the server's own computer.
    pub decide: bool,
    /// "Commands run on <name>" when the automation's shell commands run on a paired desktop app.
    pub commands_on: Option<String>,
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
        enabled: automation.enabled && automation.approval.is_none(),
        decide: false,
        commands_on: automation
            .device_name
            .as_deref()
            .or(automation.device.as_deref())
            .map(|name| format!("Commands run on {name}")),
    }
}

/// `row` for an app that may answer an approval: a waiting row has Approve and Reject, and its state line no longer sends the person
/// to the host.
pub fn row_for(automation: &Automation, on_server_computer: bool) -> AutomationRow {
    let mut row = row(automation);
    if on_server_computer && automation.approval.as_deref() == Some("pending") {
        row.decide = true;
        row.state = "Waiting for your approval".into();
    }
    row
}

/// The line under a name, as the Mac words it: the schedule, then the next run as a relative time. A schedule that counts keyboard
/// time only runs after the idle time passes, so its next run is "after about" the time left. A paused automation, or one that waits
/// for approval, has no next run. The computer it runs on is drawn after this line, with an icon.
pub fn meta_line(row: &AutomationRow, next_run: Option<&str>, now: i64) -> String {
    let mut parts = vec![row.schedule.clone()];
    if row.state == "Active" {
        if let Some(until) = next_run.and_then(|n| inbox::until(n, now)) {
            let about = if row.schedule.contains("keyboard time") { "after about " } else { "" };
            parts.push(format!("next {about}{until}"));
        }
    } else {
        parts.push(row.state.to_lowercase());
    }
    parts.join(" \u{b7} ")
}

/// What the automations window draws from.
#[derive(Debug, Default)]
pub struct AutomationsModel {
    automations: Vec<Automation>,
    loaded: bool,
    error: Option<String>,
    logs: HashMap<String, Result<Vec<AutomationLog>, String>>,
    on_server_computer: bool,
}

impl AutomationsModel {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn apply(&mut self, outcome: AutomationsOutcome) {
        self.error = outcome.change_error;
        self.on_server_computer = outcome.on_server_computer;
        if let Some((id, entries)) = outcome.log {
            self.logs.insert(id, entries);
        }
        match outcome.automations {
            Ok(list) => {
                self.automations = list;
                self.loaded = true;
            }
            Err(e) => self.error = self.error.take().or(Some(e)),
        }
    }

    pub fn rows(&self) -> Vec<AutomationRow> {
        self.automations.iter().map(|a| row_for(a, self.on_server_computer)).collect()
    }

    /// The rows whose name or schedule contains the search text, without regard to case.
    pub fn rows_matching(&self, query: &str) -> Vec<AutomationRow> {
        let query = query.trim().to_lowercase();
        self.automations
            .iter()
            .filter(|a| {
                query.is_empty()
                    || a.name.to_lowercase().contains(&query)
                    || a.trigger.to_lowercase().contains(&query)
            })
            .map(|a| row_for(a, self.on_server_computer))
            .collect()
    }

    /// The next run of each automation, in the order of `rows`, for the line under its name.
    /// The automation as the host listed it.
    pub fn automation(&self, id: &str) -> Option<&Automation> {
        self.automations.iter().find(|a| a.id == id)
    }

    pub fn next_run(&self, id: &str) -> Option<&str> {
        self.automations.iter().find(|a| a.id == id)?.next_run.as_deref()
    }

    /// What the last `Logs` command read for an automation. None until it was asked for.
    pub fn log(&self, id: &str) -> Option<&Result<Vec<AutomationLog>, String>> {
        self.logs.get(id)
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
            action: String::new(),
            created_by: String::new(),
            device: None,
            device_name: None,
        }
    }

    #[test]
    fn a_row_says_where_the_commands_run() {
        let plain = row(&automation("a", true));
        assert_eq!(plain.commands_on, None);
        let named = Automation { device: Some("dev-1".into()), device_name: Some("Office PC".into()), ..automation("a", true) };
        assert_eq!(row(&named).commands_on.as_deref(), Some("Commands run on Office PC"));
        let unnamed = Automation { device: Some("dev-1".into()), ..automation("a", true) };
        assert_eq!(row(&unnamed).commands_on.as_deref(), Some("Commands run on dev-1"));
        let wire: Automation = serde_json::from_str(r#"{"id":"a","name":"A","device":"dev-1","device_name":"Office PC"}"#).unwrap();
        assert_eq!(wire.device_name.as_deref(), Some("Office PC"));
    }

    struct FakeApi {
        list: RefCell<Vec<Automation>>,
        calls: RefCell<Vec<String>>,
        fail: bool,
        local: bool,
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
        fn run_automation_now(&self, id: &str) -> Result<(), ClientError> {
            self.calls.borrow_mut().push(format!("run {id}"));
            Ok(())
        }
        fn approve_automation(&self, id: &str) -> Result<(), ClientError> {
            self.calls.borrow_mut().push(format!("approve {id}"));
            for a in self.list.borrow_mut().iter_mut().filter(|a| a.id == id) {
                a.approval = None;
            }
            Ok(())
        }
        fn reject_automation(&self, id: &str) -> Result<(), ClientError> {
            self.calls.borrow_mut().push(format!("reject {id}"));
            for a in self.list.borrow_mut().iter_mut().filter(|a| a.id == id) {
                a.approval = Some("rejected".into());
                a.enabled = false;
            }
            Ok(())
        }
        fn on_server_computer(&self) -> bool {
            self.calls.borrow_mut().push("where".into());
            self.local
        }
        fn automation_log(&self, id: &str) -> Result<Vec<AutomationLog>, ClientError> {
            self.calls.borrow_mut().push(format!("log {id}"));
            Ok(vec![AutomationLog {
                id: 1,
                outcome: "failed".into(),
                summary: "could not reach the host".into(),
                ..Default::default()
            }])
        }
    }

    fn fake(fail: bool) -> FakeApi {
        FakeApi {
            list: RefCell::new(vec![automation("a1", true), automation("a2", false)]),
            calls: RefCell::new(Vec::new()),
            fail,
            local: false,
        }
    }

    fn waiting_fake(local: bool) -> FakeApi {
        let mut waiting = automation("w1", true);
        waiting.approval = Some("pending".into());
        FakeApi { list: RefCell::new(vec![automation("a1", true), waiting]), calls: RefCell::new(Vec::new()), fail: false, local }
    }

    #[test]
    fn a_waiting_row_has_approve_and_reject_on_the_server_computer_or_when_the_server_says_full_control() {
        let mut model = AutomationsModel::new();
        model.apply(run_automation_command(&waiting_fake(true), AutomationCommand::Refresh));
        let rows = model.rows();
        assert!(!rows[0].decide);
        assert!(rows[1].decide);
        assert_eq!(rows[1].state, "Waiting for your approval");
        let mut elsewhere = AutomationsModel::new();
        elsewhere.apply(run_automation_command(&waiting_fake(false), AutomationCommand::Refresh));
        assert!(!elsewhere.rows()[1].decide);
        assert_eq!(elsewhere.rows()[1].state, "Waiting for approval on the host");
    }

    #[test]
    fn approve_and_reject_send_the_call_and_read_the_list_again() {
        let api = waiting_fake(true);
        let mut model = AutomationsModel::new();
        model.apply(run_automation_command(&api, AutomationCommand::Approve("w1".into())));
        assert_eq!(api.calls.borrow()[0], "approve w1");
        assert!(!model.rows()[1].decide);
        assert_eq!(model.rows()[1].state, "Active");
        let api = waiting_fake(true);
        model.apply(run_automation_command(&api, AutomationCommand::Reject("w1".into())));
        assert_eq!(api.calls.borrow()[0], "reject w1");
        assert_eq!(model.rows()[1].state, "Rejected on the host");
    }

    #[test]
    fn a_list_with_nothing_waiting_does_not_ask_where_the_server_is() {
        let api = fake(false);
        run_automation_command(&api, AutomationCommand::Refresh);
        assert!(!api.calls.borrow().contains(&"where".to_string()));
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
        assert!(rows[0].enabled && !rows[1].enabled);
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

    #[test]
    fn the_meta_line_gives_schedule_and_relative_next_run() {
        let now = inbox::epoch("2026-12-13T08:00:00Z").unwrap();
        let a = automation("a1", true);
        let r = row(&a);
        assert_eq!(
            meta_line(&r, a.next_run.as_deref(), now),
            "daily at 09:00 · next in 1 hr."
        );
        let mut idle = r.clone();
        idle.schedule = "every 45 min (keyboard time)".into();
        assert_eq!(
            meta_line(&idle, a.next_run.as_deref(), now),
            "every 45 min (keyboard time) · next after about in 1 hr."
        );
        let paused = automation("a2", false);
        assert_eq!(
            meta_line(&row(&paused), paused.next_run.as_deref(), now),
            "daily at 09:00 · paused"
        );
    }

    #[test]
    fn search_matches_name_or_schedule_without_regard_to_case() {
        let mut model = AutomationsModel::new();
        model.apply(run_automation_command(&fake(false), AutomationCommand::Refresh));
        assert_eq!(model.rows_matching("JOB A2").len(), 1);
        assert_eq!(model.rows_matching("daily").len(), 2);
        assert_eq!(model.rows_matching("  ").len(), 2);
        assert!(model.rows_matching("weekly").is_empty());
    }

    #[test]
    fn a_log_read_is_kept_for_its_automation_and_run_now_reaches_the_host() {
        let api = fake(false);
        let mut model = AutomationsModel::new();
        assert!(model.log("a1").is_none());
        model.apply(run_automation_command(&api, AutomationCommand::Logs("a1".into())));
        let log = model.log("a1").unwrap().as_ref().unwrap();
        assert_eq!(log[0].summary, "could not reach the host");
        assert!(model.log("a2").is_none());
        model.apply(run_automation_command(&api, AutomationCommand::RunNow("a2".into())));
        assert_eq!(*api.calls.borrow(), ["log a1", "list", "run a2", "list"]);
    }
}
