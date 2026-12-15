//! The buttons of Settings that act on the host's data instead of changing a setting: Export Markdown and Forget Everything (Memory),
//! Review all now (Inbox), Test connection (Voice), Delete all captures and Delete the journal (Screen). The model keeps what each
//! button last answered, the two-step confirmation of the destructive ones and the safe way to save the exported files. No GUI code.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde::Deserialize;

use crate::host_parts::{is_unavailable, Control};
use crate::pages::PagesHost;

/// One Markdown file of `GET /v1/memory/export`. The name is relative and may hold subfolders.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct ExportFile {
    pub name: String,
    #[serde(default)]
    pub content: String,
}

/// The answer of `POST /v1/settings/voice-test`. The message never holds the key.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct VoiceTest {
    #[serde(default)]
    pub ok: bool,
    #[serde(default)]
    pub message: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Action {
    ExportMemory,
    ForgetMemory,
    ReviewInbox,
    TestVoice,
    DeleteCaptures,
    ClearJournal,
}

/// What a button asks before it acts, in the Mac's words where the Mac asks.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Confirmation {
    pub title: String,
    pub message: &'static str,
    /// The label of the button that goes ahead.
    pub button: &'static str,
}

impl Action {
    /// The label of the button that starts it.
    pub fn label(self) -> &'static str {
        match self {
            Self::ExportMemory => "Export Markdown",
            Self::ForgetMemory => "Forget Everything\u{2026}",
            Self::ReviewInbox => "Review all now",
            Self::TestVoice => "Test connection",
            Self::DeleteCaptures => "Delete all captures\u{2026}",
            Self::ClearJournal => "Delete the journal\u{2026}",
        }
    }

    /// The part of the host the action needs, when it may be missing.
    pub fn control(self) -> Option<Control> {
        match self {
            Self::ExportMemory => Some(Control::MemoryExport),
            Self::ForgetMemory => Some(Control::MemoryForget),
            Self::DeleteCaptures => Some(Control::ScreenDeleteCaptures),
            Self::ClearJournal => Some(Control::JournalDelete),
            Self::ReviewInbox | Self::TestVoice => None,
        }
    }

    /// The question the second press answers. Only the destructive actions have one. `pet` is the pet's name.
    pub fn confirmation(self, pet: &str) -> Option<Confirmation> {
        match self {
            Self::ForgetMemory => Some(Confirmation {
                title: format!("Forget everything {pet} has learned?"),
                message: "Deletes every page, fact and its history, and the search index for them. This cannot be undone. Your chats and meetings stay.",
                button: "Forget Everything",
            }),
            Self::DeleteCaptures => Some(Confirmation {
                title: "Delete all screen captures?".into(),
                message: "Deletes every capture the host has stored. This cannot be undone.",
                button: "Delete all captures",
            }),
            Self::ClearJournal => Some(Confirmation {
                title: "Delete the journal?".into(),
                message: "Deletes every journal entry. This cannot be undone.",
                button: "Delete the journal",
            }),
            _ => None,
        }
    }
}

/// The two-step press of a destructive button. The first press opens the question and the second, on the same action, goes ahead. Any
/// other press, or Cancel, closes it. The screen keeps this next to its models, so a call that is still running does not undo it.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Pending(Option<Action>);

impl Pending {
    /// Registers a press. True when the action should run now.
    pub fn press(&mut self, action: Action) -> bool {
        if action.confirmation("").is_none() || self.0 == Some(action) {
            self.0 = None;
            return true;
        }
        self.0 = Some(action);
        false
    }

    pub fn cancel(&mut self) {
        self.0 = None;
    }

    /// The action whose question is open.
    pub fn open(&self) -> Option<Action> {
        self.0
    }
}

/// What an action last answered.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Note {
    Done(String),
    Failed(String),
    /// The host's 503, which takes the control's place.
    Unavailable(String),
}

impl Note {
    pub fn text(&self) -> &str {
        match self {
            Self::Done(t) | Self::Failed(t) | Self::Unavailable(t) => t,
        }
    }
}

