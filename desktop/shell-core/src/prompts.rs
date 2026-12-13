//! Settings, Prompts: the prompts ironpet sends to agents on its own, each with its text, a Reset to default and, when the default changed
//! under the person's edit, the lines that changed and a choice. The host holds the rules (`GET /v1/prompts`). No GUI code.

use serde::Deserialize;

use crate::pages::PagesHost;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PromptState {
    /// The text is the default.
    #[default]
    Standard,
    /// The person changed the text.
    Edited,
    /// The person changed the text and the default changed in an update.
    Updated,
}

impl PromptState {
    /// The badge in the list of prompts. A prompt that is the default has none.
    pub fn badge(self) -> Option<&'static str> {
        match self {
            Self::Standard => None,
            Self::Edited => Some("Edited"),
            Self::Updated => Some("Newer default"),
        }
    }

    /// The line under the editor, as the Mac words it.
    pub fn label(self) -> &'static str {
        match self {
            Self::Standard => "Default",
            Self::Edited => "Edited",
            Self::Updated => "Edited. A newer default is available.",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct PromptUpdate {
    #[serde(default)]
    pub previous: String,
    #[serde(default)]
    pub current: String,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct Prompt {
    pub id: String,
    pub title: String,
    /// The words in braces that each run fills in, without the braces.
    #[serde(default)]
    pub placeholders: Vec<String>,
    /// The text in use.
    #[serde(default)]
    pub text: String,
    /// The text the app ships.
    #[serde(default)]
    pub default_text: String,
    #[serde(default)]
    pub state: PromptState,
    pub update: Option<PromptUpdate>,
}

#[derive(Debug, Deserialize)]
pub struct PromptList {
    #[serde(default)]
    pub prompts: Vec<Prompt>,
}

/// One line of the difference between the old default and the new one.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LineChange {
    pub removed: bool,
    pub line: String,
}

impl LineChange {
    /// "- line" or "+ line", as the Mac draws it.
    pub fn text(&self) -> String {
        format!("{} {}", if self.removed { "\u{2212}" } else { "+" }, self.line)
    }
}

/// The lines that differ between `old` and `new`: in each stretch that changed, the removed lines and then the lines that replace them.
pub fn diff(old: &str, new: &str) -> Vec<LineChange> {
    let a: Vec<&str> = old.split('\n').collect();
    let b: Vec<&str> = new.split('\n').collect();
    // Longest common subsequence of lines.
    let mut table = vec![vec![0usize; b.len() + 1]; a.len() + 1];
    for i in (0..a.len()).rev() {
        for j in (0..b.len()).rev() {
            table[i][j] = if a[i] == b[j] {
                table[i + 1][j + 1] + 1
            } else {
                table[i + 1][j].max(table[i][j + 1])
            };
        }
    }
    let mut changes = Vec::new();
    let (mut i, mut j) = (0, 0);
    let (mut removed, mut added): (Vec<&str>, Vec<&str>) = (Vec::new(), Vec::new());
    let flush = |removed: &mut Vec<&str>, added: &mut Vec<&str>, changes: &mut Vec<LineChange>| {
        changes.extend(removed.drain(..).map(|line| LineChange {
            removed: true,
            line: line.to_string(),
        }));
        changes.extend(added.drain(..).map(|line| LineChange {
            removed: false,
            line: line.to_string(),
        }));
    };
    while i < a.len() || j < b.len() {
        if i < a.len() && j < b.len() && a[i] == b[j] {
            flush(&mut removed, &mut added, &mut changes);
            i += 1;
            j += 1;
        } else if j < b.len() && (i == a.len() || table[i][j + 1] >= table[i + 1][j]) {
            added.push(b[j]);
            j += 1;
        } else {
            removed.push(a[i]);
            i += 1;
        }
    }
    flush(&mut removed, &mut added, &mut changes);
    changes
}

/// The prompts the host lists, the one open in the editor, and the last refusal.
#[derive(Debug, Clone, Default)]
pub struct PromptsModel {
    prompts: Vec<Prompt>,
    selected: Option<String>,
    message: Option<String>,
    loaded: bool,
}

impl PromptsModel {
    pub fn new() -> Self {
        Self::default()
    }

    /// A model filled with prompts, for previews.
    pub fn with_prompts(prompts: Vec<Prompt>) -> Self {
        let selected = prompts.first().map(|p| p.id.clone());
        Self {
            prompts,
            selected,
            message: None,
            loaded: true,
        }
    }

    pub fn prompts(&self) -> &[Prompt] {
        &self.prompts
    }

    pub fn loaded(&self) -> bool {
        self.loaded
    }

    pub fn message(&self) -> Option<&str> {
        self.message.as_deref()
    }

    pub fn selected(&self) -> Option<&str> {
        self.selected.as_deref()
    }

    pub fn current(&self) -> Option<&Prompt> {
        self.prompts
            .iter()
            .find(|p| Some(&p.id) == self.selected.as_ref())
    }

    /// The text that the editor starts from.
    pub fn current_text(&self) -> &str {
        self.current().map_or("", |p| p.text.as_str())
    }

    /// The editor holds text that was not saved.
    pub fn has_unsaved_edit(&self, draft: &str) -> bool {
        draft != self.current_text()
    }

    /// Reset to default is for a prompt that is not the default, or an edit that was not saved yet.
    pub fn can_reset(&self, draft: &str) -> bool {
        let standard = self.current().is_some_and(|p| p.state == PromptState::Standard);
        !(standard && !self.has_unsaved_edit(draft))
    }

    /// The changed lines of a waiting update.
    pub fn changes(&self) -> Vec<LineChange> {
        self.current()
            .and_then(|p| p.update.as_ref())
            .map(|u| diff(&u.previous, &u.current))
            .unwrap_or_default()
    }

    pub fn load(&mut self, host: &dyn PagesHost) {
        match host.prompts() {
            Ok(prompts) => {
                self.prompts = prompts;
                self.loaded = true;
                self.message = None;
                if self.current().is_none() {
                    self.selected = self.prompts.first().map(|p| p.id.clone());
                }
            }
            Err(e) => self.message = Some(e),
        }
    }

    pub fn select(&mut self, id: &str) {
        if self.prompts.iter().any(|p| p.id == id) {
            self.selected = Some(id.to_string());
            self.message = None;
        }
    }

    fn replace(&mut self, prompt: Prompt) {
        match self.prompts.iter_mut().find(|p| p.id == prompt.id) {
            Some(slot) => *slot = prompt,
            None => self.prompts.push(prompt),
        }
        self.message = None;
    }

    /// Saves the text. The host refuses a blank one, and the message shows.
    pub fn save(&mut self, host: &dyn PagesHost, text: &str) -> bool {
        let Some(id) = self.selected.clone() else {
            return false;
        };
        match host.save_prompt(&id, text) {
            Ok(prompt) => {
                self.replace(prompt);
                true
            }
            Err(e) => {
                self.message = Some(e);
                false
            }
        }
    }

    /// Restores the default. Also what "Use new default" does while an update waits.
    pub fn reset(&mut self, host: &dyn PagesHost) -> bool {
        let Some(id) = self.selected.clone() else {
            return false;
        };
        match host.reset_prompt(&id) {
            Ok(prompt) => {
                self.replace(prompt);
                true
            }
            Err(e) => {
                self.message = Some(e);
                false
            }
        }
    }

    /// Keeps the person's text and drops the newer default.
    pub fn keep_mine(&mut self, host: &dyn PagesHost) -> bool {
        let Some(id) = self.selected.clone() else {
            return false;
        };
        match host.keep_prompt(&id) {
            Ok(prompt) => {
                self.replace(prompt);
                true
            }
            Err(e) => {
                self.message = Some(e);
                false
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pages::fake::{prompt, FakePages};

    #[test]
    fn a_diff_lists_removed_lines_and_then_the_lines_that_replace_them() {
        let changes = diff("a\nb\nc", "a\nB\nc\nd");
        let texts: Vec<_> = changes.iter().map(LineChange::text).collect();
        assert_eq!(texts, ["\u{2212} b", "+ B", "+ d"]);
        assert!(diff("same", "same").is_empty());
        assert_eq!(diff("", "x").len(), 2);
    }

    #[test]
    fn the_host_answer_replaces_the_prompt_and_a_refusal_shows_its_message() {
        let host = FakePages::new();
        host.prompts.borrow_mut().push(prompt("chat", "Chat context", "Default text", PromptState::Standard));
        let mut model = PromptsModel::new();
        model.load(&host);
        assert_eq!(model.current().unwrap().title, "Chat context");
        assert!(!model.has_unsaved_edit("Default text"));
        assert!(model.has_unsaved_edit("Mine"));
        assert!(!model.can_reset("Default text"));
        assert!(model.can_reset("Mine"));

        assert!(model.save(&host, "Mine"));
        assert_eq!(model.current().unwrap().state, PromptState::Edited);
        assert_eq!(model.current_text(), "Mine");
        assert!(model.can_reset("Mine"));

        *host.fail.borrow_mut() = Some("the prompt cannot be blank".into());
        assert!(!model.save(&host, " "));
        assert_eq!(model.message(), Some("the prompt cannot be blank"));
        assert_eq!(model.current_text(), "Mine");
        *host.fail.borrow_mut() = None;

        assert!(model.reset(&host));
        assert_eq!(model.current_text(), "Default text");
        assert_eq!(model.current().unwrap().state, PromptState::Standard);
        assert!(model.message().is_none());
    }

    #[test]
    fn an_update_shows_its_changed_lines_and_keep_mine_drops_it() {
        let host = FakePages::new();
        let mut waiting = prompt("chat", "Chat context", "My text", PromptState::Updated);
        waiting.update = Some(PromptUpdate {
            previous: "Old line\nsame".into(),
            current: "New line\nsame".into(),
        });
        host.prompts.borrow_mut().push(waiting);
        let mut model = PromptsModel::new();
        model.load(&host);
        let texts: Vec<_> = model.changes().iter().map(LineChange::text).collect();
        assert_eq!(texts, ["\u{2212} Old line", "+ New line"]);
        assert_eq!(model.current().unwrap().state.label(), "Edited. A newer default is available.");
        assert!(model.keep_mine(&host));
        assert!(model.current().unwrap().update.is_none());
        assert_eq!(model.current_text(), "My text");
        assert!(model.changes().is_empty());
        assert_eq!(*host.calls.borrow(), ["keep_prompt chat"]);
    }

    #[test]
    fn only_a_changed_prompt_has_a_badge() {
        assert_eq!(PromptState::Standard.badge(), None);
        assert_eq!(PromptState::Edited.badge(), Some("Edited"));
        assert_eq!(PromptState::Updated.badge(), Some("Newer default"));
    }

    #[test]
    fn choosing_another_prompt_opens_its_text() {
        let host = FakePages::new();
        host.prompts.borrow_mut().push(prompt("chat", "Chat context", "A", PromptState::Standard));
        host.prompts.borrow_mut().push(prompt("meeting", "Meeting summary", "B", PromptState::Edited));
        let mut model = PromptsModel::new();
        model.load(&host);
        assert_eq!(model.selected(), Some("chat"));
        model.select("meeting");
        assert_eq!(model.current_text(), "B");
        model.select("missing");
        assert_eq!(model.selected(), Some("meeting"));
        // A reload keeps the open prompt.
        model.load(&host);
        assert_eq!(model.selected(), Some("meeting"));
    }
}
