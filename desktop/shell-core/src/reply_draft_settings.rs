//! The choices of the reply draft rows in Settings > General > Shortcuts, as the Mac's `ReplyDraftPickers` lists them. No GUI code.

use crate::onboarding_agent::ModelChoice;

/// The systems the desktop app runs on, as far as reply drafts tell them apart.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Platform {
    Macos,
    Windows,
    Linux,
}

impl Platform {
    /// The system this build runs on. Anything that is not a Mac or Windows counts as Linux.
    pub fn current() -> Self {
        if cfg!(target_os = "macos") {
            Platform::Macos
        } else if cfg!(windows) {
            Platform::Windows
        } else {
            Platform::Linux
        }
    }
}

/// The line Settings shows where the reply draft rows would be, on a system that has none.
pub const NOT_AVAILABLE_LINE: &str = "Reply drafts are not available on Linux.";

/// Whether `platform` has reply drafts. A Mac reads the field with Accessibility and Windows with UI Automation. Linux has no way to do
/// either that works on both X11 and Wayland.
pub fn offered_on(platform: Platform) -> bool {
    matches!(platform, Platform::Macos | Platform::Windows)
}

/// The line that says reply drafts are missing, for a system that has none.
pub fn not_available_line(platform: Platform) -> Option<&'static str> {
    (!offered_on(platform)).then_some(NOT_AVAILABLE_LINE)
}

/// Whether this system has reply drafts.
pub fn offered() -> bool {
    offered_on(Platform::current())
}

/// The model "Cheapest" means for an agent, as `Config.Memory.cheapModels` has it. The other agents have no cheap model of their own.
pub fn cheap_model(agent: &str) -> Option<&'static str> {
    (agent == "claude").then_some("haiku")
}

pub fn cheapest_label(agent: &str) -> String {
    match cheap_model(agent) {
        Some(model) => format!("Cheapest ({model})"),
        None => "Cheapest".to_string(),
    }
}

/// The `(value, label)` entries of the model menu. An empty value is the unset choice, which the host reads as the cheapest model.
pub fn model_options(agent: &str, fetched: &[ModelChoice], saved: Option<&str>) -> Vec<(String, String)> {
    let mut options = vec![(String::new(), cheapest_label(agent)), ("default".to_string(), "Default".to_string())];
    let mut add = |id: &str, name: &str| {
        if !options.iter().any(|(value, _)| value == id) {
            options.push((id.to_string(), name.to_string()));
        }
    };
    for model in fetched {
        add(&model.id, &model.name);
    }
    if agent == "claude" {
        for (id, name) in [("haiku", "Haiku"), ("sonnet", "Sonnet"), ("opus", "Opus")] {
            add(id, name);
        }
    }
    if let Some(saved) = saved.filter(|s| !s.is_empty()) {
        add(saved, saved);
    }
    options
}

#[cfg(test)]
mod tests {
    use super::*;

    fn m(id: &str, name: &str) -> ModelChoice {
        ModelChoice { id: id.into(), name: name.into() }
    }

    fn values(options: &[(String, String)]) -> Vec<&str> {
        options.iter().map(|(v, _)| v.as_str()).collect()
    }

    #[test]
    fn cheapest_is_haiku_for_claude_only() {
        assert_eq!(cheapest_label("claude"), "Cheapest (haiku)");
        assert_eq!(cheapest_label("codex"), "Cheapest");
        assert_eq!(cheap_model("codex"), None);
    }

    #[test]
    fn claude_lists_its_models_then_the_aliases() {
        let options = model_options("claude", &[m("claude-sonnet-4", "Sonnet 4")], None);
        assert_eq!(values(&options), ["", "default", "claude-sonnet-4", "haiku", "sonnet", "opus"]);
        assert_eq!(options[0].1, "Cheapest (haiku)");
        assert_eq!(options[1].1, "Default");
        assert_eq!(options[3].1, "Haiku");
    }

    #[test]
    fn claude_aliases_are_not_listed_twice() {
        let options = model_options("claude", &[m("opus", "Opus 4")], None);
        assert_eq!(values(&options), ["", "default", "opus", "haiku", "sonnet"]);
    }

    #[test]
    fn another_agent_lists_only_its_own_models() {
        let options = model_options("codex", &[m("gpt-x", "GPT X")], None);
        assert_eq!(values(&options), ["", "default", "gpt-x"]);
        assert_eq!(options[0].1, "Cheapest");
        assert_eq!(values(&model_options("codex", &[], None)), ["", "default"]);
    }