#[derive(Debug, Clone, Default)]
pub struct DataModel {
    notes: BTreeMap<Action, Note>,
}

impl DataModel {
    /// A model that already holds answers, for previews.
    pub fn with_notes(notes: Vec<(Action, Note)>) -> Self {
        Self { notes: notes.into_iter().collect() }
    }

    pub fn note(&self, action: Action) -> Option<&Note> {
        self.notes.get(&action)
    }

    /// The host's own 503 message for the action, when its last call got one.
    pub fn unavailable(&self, action: Action) -> Option<&str> {
        match self.notes.get(&action) {
            Some(Note::Unavailable(message)) => Some(message),
            _ => None,
        }
    }

    pub fn clear(&mut self) {
        self.notes.clear();
    }

    fn finish(&mut self, action: Action, result: Result<String, String>) -> bool {
        let ok = result.is_ok();
        let note = match result {
            Ok(text) => Note::Done(text),
            Err(e) if is_unavailable(&e) => Note::Unavailable(e),
            Err(e) => Note::Failed(e),
        };
        self.notes.insert(action, note);
        ok
    }

    /// Reads the files of the memory export. The screen asks for a folder next and `finish_export` records the outcome.
    pub fn export(&mut self, host: &dyn PagesHost) -> Option<Vec<ExportFile>> {
        match host.export_memory() {
            Ok(files) => {
                self.notes.remove(&Action::ExportMemory);
                Some(files)
            }
            Err(e) => {
                self.finish(Action::ExportMemory, Err(e));
                None
            }
        }
    }

    pub fn finish_export(&mut self, result: Result<String, String>) {
        self.finish(Action::ExportMemory, result);
    }

    pub fn forget_memory(&mut self, host: &dyn PagesHost) -> bool {
        let result = host.forget_all_memory().map(|()| "Forgot everything.".to_string());
        self.finish(Action::ForgetMemory, result)
    }

    pub fn review_inbox(&mut self, host: &dyn PagesHost) -> bool {
        let result = host.review_inbox().map(|()| "Review started.".to_string());
        self.finish(Action::ReviewInbox, result)
    }

    pub fn delete_captures(&mut self, host: &dyn PagesHost) -> bool {
        let result = host.delete_captures().map(|()| "Deleted all captures.".to_string());
        self.finish(Action::DeleteCaptures, result)
    }

    pub fn clear_journal(&mut self, host: &dyn PagesHost) -> bool {
        let result = host.clear_journal().map(|()| "Deleted the journal.".to_string());
        self.finish(Action::ClearJournal, result)
    }

    /// Asks the host to test the saved voice server. The message is the host's, which never holds the key. A failed test is a note of
    /// the failure, not an error of the page.
    pub fn test_voice(&mut self, host: &dyn PagesHost) -> bool {
        match host.voice_test() {
            Ok(VoiceTest { ok: true, message }) => self.finish(Action::TestVoice, Ok(message)),
            Ok(VoiceTest { message, .. }) => self.finish(Action::TestVoice, Err(message)),
            Err(e) => self.finish(Action::TestVoice, Err(e)),
        }
    }
}

/// The path of an exported file under the folder the person chose. None for a name that is empty, absolute, holds `..`, `.` or an
/// empty part, a drive letter or a NUL, so a host cannot write outside the folder. Both `/` and `\` separate parts.
pub fn safe_relative(name: &str) -> Option<PathBuf> {
    if name.is_empty() || name.contains('\0') {
        return None;
    }
    let mut path = PathBuf::new();
    for part in name.split(['/', '\\']) {
        if part.is_empty() || part == "." || part == ".." || part.contains(':') {
            return None;
        }
        path.push(part);
    }
    Some(path)
}

/// Writes every file under `folder`, creating subfolders. Nothing is written when any name is unsafe. Returns the number written.
pub fn write_export(folder: &Path, files: &[ExportFile]) -> Result<usize, String> {
    let mut targets = Vec::with_capacity(files.len());
    for file in files {
        match safe_relative(&file.name) {
            Some(relative) => targets.push((folder.join(relative), file)),
            None => return Err(format!("The host sent a file name that is not safe to write: {}", file.name)),
        }
    }
    for (path, file) in &targets {
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent).map_err(|e| format!("Cannot create {}: {e}", parent.display()))?;
        }
        std::fs::write(path, &file.content).map_err(|e| format!("Cannot write {}: {e}", path.display()))?;
    }
    Ok(targets.len())
}

