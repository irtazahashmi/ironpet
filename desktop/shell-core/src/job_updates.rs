//! "Speak job updates": a background job that starts while a spoken reply is being written says when it is done, failed or needs an
//! OK. The rules are the Mac's `SpokenMessageController.jobChanged`. A job reaches the desktop as an agent session whose id starts
//! with `job:`: the title is its `prompt`, the result its `summary` and the question or error its `detail`.

use std::collections::HashMap;

use crate::browse::AgentSession;

#[derive(Debug, Default)]
pub struct JobUpdates {
    /// The last state seen of each job that is followed.
    announced: HashMap<String, String>,
}

impl JobUpdates {
    pub fn new() -> Self {
        Self::default()
    }

    /// Looks at the agent sessions. `turn_running` is true while a spoken message is waiting for its reply: a job seen then is followed
    /// from now on, and a job seen only later is not. Returns the lines to say, in order.
    pub fn changed(&mut self, sessions: &[AgentSession], turn_running: bool, enabled: bool) -> Vec<String> {
        let mut lines = Vec::new();
        for session in sessions.iter().filter(|s| s.id.starts_with("job:")) {
            if !self.announced.contains_key(&session.id) && !turn_running {
                continue;
            }
            let previous = self.announced.insert(session.id.clone(), session.status.clone());
            if !enabled || previous.as_deref() == Some(session.status.as_str()) {
                continue;
            }
            if let Some(line) = update_for(session) {
                lines.push(line);
            }
        }
        lines
    }

    pub fn clear(&mut self) {
        self.announced.clear();
    }
}

/// The sentence for a finished, failed or waiting job, or `None` for a state that says nothing.
pub fn update_for(job: &AgentSession) -> Option<String> {
    let title = job.prompt.as_deref().map(str::trim).filter(|t| !t.is_empty()).unwrap_or("A job");
    match job.status.as_str() {
        "done" => Some(match job.summary.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
            Some(summary) => format!("{title} is done. {summary}"),
            None => format!("{title} is done."),
        }),
        "failed" => Some(match job.detail.as_deref().and_then(first_sentence) {
            Some(why) => format!("{title} didn't work. {why}"),
            None => format!("{title} didn't work."),
        }),
        "needsInput" | "waiting" => {
            let wants = job.detail.as_deref().map(|d| d.strip_prefix("Wants to: ").unwrap_or(d).trim()).filter(|d| !d.is_empty());
            let what = wants.map(|w| {
                let mut chars = w.chars();
                let first: String = chars.next().map(|c| c.to_lowercase().collect()).unwrap_or_default();
                format!(" to {first}{}", chars.as_str())
            });
            Some(format!("{title} needs your OK{}. Click Allow in its bubble.", what.unwrap_or_default()))
        }
        _ => None,
    }
}

fn first_sentence(text: &str) -> Option<String> {
    let text = text.trim();
    let end = text.find(['.', '!', '?', '\n']).map(|i| i + 1).unwrap_or(text.len());
    let sentence = text[..end].trim();
    (!sentence.is_empty()).then(|| sentence.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn job(id: &str, status: &str, summary: Option<&str>, detail: Option<&str>) -> AgentSession {
        AgentSession {
            id: id.into(),
            status: status.into(),
            prompt: Some("Update the changelog".into()),
            summary: summary.map(Into::into),
            detail: detail.map(Into::into),
            ..Default::default()
        }
    }

    #[test]
    fn a_job_that_starts_during_a_spoken_turn_says_when_it_is_done() {
        let mut updates = JobUpdates::new();
        assert!(updates.changed(&[job("job:1", "running", None, None)], true, true).is_empty());
        let lines = updates.changed(&[job("job:1", "done", Some("Two files changed."), None)], false, true);
        assert_eq!(lines, vec!["Update the changelog is done. Two files changed."]);
        assert!(updates.changed(&[job("job:1", "done", Some("Two files changed."), None)], false, true).is_empty(), "said once");
    }

    #[test]
    fn a_job_that_started_outside_a_spoken_turn_stays_quiet() {
        let mut updates = JobUpdates::new();
        assert!(updates.changed(&[job("job:2", "running", None, None)], false, true).is_empty());
        assert!(updates.changed(&[job("job:2", "done", Some("x"), None)], false, true).is_empty());
    }

    #[test]
    fn failures_and_approvals_have_the_macs_words() {
        assert_eq!(update_for(&job("job:3", "failed", None, Some("The build broke. See the log."))).unwrap(), "Update the changelog didn't work. The build broke.");
        assert_eq!(
            update_for(&job("job:3", "needsInput", None, Some("Wants to: Delete the old branch"))).unwrap(),
            "Update the changelog needs your OK to delete the old branch. Click Allow in its bubble."
        );
        assert_eq!(update_for(&job("job:3", "running", None, None)), None);
    }

    #[test]
    fn the_switch_off_says_nothing_and_other_sessions_are_not_jobs() {
        let mut updates = JobUpdates::new();
        updates.changed(&[job("job:4", "running", None, None)], true, false);
        assert!(updates.changed(&[job("job:4", "done", Some("x"), None)], true, false).is_empty());
        assert!(updates.changed(&[job("cursor:9", "done", Some("x"), None)], true, true).is_empty());
    }
}
