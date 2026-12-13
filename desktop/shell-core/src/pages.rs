//! What the new Settings tabs (Memory, Inbox, Prompts, Writing style, Connections, Voice, Meetings, Usage and Screen) ask of the host,
//! and the models of their pages in one value, so the screen can hand a copy to a background task. `Client` is the real host.

use crate::client::{host_message, Client};
use crate::connections::{ConnectionsModel, Status};
use crate::prompts::{Prompt, PromptsModel};
use crate::settings_form::SettingsForm;
use crate::setup::SettingsTab;
use crate::usage::{Usage, UsageModel};
use crate::writing_style::{Rule, WritingModel};

/// The host's routes for those tabs. Every error is the text to show: for a 400 or 403 it is the host's own message.
pub trait PagesHost {
    fn settings(&self) -> Result<serde_json::Value, String>;
    fn patch_settings(&self, patch: &serde_json::Value) -> Result<serde_json::Value, String>;
    fn put_voice_key(&self, key: &str) -> Result<bool, String>;
    fn prompts(&self) -> Result<Vec<Prompt>, String>;
    fn save_prompt(&self, id: &str, text: &str) -> Result<Prompt, String>;
    fn reset_prompt(&self, id: &str) -> Result<Prompt, String>;
    fn keep_prompt(&self, id: &str) -> Result<Prompt, String>;
    fn writing_rules(&self) -> Result<Vec<Rule>, String>;
    fn add_writing_rule(&self, text: &str, scope: &str, scope_name: Option<&str>) -> Result<Rule, String>;
    fn edit_writing_rule(&self, id: &str, text: Option<&str>, enabled: Option<bool>) -> Result<Rule, String>;
    fn delete_writing_rule(&self, id: &str) -> Result<(), String>;
    fn composio(&self, refresh: bool) -> Result<Status, String>;
    fn composio_key(&self, key: &str) -> Result<Status, String>;
    fn composio_sign_out(&self) -> Result<Status, String>;
    fn composio_connect(&self, slug: &str) -> Result<String, String>;
    fn composio_disconnect(&self, slug: &str) -> Result<Status, String>;
    fn usage(&self, days: u32) -> Result<Usage, String>;
}

impl PagesHost for Client {
    fn settings(&self) -> Result<serde_json::Value, String> {
        Client::settings(self).map_err(|e| host_message(&e))
    }
    fn patch_settings(&self, patch: &serde_json::Value) -> Result<serde_json::Value, String> {
        Client::patch_settings(self, patch).map_err(|e| host_message(&e))
    }
    fn put_voice_key(&self, key: &str) -> Result<bool, String> {
        Client::put_voice_key(self, key).map_err(|e| host_message(&e))
    }
    fn prompts(&self) -> Result<Vec<Prompt>, String> {
        Client::prompts(self).map_err(|e| host_message(&e))
    }
    fn save_prompt(&self, id: &str, text: &str) -> Result<Prompt, String> {
        Client::save_prompt(self, id, text).map_err(|e| host_message(&e))
    }
    fn reset_prompt(&self, id: &str) -> Result<Prompt, String> {
        Client::reset_prompt(self, id).map_err(|e| host_message(&e))
    }
    fn keep_prompt(&self, id: &str) -> Result<Prompt, String> {
        Client::keep_prompt(self, id).map_err(|e| host_message(&e))
    }
    fn writing_rules(&self) -> Result<Vec<Rule>, String> {
        Client::writing_rules(self).map_err(|e| host_message(&e))
    }
    fn add_writing_rule(&self, text: &str, scope: &str, scope_name: Option<&str>) -> Result<Rule, String> {
        Client::add_writing_rule(self, text, scope, scope_name).map_err(|e| host_message(&e))
    }
    fn edit_writing_rule(&self, id: &str, text: Option<&str>, enabled: Option<bool>) -> Result<Rule, String> {
        Client::edit_writing_rule(self, id, text, enabled).map_err(|e| host_message(&e))
    }
    fn delete_writing_rule(&self, id: &str) -> Result<(), String> {
        Client::delete_writing_rule(self, id).map_err(|e| host_message(&e))
    }
    fn composio(&self, refresh: bool) -> Result<Status, String> {
        Client::composio(self, refresh).map_err(|e| host_message(&e))
    }
    fn composio_key(&self, key: &str) -> Result<Status, String> {
        Client::composio_key(self, key).map_err(|e| host_message(&e))
    }
    fn composio_sign_out(&self) -> Result<Status, String> {
        Client::composio_sign_out(self).map_err(|e| host_message(&e))
    }
    fn composio_connect(&self, slug: &str) -> Result<String, String> {
        Client::composio_connect(self, slug).map_err(|e| host_message(&e))
    }
    fn composio_disconnect(&self, slug: &str) -> Result<Status, String> {
        Client::composio_disconnect(self, slug).map_err(|e| host_message(&e))
    }
    fn usage(&self, days: u32) -> Result<Usage, String> {
        Client::usage(self, days).map_err(|e| host_message(&e))
    }
}