    #[test]
    fn a_saved_id_that_is_not_listed_still_shows() {
        let options = model_options("codex", &[], Some("gpt-old"));
        assert_eq!(values(&options), ["", "default", "gpt-old"]);
        assert_eq!(values(&model_options("codex", &[], Some("default"))), ["", "default"]);
        assert_eq!(values(&model_options("codex", &[], Some(""))), ["", "default"]);
    }

    #[test]
    fn the_mac_and_windows_offer_the_rows_and_linux_says_it_does_not() {
        assert!(offered_on(Platform::Macos));
        assert!(offered_on(Platform::Windows));
        assert!(!offered_on(Platform::Linux));
        assert_eq!(not_available_line(Platform::Linux), Some("Reply drafts are not available on Linux."));
        assert_eq!(not_available_line(Platform::Windows), None);
        assert_eq!(not_available_line(Platform::Macos), None);
        assert_eq!(offered(), !cfg!(not(any(target_os = "macos", windows))));
    }

    #[test]
    fn the_reply_draft_shortcut_is_listed_where_reply_drafts_are_offered_and_nowhere_else() {
        use crate::shortcuts::Shortcut;
        for platform in [Platform::Macos, Platform::Windows, Platform::Linux] {
            assert_eq!(Shortcut::all_for(platform).contains(&Shortcut::ReplyDraft), offered_on(platform), "{platform:?}");
        }
        // Windows lists its own eight, in the order of the page: the Mac's screen pictures are not there, the desktop agent is.
        assert_eq!(
            Shortcut::all_for(Platform::Windows),
            [
                Shortcut::OpenChat,
                Shortcut::ReplyDraft,
                Shortcut::CopyVersion,
                Shortcut::Voice,
                Shortcut::Dictation,
                Shortcut::Spoken,
                Shortcut::Meeting,
                Shortcut::DesktopAgent
            ]
        );
        assert_eq!(
            Shortcut::all_for(Platform::Linux),
            [Shortcut::OpenChat, Shortcut::CopyVersion, Shortcut::Voice, Shortcut::Dictation, Shortcut::Spoken, Shortcut::Meeting]
        );
        // This build's own list is the one of its platform.
        assert_eq!(Shortcut::ALL.as_slice(), Shortcut::all_for(Platform::current()));
        #[cfg(target_os = "linux")]
        assert!(!Shortcut::ALL.contains(&Shortcut::ReplyDraft));
    }

    #[test]
    fn windows_registers_reply_drafts_on_ctrl_alt_r_and_linux_registers_none() {
        use crate::desktop_settings::DesktopSettings;
        use crate::shortcuts::Shortcut;
        // `default_text` reads the build, so these two lines say what each build gives.
        let settings = DesktopSettings::default();
        if cfg!(any(target_os = "macos", windows)) {
            assert_eq!(Shortcut::ReplyDraft.text(&settings), "Ctrl+Alt+R");
            assert!(Shortcut::ReplyDraft.hotkey(&settings).is_some());
        } else {
            assert_eq!(Shortcut::ReplyDraft.text(&settings), "");
            assert!(Shortcut::ReplyDraft.hotkey(&settings).is_none());
            assert!(!Shortcut::ReplyDraft.offered());
        }
    }

    #[test]
    fn changing_the_agent_asks_the_host_for_that_agents_models() {
        use crate::pages::{fake::FakePages, PagesModel};
        let host = FakePages::new();
        *host.settings.borrow_mut() = serde_json::json!({"replyDraft": {"agent": null, "model": null, "myNames": []}});
        let mut pages = PagesModel::new();
        pages.form.load(&host);
        pages.set_reply_agent(&host, Some("codex"), "claude");
        assert!(host.calls.borrow().iter().any(|c| c == "agent_models codex"));
        assert_eq!(pages.reply_models["codex"][0].id, "codex-big");
        // No choice reads the chat's agent.
        pages.set_reply_agent(&host, None, "claude");
        assert!(host.calls.borrow().iter().any(|c| c == "agent_models claude"));
        // A host that cannot list models leaves an empty list, so the menu keeps its fixed entries.
        *host.fail_call.borrow_mut() = Some(("agent_models".into(), "no".into()));
        pages.load_reply_models(&host, "gemini");
        assert!(pages.reply_models["gemini"].is_empty());
    }
}
