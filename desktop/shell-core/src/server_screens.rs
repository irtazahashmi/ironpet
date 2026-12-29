//! What the windows about the bundled server say: "Close the old app first", the take-over on macOS, and the notices (backup failed,
//! newer data, the server would not start, a backup was made). The text and the steps are data, so a test checks them without a window.

use crate::bundled_server::{self as bs, Screen};

/// Where the person is in a window.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Step {
    /// "Close the old app first", with Try again.
    CloseOldApp,
    /// Text and one Close button.
    Notice,
    /// The take-over: what happens, the login item question and Continue.
    Intro,
    /// The server starts and makes its backup.
    Starting,
    /// The server takes its time to start. The window has no button and closes when the server answers.
    Waiting,
    /// The server is up. The person sees how many Keychain prompts to expect and presses Import.
    Keys { prompts: u64 },
    Importing,
    /// The keys are in, the old login item is handled.
    Done,
}

/// What a window draws.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Content {
    pub title: String,
    pub paragraphs: Vec<String>,
    /// Lines of output or of results, shown after the paragraphs.
    pub lines: Vec<String>,
    /// The question with a switch: its label, its detail and its answer.
    pub question: Option<(String, String, bool)>,
    pub button: Option<String>,
    pub busy: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScreenModel {
    pub step: Step,
    title: String,
    body: Vec<String>,
    pub stop_login_item: bool,
    pub lines: Vec<String>,
    pub backup: Option<String>,
    pub busy: bool,
}

impl ScreenModel {
    fn new(step: Step, title: &str, body: Vec<String>) -> Self {
        Self { step, title: title.into(), body, stop_login_item: true, lines: Vec::new(), backup: None, busy: false }
    }

    /// The window for a screen the start-up returned.
    pub fn for_screen(screen: &Screen) -> Self {
        match screen {
            Screen::CloseOldApp => Self::new(Step::CloseOldApp, "Close the old app first", vec![bs::CLOSE_OLD_APP_TEXT.into()]),
            Screen::BackupFailed { reason, folder } => Self::new(
                Step::Notice,
                "The backup failed",
                vec![
                    format!("ironpet made no backup of your data, so it opened nothing. Your data in {} is unchanged.", folder.display()),
                    format!("Reason: {reason}"),
                ],
            ),
            Screen::NewerData => Self::new(Step::Notice, "This data is newer", vec![bs::NEWER_DATA_TEXT.into()]),
            Screen::StartFailed { log, detail } => Self::new(
                Step::Notice,
                "The server did not start",
                vec![detail.clone(), format!("The log is {}.", log.display())],
            ),
            Screen::KeepsStopping { log, starts, detail } => Self::new(
                Step::Notice,
                "The server keeps stopping",
                vec![
                    format!("ironpet started the server {starts} times and it stopped each time."),
                    detail.clone(),
                    format!("The log is {}.", log.display()),
                ],
            ),
            Screen::TakeOver => Self::new(
                Step::Intro,
                "Use your IronPet data",
                vec![bs::TAKEOVER_WHAT_HAPPENS.into()],
            ),
        }
    }

    /// The server has not answered after a few seconds. `log` is where it writes.
    pub fn starting(log: Option<&std::path::Path>) -> Self {
        let mut body = vec!["The first start can take a few minutes. ironpet opens when the server is ready.".to_string()];
        body.extend(log.map(|l| format!("The log is {}.", l.display())));
        Self::new(Step::Waiting, "Starting the server", body)
    }

    /// "A backup of your data is in <path>."
    pub fn backup_made(path: &str) -> Self {
        Self::new(Step::Notice, "Your data is backed up", vec![bs::backup_notice(path)])
    }

    /// A link given at start did not work. The saved server stays.
    pub fn start_link_refused(reason: &str, kept: &str) -> Self {
        Self::new(Step::Notice, "ironpet kept its server", vec![reason.to_string(), format!("ironpet is still connected to {kept}.")])
    }

    /// The server stopped five times in five minutes.
    pub fn gave_up(log: &std::path::Path) -> Self {
        Self::new(
            Step::Notice,
            "The server keeps stopping",
            vec![format!("ironpet started the server 5 times in 5 minutes and it stopped each time. The log is {}.", log.display())],
        )
    }

