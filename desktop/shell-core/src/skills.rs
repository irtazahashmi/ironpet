//! Settings, General, Skills: the skills that ship with ironpet and their state on the server's computer, as the Mac's
//! Skills section lists them (`/v1/settings/skills`). The server installs, updates and removes them for the coding agents on
//! its own computer, so this works for a server on another computer too. No GUI code.

use std::collections::HashMap;

use serde::Deserialize;

use crate::pages::PagesHost;

pub const AUTO_LABEL: &str = "Install and update skills automatically";

/// One skill. `state` is `not_installed`, `outdated` or `installed`.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct SkillRow {
    pub name: String,
    #[serde(default)]
    pub summary: String,
    #[serde(default)]
    pub state: String,
    /// The agents it is installed for: names, and `Codex and others` when the real copy is current.
    #[serde(default)]
    pub installed_for: Vec<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct SkillsList {
    #[serde(default)]
    pub skills: Vec<SkillRow>,
    #[serde(default)]
    pub auto_update: bool,
    /// Only the answer of the switch: what went wrong, by skill name.
    #[serde(default)]
    pub problems: HashMap<String, Vec<String>>,
}

/// The answer of an install or a remove: the skill as it is now, and a line for each agent that failed or was skipped.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct SkillAnswer {
    pub skill: SkillRow,
    #[serde(default)]
    pub problems: Vec<String>,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct SkillsModel {
    /// `None` until read. `Ok(None)` is a server that has no skills routes. `Err` is why the read failed.
    pub list: Option<Result<Option<SkillsList>, String>>,
    /// Why the last action on a skill went wrong, by skill name. Cleared by the next action that works.
    pub problems: HashMap<String, String>,
    /// The skill an action is running for.
    pub busy: Option<String>,
    /// Why the switch could not be changed.
    pub note: Option<String>,
}

impl SkillsModel {
    pub fn load(&mut self, host: &dyn PagesHost) {
        self.list = Some(host.skills());
    }

    /// The rows, or none while unread, unreachable or too old.
    pub fn rows(&self) -> &[SkillRow] {
        match &self.list {
            Some(Ok(Some(list))) => &list.skills,
            _ => &[],
        }
    }

    pub fn auto_update(&self) -> bool {
        matches!(&self.list, Some(Ok(Some(list))) if list.auto_update)
    }

    /// The server has no skills routes, so the group shows only `too_old_text`.
    pub fn too_old(&self) -> bool {
        matches!(&self.list, Some(Ok(None)))
    }

    pub fn error(&self) -> Option<&str> {
        match &self.list {
            Some(Err(e)) => Some(e),
            _ => None,
        }
    }

    pub fn install(&mut self, host: &dyn PagesHost, name: &str) {
        self.busy = Some(name.to_string());
        match host.install_skill(name) {
            Ok(answer) => self.apply(name, answer),
            Err(e) => {
                self.problems.insert(name.to_string(), e);
            }
        }
        self.busy = None;
    }

    pub fn remove(&mut self, host: &dyn PagesHost, name: &str) {
        self.busy = Some(name.to_string());
        match host.remove_skill(name) {
            Ok(answer) => self.apply(name, answer),
            Err(e) => {
                self.problems.insert(name.to_string(), e);
            }
        }
        self.busy = None;
    }

    /// Turns the switch. When it goes on, the server installs the missing skills, and the answer says what went wrong.
    pub fn set_auto(&mut self, host: &dyn PagesHost, on: bool) {
        self.note = None;
        match host.set_skills_auto_update(on) {
            Ok(list) => {
                self.problems = list.problems.iter().filter(|(_, lines)| !lines.is_empty()).map(|(name, lines)| (name.clone(), lines.join("\n"))).collect();
                self.list = Some(Ok(Some(SkillsList { problems: HashMap::new(), ..list })));
            }
            Err(e) => self.note = Some(e),
        }
    }