/// The models of the new tabs. A tab reads what it shows when it opens.
#[derive(Debug, Clone, Default)]
pub struct PagesModel {
    pub form: SettingsForm,
    pub prompts: PromptsModel,
    pub writing: WritingModel,
    pub connections: ConnectionsModel,
    pub usage: UsageModel,
}

impl PagesModel {
    pub fn new() -> Self {
        Self::default()
    }

    /// Reads what `tab` shows from the host.
    pub fn load_tab(&mut self, tab: SettingsTab, host: &dyn PagesHost) {
        match tab {
            SettingsTab::Memory
            | SettingsTab::Inbox
            | SettingsTab::Voice
            | SettingsTab::Meetings
            | SettingsTab::Screen => self.form.load(host),
            SettingsTab::Prompts => self.prompts.load(host),
            SettingsTab::WritingStyle => self.writing.load(host),
            SettingsTab::Connections => self.connections.load(host, false),
            SettingsTab::Usage => self.usage.load(host),
            SettingsTab::General | SettingsTab::Agent | SettingsTab::Devices => {}
        }
    }
}

#[cfg(test)]
pub(crate) mod fake {
    use std::cell::RefCell;

    use serde_json::Value;

    use super::*;
    use crate::connections::App;
    use crate::prompts::PromptState;
    use crate::settings_form::merge_into;

    pub fn prompt(id: &str, title: &str, text: &str, state: PromptState) -> Prompt {
        Prompt {
            id: id.into(),
            title: title.into(),
            placeholders: Vec::new(),
            text: text.into(),
            default_text: if state == PromptState::Standard { text.into() } else { "Default text".into() },
            state,
            update: None,
        }
    }

    pub fn rule(id: &str, text: &str, scope: &str, source: &str) -> Rule {
        Rule {
            id: id.into(),
            text: text.into(),
            scope: scope.into(),
            scope_name: None,
            source: source.into(),
            enabled: true,
            edited: false,
        }
    }

    /// A host that answers from fields and records what it was asked. Every call fails with `fail` while it is set.
    pub struct FakePages {
        pub settings: RefCell<Value>,
        pub patches: RefCell<Vec<Value>>,
        pub voice_keys: RefCell<Vec<String>>,
        pub prompts: RefCell<Vec<Prompt>>,
        pub rules: RefCell<Vec<Rule>>,
        pub composio: RefCell<Status>,
        pub usage: RefCell<Usage>,
        pub calls: RefCell<Vec<String>>,
        pub fail: RefCell<Option<String>>,
    }

    impl FakePages {
        pub fn new() -> Self {
            Self {
                settings: RefCell::new(Value::Null),
                patches: RefCell::new(Vec::new()),
                voice_keys: RefCell::new(Vec::new()),
                prompts: RefCell::new(Vec::new()),
                rules: RefCell::new(Vec::new()),
                composio: RefCell::new(Status::default()),
                usage: RefCell::new(Usage::default()),
                calls: RefCell::new(Vec::new()),
                fail: RefCell::new(None),
            }
        }

        fn check(&self, call: String) -> Result<(), String> {
            self.calls.borrow_mut().push(call);
            match self.fail.borrow().clone() {
                Some(e) => Err(e),
                None => Ok(()),
            }
        }

        fn fails(&self) -> Result<(), String> {
            match self.fail.borrow().clone() {
                Some(e) => Err(e),
                None => Ok(()),
            }
        }

        fn change_prompt(&self, id: &str, change: impl FnOnce(&mut Prompt)) -> Result<Prompt, String> {
            let mut prompts = self.prompts.borrow_mut();
            let prompt = prompts.iter_mut().find(|p| p.id == id).ok_or("no such prompt")?;
            change(prompt);
            Ok(prompt.clone())
        }
    }