/// "Saved 3 files to /home/me/notes."
pub fn export_done(count: usize, folder: &Path) -> String {
    format!("Saved {count} {} to {}.", if count == 1 { "file" } else { "files" }, folder.display())
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;
    use crate::pages::fake::FakePages;

    fn file(name: &str, content: &str) -> ExportFile {
        ExportFile { name: name.into(), content: content.into() }
    }

    #[test]
    fn a_name_that_leaves_the_folder_is_refused() {
        for bad in [
            "", "/etc/passwd", "\\windows\\x.md", "../x.md", "a/../../x.md", "a/..", "..\\x.md", "C:\\x.md", "C:/x.md", "a//b.md", "a/", "./x.md",
            "a/./b.md", "a\0b.md",
        ] {
            assert_eq!(safe_relative(bad), None, "{bad:?}");
        }
    }

    #[test]
    fn a_plain_or_nested_name_is_kept_under_the_folder() {
        assert_eq!(safe_relative("me.md"), Some(PathBuf::from("me.md")));
        assert_eq!(safe_relative("people/ada.md"), Some(PathBuf::from("people").join("ada.md")));
        assert_eq!(safe_relative("people\\ada.md"), Some(PathBuf::from("people").join("ada.md")));
        assert_eq!(safe_relative("a..b.md"), Some(PathBuf::from("a..b.md")));
    }

    #[test]
    fn the_export_creates_subfolders_and_writes_every_file() {
        let dir = tempfile::tempdir().unwrap();
        let files = [file("me.md", "# Me"), file("people/ada.md", "# Ada"), file("people/deep/x.md", "x")];
        assert_eq!(write_export(dir.path(), &files), Ok(3));
        assert_eq!(std::fs::read_to_string(dir.path().join("me.md")).unwrap(), "# Me");
        assert_eq!(std::fs::read_to_string(dir.path().join("people").join("ada.md")).unwrap(), "# Ada");
        assert_eq!(std::fs::read_to_string(dir.path().join("people").join("deep").join("x.md")).unwrap(), "x");
    }

    #[test]
    fn one_unsafe_name_stops_the_export_before_anything_is_written() {
        let dir = tempfile::tempdir().unwrap();
        let outer = dir.path().join("out");
        std::fs::create_dir(&outer).unwrap();
        let files = [file("me.md", "# Me"), file("../escape.md", "no")];
        let error = write_export(&outer, &files).unwrap_err();
        assert!(error.contains("../escape.md"), "{error}");
        assert!(!outer.join("me.md").exists());
        assert!(!dir.path().join("escape.md").exists());
    }

    #[test]
    fn the_done_line_counts_files() {
        assert_eq!(export_done(1, Path::new("/x")), "Saved 1 file to /x.");
        assert_eq!(export_done(2, Path::new("/x")), "Saved 2 files to /x.");
    }

    #[test]
    fn a_destructive_button_goes_ahead_on_the_second_press_only() {
        let mut pending = Pending::default();
        assert!(!pending.press(Action::ForgetMemory));
        assert_eq!(pending.open(), Some(Action::ForgetMemory));
        assert!(pending.press(Action::ForgetMemory));
        assert_eq!(pending.open(), None);
        assert!(!pending.press(Action::ForgetMemory));
        pending.cancel();
        assert_eq!(pending.open(), None);
        assert!(!pending.press(Action::ForgetMemory));
        assert!(!pending.press(Action::DeleteCaptures), "another button asks its own question");
        assert_eq!(pending.open(), Some(Action::DeleteCaptures));
        assert!(!pending.press(Action::ForgetMemory), "the first question is closed");
    }

    #[test]
    fn a_harmless_button_runs_at_once_and_closes_an_open_question() {
        let mut pending = Pending::default();
        assert!(!pending.press(Action::ClearJournal));
        assert!(pending.press(Action::ReviewInbox));
        assert_eq!(pending.open(), None);
        assert!(pending.press(Action::ExportMemory));
        assert!(pending.press(Action::TestVoice));
    }

    #[test]
    fn the_forget_question_uses_the_macs_words_and_the_pets_name() {
        let ask = Action::ForgetMemory.confirmation("Ghost").unwrap();
        assert_eq!(ask.title, "Forget everything Ghost has learned?");
        assert_eq!(ask.button, "Forget Everything");
        assert!(ask.message.starts_with("Deletes every page, fact and its history"));
        assert!(Action::ExportMemory.confirmation("Ghost").is_none());
        assert!(Action::ReviewInbox.confirmation("Ghost").is_none());
        assert!(Action::TestVoice.confirmation("Ghost").is_none());
    }

    #[test]
    fn forget_sends_nothing_until_confirmed_and_then_calls_the_route_once() {
        let pages = FakePages::new();
        let mut pending = Pending::default();
        let mut data = DataModel::default();
        if pending.press(Action::ForgetMemory) {
            data.forget_memory(&pages);
        }
        assert!(pages.calls.borrow().is_empty());
        if pending.press(Action::ForgetMemory) {
            data.forget_memory(&pages);
        }
        assert_eq!(*pages.calls.borrow(), ["forget_all_memory"]);
        assert_eq!(data.note(Action::ForgetMemory), Some(&Note::Done("Forgot everything.".into())));
    }

    #[test]
    fn a_503_becomes_the_hosts_message_in_place_of_the_control() {
        let pages = FakePages::new();
        *pages.fail.borrow_mut() = Some("Screen capture is not available on this host".into());
        let mut data = DataModel::default();
        assert!(!data.delete_captures(&pages));
        assert_eq!(data.unavailable(Action::DeleteCaptures), Some("Screen capture is not available on this host"));
        *pages.fail.borrow_mut() = Some("The host is away.".into());
        assert!(!data.clear_journal(&pages));
        assert_eq!(data.unavailable(Action::ClearJournal), None);
        assert_eq!(data.note(Action::ClearJournal), Some(&Note::Failed("The host is away.".into())));
    }

    #[test]
    fn the_voice_test_shows_the_hosts_message_whether_it_passed_or_not() {
        let pages = FakePages::new();
        let mut data = DataModel::default();
        *pages.voice_test.borrow_mut() = VoiceTest { ok: true, message: "Connected. The server accepted the test clip.".into() };
        assert!(data.test_voice(&pages));
        assert_eq!(data.note(Action::TestVoice), Some(&Note::Done("Connected. The server accepted the test clip.".into())));
        *pages.voice_test.borrow_mut() = VoiceTest { ok: false, message: "The server answered 401.".into() };
        assert!(!data.test_voice(&pages));
        assert_eq!(data.note(Action::TestVoice), Some(&Note::Failed("The server answered 401.".into())));
    }

    #[test]
    fn the_export_reads_the_files_and_a_missing_memory_shows_the_hosts_line() {
        let pages = FakePages::new();
        *pages.export.borrow_mut() = vec![file("me.md", "# Me")];
        let mut data = DataModel::default();
        assert_eq!(data.export(&pages), Some(vec![file("me.md", "# Me")]));
        data.finish_export(Ok("Saved 1 file to /x.".into()));
        assert_eq!(data.note(Action::ExportMemory), Some(&Note::Done("Saved 1 file to /x.".into())));
        *pages.fail.borrow_mut() = Some("Memory is not available on this host".into());
        assert_eq!(data.export(&pages), None);
        assert_eq!(data.unavailable(Action::ExportMemory), Some("Memory is not available on this host"));
    }

    #[test]
    fn an_export_file_reads_from_the_hosts_json() {
        let files: Vec<ExportFile> = serde_json::from_value(json!([{"name": "me.md", "content": "x"}, {"name": "y.md"}])).unwrap();
        assert_eq!(files, [file("me.md", "x"), file("y.md", "")]);
    }
}