    /// Puts the skill the server answered into the list, and keeps its problem lines under it until the next action.
    fn apply(&mut self, name: &str, answer: SkillAnswer) {
        if let Some(Ok(Some(list))) = &mut self.list {
            if let Some(row) = list.skills.iter_mut().find(|row| row.name == name) {
                *row = answer.skill;
            }
        }
        if answer.problems.is_empty() {
            self.problems.remove(name);
        } else {
            self.problems.insert(name.to_string(), answer.problems.join("\n"));
        }
    }

    pub fn is_busy(&self) -> bool {
        self.busy.is_some()
    }
}

/// The line under a skill's name, as the Mac words it.
pub fn status_text(row: &SkillRow) -> String {
    match row.state.as_str() {
        "outdated" => "Update available".into(),
        "installed" if row.installed_for.is_empty() => "Installed".into(),
        "installed" => format!("Installed for {}", row.installed_for.join(", ")),
        _ => "Not installed".into(),
    }
}

/// The first button: Update for an old copy, Reinstall for a current one, else Install.
pub fn primary_button(row: &SkillRow) -> &'static str {
    match row.state.as_str() {
        "outdated" => "Update",
        "installed" => "Reinstall",
        _ => "Install",
    }
}

/// Remove shows only for a skill that is installed somewhere.
pub fn can_remove(row: &SkillRow) -> bool {
    row.state == "outdated" || row.state == "installed"
}

pub fn needs_update(row: &SkillRow) -> bool {
    row.state == "outdated"
}

/// The note under the group: whose coding agents the skills go to.
pub fn footer(host_name: &str, same_computer: bool) -> String {
    if same_computer {
        "Installed for the coding agents on this computer.".into()
    } else {
        format!("Installed for the coding agents on {}.", display_name(host_name))
    }
}

/// What the group says instead of the rows when the server has no skills routes.
pub fn too_old_text(host_name: &str) -> String {
    format!("This server's ironpet is too old to manage skills from here. Update ironpet on {}.", display_name(host_name))
}