    pub fn content(&self) -> Content {
        let mut content = Content {
            title: self.title.clone(),
            paragraphs: self.body.clone(),
            lines: Vec::new(),
            question: None,
            button: Some("Close".into()),
            busy: self.busy,
        };
        match &self.step {
            Step::Notice => {}
            Step::CloseOldApp => content.button = Some(if self.busy { "Trying\u{2026}".into() } else { "Try again".into() }),
            Step::Intro => {
                content.question = Some((bs::TAKEOVER_LOGIN_ITEM.into(), bs::TAKEOVER_LOGIN_ITEM_DETAIL.into(), self.stop_login_item));
                content.button = Some("Continue".into());
            }
            Step::Waiting => {
                content.button = None;
                content.busy = true;
            }
            Step::Starting => {
                content.paragraphs = vec!["Making a backup of your data and starting the server\u{2026}".into()];
                content.button = None;
            }
            Step::Keys { prompts } => {
                content.title = "Use your saved keys".into();
                content.paragraphs = self.backup.iter().map(|b| bs::backup_notice(b)).collect();
                content.paragraphs.push(bs::keys_prompt_text(*prompts));
                content.button = Some("Import keys".into());
            }
            Step::Importing => {
                content.title = "Use your saved keys".into();
                content.paragraphs = vec![bs::TAKEOVER_KEYS_LINE.into()];
                content.button = None;
            }
            Step::Done => {
                content.title = "Ready".into();
                content.paragraphs = self.backup.iter().map(|b| bs::backup_notice(b)).collect();
                content.lines = self.lines.clone();
                content.button = Some("Open ironpet".into());
            }
        }
        content
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn close_the_old_app_offers_try_again() {
        let model = ScreenModel::for_screen(&Screen::CloseOldApp);
        let content = model.content();
        assert_eq!(content.title, "Close the old app first");
        assert_eq!(content.button.as_deref(), Some("Try again"));
    }

    #[test]
    fn a_refused_start_link_names_the_reason_and_the_kept_server() {
        let content = ScreenModel::start_link_refused("The pairing link expired.", "Studio").content();
        assert_eq!(content.title, "ironpet kept its server");
        assert_eq!(content.paragraphs, vec!["The pairing link expired.".to_string(), "ironpet is still connected to Studio.".to_string()]);
        assert_eq!(content.button.as_deref(), Some("Close"));
    }

    #[test]
    fn a_failed_backup_says_the_reason_and_the_folder_is_unchanged() {
        let content = ScreenModel::for_screen(&Screen::BackupFailed { reason: "disk full".into(), folder: "/Users/a/.ironpet".into() }).content();
        let text = content.paragraphs.join(" ");
        assert!(text.contains("disk full") && text.contains("/Users/a/.ironpet") && text.contains("unchanged"), "{text}");
        assert_eq!(content.button.as_deref(), Some("Close"));
    }

    #[test]
    fn s2_the_waiting_window_says_the_server_is_still_starting_and_names_the_log() {
        let content = ScreenModel::starting(Some(std::path::Path::new("/Users/a/.ironpet/host.log"))).content();
        assert_eq!(content.title, "Starting the server");
        assert_eq!(
            content.paragraphs,
            [
                "The first start can take a few minutes. ironpet opens when the server is ready.",
                "The log is /Users/a/.ironpet/host.log."
            ]
        );
        assert_eq!(content.button, None, "nothing to press while it starts");
        assert_eq!(ScreenModel::starting(None).content().paragraphs.len(), 1);
    }

    #[test]
    fn s6_the_keeps_stopping_window_names_the_count_the_last_line_and_the_log() {
        let screen = Screen::KeepsStopping { log: "/Users/a/.ironpet/host.log".into(), starts: 3, detail: "cannot open the database".into() };
        let content = ScreenModel::for_screen(&screen).content();
        assert_eq!(content.title, "The server keeps stopping");
        assert_eq!(
            content.paragraphs,
            [
                "ironpet started the server 3 times and it stopped each time.",
                "cannot open the database",
                "The log is /Users/a/.ironpet/host.log."
            ]
        );
        assert_eq!(content.button.as_deref(), Some("Close"));
    }

    #[test]
    fn newer_data_says_to_update() {
        assert_eq!(ScreenModel::for_screen(&Screen::NewerData).content().paragraphs, ["This data was written by a newer ironpet. Update IronPet Desktop."]);
    }

    #[test]
    fn the_take_over_says_what_happens_and_asks_about_the_login_item_with_the_way_back() {
        let content = ScreenModel::for_screen(&Screen::TakeOver).content();
        assert!(content.paragraphs[0].contains("backup") && content.paragraphs[0].contains("must stay closed"));
        let (label, detail, on) = content.question.unwrap();
        assert_eq!(label, "Stop the old IronPet app from opening at login");
        assert!(on, "on by default");
        assert!(detail.contains("agent hooks") && detail.contains("login item") && detail.contains("turn Open at login on again"), "{detail}");
        assert_eq!(content.button.as_deref(), Some("Continue"));
    }

    #[test]
    fn the_keys_step_shows_the_backup_the_prompt_count_and_the_allow_line() {
        let mut model = ScreenModel::for_screen(&Screen::TakeOver);
        model.step = Step::Keys { prompts: 2 };
        model.backup = Some("/Users/a/.ironpet-backup-1".into());
        let text = model.content().paragraphs.join("\n");
        assert!(text.contains("A backup of your data is in /Users/a/.ironpet-backup-1."));
        assert!(text.contains("You will see 2 Keychain prompts.") && text.contains("macOS will ask once for your login password so ironpet can use the keys you saved. Click Allow."));
    }
}