    impl PagesHost for FakePages {
        fn settings(&self) -> Result<Value, String> {
            self.fails()?;
            Ok(self.settings.borrow().clone())
        }
        fn patch_settings(&self, patch: &Value) -> Result<Value, String> {
            self.fails()?;
            self.patches.borrow_mut().push(patch.clone());
            merge_into(&mut self.settings.borrow_mut(), patch.clone());
            Ok(self.settings.borrow().clone())
        }
        fn put_voice_key(&self, key: &str) -> Result<bool, String> {
            self.fails()?;
            self.voice_keys.borrow_mut().push(key.to_string());
            Ok(!key.is_empty())
        }
        fn prompts(&self) -> Result<Vec<Prompt>, String> {
            self.fails()?;
            Ok(self.prompts.borrow().clone())
        }
        fn save_prompt(&self, id: &str, text: &str) -> Result<Prompt, String> {
            self.fails()?;
            self.change_prompt(id, |p| {
                p.text = text.into();
                p.state = if text == p.default_text { PromptState::Standard } else { PromptState::Edited };
                p.update = None;
            })
        }
        fn reset_prompt(&self, id: &str) -> Result<Prompt, String> {
            self.fails()?;
            self.change_prompt(id, |p| {
                p.text = p.default_text.clone();
                p.state = PromptState::Standard;
                p.update = None;
            })
        }
        fn keep_prompt(&self, id: &str) -> Result<Prompt, String> {
            self.check(format!("keep_prompt {id}"))?;
            self.change_prompt(id, |p| {
                p.state = PromptState::Edited;
                p.update = None;
            })
        }
        fn writing_rules(&self) -> Result<Vec<Rule>, String> {
            self.fails()?;
            Ok(self.rules.borrow().clone())
        }
        fn add_writing_rule(&self, text: &str, scope: &str, scope_name: Option<&str>) -> Result<Rule, String> {
            self.check(format!("add_writing_rule {text} {scope} {scope_name:?}"))?;
            let mut added = rule(&format!("new{}", self.rules.borrow().len()), text, scope, "user");
            added.scope_name = scope_name.map(str::to_string);
            self.rules.borrow_mut().push(added.clone());
            Ok(added)
        }
        fn edit_writing_rule(&self, id: &str, text: Option<&str>, enabled: Option<bool>) -> Result<Rule, String> {
            self.check(format!("edit_writing_rule {id} {text:?} {enabled:?}"))?;
            let mut rules = self.rules.borrow_mut();
            let rule = rules.iter_mut().find(|r| r.id == id).ok_or("no such rule")?;
            if let Some(text) = text {
                rule.text = text.into();
                rule.edited = true;
            }
            if let Some(on) = enabled {
                rule.enabled = on;
            }
            Ok(rule.clone())
        }
        fn delete_writing_rule(&self, id: &str) -> Result<(), String> {
            self.check(format!("delete_writing_rule {id}"))?;
            self.rules.borrow_mut().retain(|r| r.id != id);
            Ok(())
        }
        fn composio(&self, refresh: bool) -> Result<Status, String> {
            self.check(format!("composio refresh={refresh}"))?;
            Ok(self.composio.borrow().clone())
        }
        fn composio_key(&self, key: &str) -> Result<Status, String> {
            self.check(format!("composio_key {key}"))?;
            self.composio.borrow_mut().state = "signed_in".into();
            Ok(self.composio.borrow().clone())
        }
        fn composio_sign_out(&self) -> Result<Status, String> {
            self.check("composio_sign_out".into())?;
            self.composio.borrow_mut().state = "signed_out".into();
            Ok(self.composio.borrow().clone())
        }
        fn composio_connect(&self, slug: &str) -> Result<String, String> {
            self.check(format!("composio_connect {slug}"))?;
            Ok(format!("https://connect.example.com/{slug}"))
        }
        fn composio_disconnect(&self, slug: &str) -> Result<Status, String> {
            self.check(format!("composio_disconnect {slug}"))?;
            let mut status = self.composio.borrow_mut();
            let app: &mut App = status.apps.iter_mut().find(|a| a.slug == slug).ok_or("no such app")?;
            app.connected = false;
            app.account = None;
            Ok(status.clone())
        }
        fn usage(&self, days: u32) -> Result<Usage, String> {
            self.check(format!("usage {days}"))?;
            Ok(self.usage.borrow().clone())
        }
    }
}