fn display_name(host_name: &str) -> &str {
    let name = host_name.trim();
    if name.is_empty() {
        "the server's computer"
    } else {
        name
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pages::fake::FakePages;

    fn row(name: &str, state: &str, installed_for: &[&str]) -> SkillRow {
        SkillRow { name: name.into(), summary: "Does a thing".into(), state: state.into(), installed_for: installed_for.iter().map(|s| s.to_string()).collect() }
    }

    fn loaded(rows: Vec<SkillRow>, auto: bool) -> SkillsModel {
        SkillsModel { list: Some(Ok(Some(SkillsList { skills: rows, auto_update: auto, problems: HashMap::new() }))), ..Default::default() }
    }

    #[test]
    fn each_state_has_the_text_and_buttons_of_the_mac() {
        let installed = row("a", "installed", &["Claude Code", "Codex and others"]);
        assert_eq!(status_text(&installed), "Installed for Claude Code, Codex and others");
        assert_eq!((primary_button(&installed), can_remove(&installed)), ("Reinstall", true));
        let old = row("a", "outdated", &[]);
        assert_eq!(status_text(&old), "Update available");
        assert_eq!((primary_button(&old), can_remove(&old), needs_update(&old)), ("Update", true, true));
        let none = row("a", "not_installed", &[]);
        assert_eq!(status_text(&none), "Not installed");
        assert_eq!((primary_button(&none), can_remove(&none)), ("Install", false));
        assert_eq!(status_text(&row("a", "installed", &[])), "Installed", "a folder of the user's own, which ironpet keeps");
    }

    #[test]
    fn the_footer_names_the_computer_the_server_runs_on() {
        assert_eq!(footer("Studio", false), "Installed for the coding agents on Studio.");
        assert_eq!(footer("Studio", true), "Installed for the coding agents on this computer.");
        assert_eq!(footer(" ", false), "Installed for the coding agents on the server's computer.");
        assert_eq!(too_old_text("Studio"), "This server's ironpet is too old to manage skills from here. Update ironpet on Studio.");
    }

    #[test]
    fn a_list_reads_from_the_servers_json() {
        let list: SkillsList = serde_json::from_str(
            r#"{"skills":[{"name":"ironpet-pets","summary":"Draw a pet","state":"installed","installed_for":["Claude Code"]}],"auto_update":true}"#,
        )
        .unwrap();
        assert_eq!(list.skills[0].installed_for, vec!["Claude Code"]);
        assert!(list.auto_update);
        let answer: SkillAnswer = serde_json::from_str(r#"{"skill":{"name":"a","state":"outdated"},"problems":["Cursor: x"]}"#).unwrap();
        assert_eq!(answer.problems, vec!["Cursor: x"]);
    }

    #[test]
    fn install_takes_the_answer_into_the_row_and_keeps_problem_text_until_the_next_success() {
        let host = FakePages::new();
        host.skill_answer.replace(SkillAnswer { skill: row("a", "installed", &["Claude Code"]), problems: vec!["Cursor: is a different skill with the same name".into()] });
        let mut model = loaded(vec![row("a", "not_installed", &[])], true);
        model.install(&host, "a");
        assert_eq!(model.rows()[0].state, "installed");
        assert_eq!(model.problems.get("a").map(String::as_str), Some("Cursor: is a different skill with the same name"));
        assert_eq!(host.calls.borrow().clone(), vec!["install_skill a"]);
        host.skill_answer.replace(SkillAnswer { skill: row("a", "installed", &["Claude Code", "Cursor"]), problems: vec![] });
        model.install(&host, "a");
        assert!(model.problems.is_empty(), "the next successful action clears it");
        assert!(!model.is_busy());
    }

    #[test]
    fn a_failed_call_shows_its_reason_under_the_row() {
        let host = FakePages::new();
        host.fail.replace(Some("The host is not reachable.".into()));
        let mut model = loaded(vec![row("a", "outdated", &[])], false);
        model.install(&host, "a");
        assert_eq!(model.problems.get("a").map(String::as_str), Some("The host is not reachable."));
        assert_eq!(model.rows()[0].state, "outdated");
    }

    #[test]
    fn remove_shows_not_installed() {
        let host = FakePages::new();
        host.skill_answer.replace(SkillAnswer { skill: row("a", "not_installed", &[]), problems: vec![] });
        let mut model = loaded(vec![row("a", "installed", &["Claude Code"])], true);
        model.remove(&host, "a");
        assert_eq!(status_text(&model.rows()[0]), "Not installed");
        assert_eq!(host.calls.borrow().clone(), vec!["remove_skill a"]);
    }

    #[test]
    fn the_switch_replaces_the_list_and_the_problems() {
        let host = FakePages::new();
        host.skills.replace(Some(SkillsList {
            skills: vec![row("a", "installed", &["Claude Code"])],
            auto_update: true,
            problems: HashMap::from([("a".to_string(), vec!["Cursor: no".to_string(), "Zed: no".to_string()])]),
        }));
        let mut model = loaded(vec![row("a", "not_installed", &[])], false);
        model.problems.insert("old".into(), "stale".into());
        model.set_auto(&host, true);
        assert!(model.auto_update());
        assert_eq!(model.rows()[0].state, "installed");
        assert_eq!(model.problems.get("a").map(String::as_str), Some("Cursor: no\nZed: no"));
        assert!(!model.problems.contains_key("old"));
        assert_eq!(host.calls.borrow().clone(), vec!["set_skills_auto_update true"]);
    }

    #[test]
    fn an_older_server_has_no_rows_and_a_failed_read_says_why() {
        let host = FakePages::new();
        let mut model = SkillsModel::default();
        model.load(&host);
        assert!(model.too_old());
        assert!(model.rows().is_empty() && !model.auto_update());
        host.fail.replace(Some("offline".into()));
        model.load(&host);
        assert_eq!(model.error(), Some("offline"));
        assert!(!model.too_old());
    }
}
