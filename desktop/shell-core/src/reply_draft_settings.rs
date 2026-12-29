//! The choices of the reply draft rows in Settings > General > Shortcuts, as the Mac's `ReplyDraftPickers` lists them. No GUI code.

use crate::onboarding_agent::ModelChoice;

/// Reply drafts are written on the Mac host only, so only the macOS app offers their settings.
pub fn offered() -> bool {
    cfg!(target_os = "macos")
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
    fn only_the_mac_offers_the_rows() {
        assert_eq!(offered(), cfg!(target_os = "macos"));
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
