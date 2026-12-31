//! What the new Settings tabs (Memory, Inbox, Prompts, Writing style, Connections, Voice, Meetings, Usage and Screen) ask of the host,
//! and the models of their pages in one value, so the screen can hand a copy to a background task. `Client` is the real host.

use crate::client::{host_message, Client, ClientError};
use crate::connections::{AddAnswer, Catalog, CatalogApp, ConnectAnswer, Connection, ConnectionList, ConnectionsModel, SignInState, Status, Tool};
use crate::data_actions::{DataModel, ExportFile, VoiceTest};
use crate::devices::{Device, DevicesModel};
use crate::pet_records::{PetRecord, PetRecordsModel};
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
    /// The saved API keys and each feature's choice. An older server, or one that keeps its keys in its own app, is `Unsupported`.
    fn api_keys(&self) -> Result<crate::api_keys::KeyList, crate::api_keys::KeysError> {
        Err(crate::api_keys::KeysError::Unsupported(404))
    }
    /// Saves a key, and with `feature` selects it there. The value goes to the server's secret store and is never answered.
    fn add_api_key(&self, _title: &str, _value: &str, _feature: Option<&str>) -> Result<crate::api_keys::KeyList, String> {
        Err(NO_API_KEYS.into())
    }
    fn rename_api_key(&self, _id: &str, _title: &str) -> Result<crate::api_keys::KeyList, String> {
        Err(NO_API_KEYS.into())
    }
    fn replace_api_key(&self, _id: &str, _value: &str) -> Result<crate::api_keys::KeyList, String> {
        Err(NO_API_KEYS.into())
    }
    /// Removes a key. The answer lists the features that lost it in `affected`.
    fn remove_api_key(&self, _id: &str) -> Result<crate::api_keys::KeyList, String> {
        Err(NO_API_KEYS.into())
    }
    /// Picks the key for a feature, or none for `None`.
    fn select_api_key(&self, _feature: &str, _id: Option<&str>) -> Result<crate::api_keys::KeyList, String> {
        Err(NO_API_KEYS.into())
    }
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
    /// Lists the app first. The answer is the page to approve it on, or that it is connected already.
    fn composio_connect(&self, slug: &str) -> Result<ConnectAnswer, String>;
    /// The picked apps by category. The host compiles the catalogue in, so this needs no account.
    fn composio_catalog(&self) -> Result<Catalog, String>;
    /// Up to 50 apps of the whole catalogue whose name or slug matches `query`.
    fn composio_search(&self, query: &str) -> Result<Vec<CatalogApp>, String>;
    /// Starts the browser sign-in and answers the page to open.
    fn composio_sign_in(&self) -> Result<String, String> {
        Err("Signing in with the browser is not available on this host.".into())
    }
    /// Ends the sign-in that waits for the browser, so Connect can be pressed again.
    fn composio_cancel_sign_in(&self) -> Result<(), String> {
        Ok(())
    }
    fn composio_disconnect(&self, slug: &str) -> Result<Status, String>;
    /// The connections made straight to a server. With `check`, the host also tries each custom server.
    fn connections(&self, check: bool) -> Result<ConnectionList, String>;
    /// Starts a direct app's browser sign-in, which the host finishes. The answer has the page to open and the sign-in's id.
    fn connections_connect(&self, slug: &str) -> Result<ConnectAnswer, String>;
    /// How a sign-in the host drives is going.
    fn connections_sign_in(&self, id: &str) -> Result<SignInState, String>;
    fn connections_cancel_sign_in(&self, id: &str) -> Result<(), String>;
    /// Removes a connection: the host revokes the sign-in and deletes its secret.
    fn connections_remove(&self, id: &str) -> Result<ConnectionList, String>;
    fn connections_enable(&self, id: &str, enabled: bool) -> Result<ConnectionList, String>;
    /// Connects to a custom server that is not saved yet and lists its tools.
    fn connections_test(&self, draft: &serde_json::Value) -> Result<Vec<Tool>, String>;
    fn connections_add(&self, draft: &serde_json::Value) -> Result<AddAnswer, String>;
    fn connections_update(&self, id: &str, draft: &serde_json::Value)
        -> Result<Connection, String>;
    /// The group "On this computer": the local-command servers of this computer and their states. Not offered by default.
    fn local_connections(&self) -> crate::connections::LocalSnapshot {
        crate::connections::LocalSnapshot::default()
    }
    /// Starts the draft's command on this computer, lists its tools and stops it. It does not need the switch.
    fn local_test(&self, _draft: &serde_json::Value) -> Result<Vec<Tool>, String> {
        Err(NO_LOCAL.into())
    }
    /// Adds a local-command server to this computer, or changes the one the draft's `id` names.
    fn local_save(&self, _draft: &serde_json::Value) -> Result<(), String> {
        Err(NO_LOCAL.into())
    }
    fn local_set_enabled(&self, _id: &str, _enabled: bool) -> Result<(), String> {
        Err(NO_LOCAL.into())
    }
    fn local_remove(&self, _id: &str) -> Result<(), String> {
        Err(NO_LOCAL.into())
    }
    fn usage(&self, days: u32) -> Result<Usage, String>;
    /// The models an agent offers, for the reply draft model menu.
    fn agent_models(&self, _agent: &str) -> Result<crate::onboarding_agent::AgentModels, String> {
        Err("The host does not list the models of an agent.".into())
    }
    /// Adds a fact to a memory page. Returns the fact's ref.
    fn add_fact(&self, page: &str, text: &str) -> Result<String, String>;
    fn forget_fact(&self, fact_ref: &str) -> Result<(), String>;
    fn export_memory(&self) -> Result<Vec<ExportFile>, String>;
    fn forget_all_memory(&self) -> Result<(), String>;
    fn clear_journal(&self) -> Result<(), String>;
    fn delete_captures(&self) -> Result<(), String>;
    fn review_inbox(&self) -> Result<(), String>;
    fn voice_test(&self) -> Result<VoiceTest, String>;
    fn devices(&self) -> Result<Vec<Device>, String>;
    /// Turns Screen text on or off for a device. The answer is the state the host holds.
    fn set_device_screen(&self, id: &str, enabled: bool) -> Result<bool, String>;
    /// A new single-use pairing code as the loopback link the host makes.
    fn devices_pairing(&self) -> Result<String, String> {
        Err("Pairing is not available on this host.".into())
    }
    fn device_revoke(&self, _id: &str) -> Result<(), String> {
        Err("Devices cannot be revoked on this host.".into())
    }
    /// Whether this app may give Full control to another device and revoke one: it is on the server's own computer or holds Full control.
    fn same_machine(&self) -> bool {
        false
    }
    /// Gives or takes back Full control for a desktop device. The answer is the state the server holds.
    fn set_device_full_control(&self, _id: &str, _granted: bool) -> Result<bool, String> {
        Err("Full control cannot be changed on this host.".into())
    }
    fn devices_revoke_others(&self) -> Result<(), String> {
        Err("Devices cannot be revoked on this host.".into())
    }
    fn screen_status(&self) -> Result<crate::screen::Status, String> {
        Err("Screen capture is not available on this host.".into())
    }
    fn screen_apps(&self) -> Result<Vec<crate::screen::SeenApp>, String> {
        Err("Screen capture is not available on this host.".into())
    }
    fn screen_extras(&self) -> Result<crate::screen::Extras, String> {
        Err("Screen capture is not available on this host.".into())
    }
    fn writing_drafts(&self) -> Result<crate::writing_style::DraftList, String> {
        Err("Recent drafts are not available on this host.".into())
    }
    fn screen_pause(&self, _pause: crate::screen::Pause) -> Result<crate::screen::Status, String> {
        Err("Screen capture is not available on this host.".into())
    }
    fn screen_resume(&self) -> Result<crate::screen::Status, String> {
        Err("Screen capture is not available on this host.".into())
    }
    fn set_project_rules(&self, _rules: &[(String, String)]) -> Result<Vec<(String, String)>, String> {
        Err("Project rules are not available on this host.".into())
    }
    fn devices_short_code(&self, _code: &str) -> Result<(bool, String), String> {
        Err("Pairing is not available on this host.".into())
    }
    fn devices_pair_mac(&self, _link: &str) -> Result<String, String> {
        Err("Syncing with another Mac is not available on this host.".into())
    }
    fn job_host(&self) -> Result<crate::devices::JobHosts, String> {
        Err("The background jobs host is not available on this host.".into())
    }
    /// The bundled skills and their state on the server's computer. `Ok(None)` is a server that has no such route.
    fn skills(&self) -> Result<Option<crate::skills::SkillsList>, String> {
        Ok(None)
    }
    fn install_skill(&self, _name: &str) -> Result<crate::skills::SkillAnswer, String> {
        Err("Skills are not available on this host.".into())
    }
    fn remove_skill(&self, _name: &str) -> Result<crate::skills::SkillAnswer, String> {
        Err("Skills are not available on this host.".into())
    }
    fn set_skills_auto_update(&self, _on: bool) -> Result<crate::skills::SkillsList, String> {
        Err("Skills are not available on this host.".into())
    }
    fn set_job_host(&self, _node: &str) -> Result<crate::devices::JobHosts, String> {
        Err("The background jobs host is not available on this host.".into())
    }
    /// Where sessions open and which agents are watched. `Ok(None)` is a server that is too old to know the route.
    fn session_settings(&self) -> Result<Option<crate::watch_sessions::SessionSettings>, String> {
        Ok(None)
    }
    fn put_session_settings(&self, _body: &serde_json::Value) -> Result<crate::watch_sessions::SessionSettings, String> {
        Err("Session settings are not available on this host.".into())
    }
    fn pet_records(&self) -> Result<Vec<PetRecord>, String> {
        Err("Pets are not available on this host.".into())
    }
    fn create_pet_record(&self, _name: &str, _harness: &str) -> Result<PetRecord, String> {
        Err("Pets are not available on this host.".into())
    }
    fn update_pet_record(&self, _id: &str, _patch: &serde_json::Value) -> Result<PetRecord, String> {
        Err("Pets are not available on this host.".into())
    }
    fn delete_pet_record(&self, _id: &str) -> Result<(), String> {
        Err("Pets are not available on this host.".into())
    }
    /// Makes the image the custom chat background. The answer is the host's settings.
    fn upload_background(&self, _bytes: &[u8]) -> Result<serde_json::Value, String> {
        Err("The background cannot be changed on this host.".into())
    }
    /// The gallery as one pet sees it. `agent` is `None` for the first pet.
    fn pet_gallery(&self, _agent: Option<&str>) -> Result<crate::models::PetChoiceList, String> {
        Err("Pet images are not available on this host.".into())
    }
    /// Makes the sheet of this id the image of that pet.
    fn pet_choose(&self, _id: &str, _agent: Option<&str>) -> Result<(), String> {
        Err("Pet images are not available on this host.".into())
    }
    /// Puts the pet back on its default image.
    fn pet_reset(&self, _agent: Option<&str>) -> Result<(), String> {
        Err("Pet images are not available on this host.".into())
    }
    /// Sends the bytes of a sheet to the host, which adds it to its pets folder and makes it the pet's image.
    fn pet_upload(&self, _name: &str, _bytes: &[u8], _agent: Option<&str>) -> Result<(), String> {
        Err("Pet images are not available on this host.".into())
    }
    /// The message that asks the chat to draw a pet.
    fn pet_build_prompt(&self, _description: &str) -> Result<String, String> {
        Err("Pet images are not available on this host.".into())
    }
    /// How many facts and pages the pet's memory holds.
    fn memory_counts(&self) -> Result<(usize, usize), String> {
        Err("Memory is not available on this host.".into())
    }
    /// The voices the speech server offers.
    fn voice_voices(&self) -> Result<Vec<crate::voice_page::Voice>, String> {
        Err(NO_VOICE.into())
    }
    /// Speaks one line on the host's server and returns the audio to play here.
    fn voice_preview(&self) -> Result<crate::voice_page::Preview, String> {
        Err(NO_VOICE.into())
    }
    fn word_list(&self) -> Result<Vec<crate::voice_page::Word>, String> {
        Err(NO_VOICE.into())
    }
    fn word_add(&self, _term: &str, _misheard: &[String]) -> Result<Vec<crate::voice_page::Word>, String> {
        Err(NO_VOICE.into())
    }
    fn word_update(&self, _id: &str, _term: &str, _misheard: &[String]) -> Result<Vec<crate::voice_page::Word>, String> {
        Err(NO_VOICE.into())
    }
    fn word_remove(&self, _id: &str) -> Result<Vec<crate::voice_page::Word>, String> {
        Err(NO_VOICE.into())
    }
    /// The on-device speech models of the host.
    fn speech_models(&self) -> Result<crate::speech_models::ModelsState, String> {
        Err(NO_MODELS.into())
    }
    fn speech_models_download(&self, _id: Option<&str>) -> Result<crate::speech_models::ModelsState, String> {
        Err(NO_MODELS.into())
    }
    fn speech_models_cancel(&self) -> Result<crate::speech_models::ModelsState, String> {
        Err(NO_MODELS.into())
    }
    fn speech_models_remove(&self, _id: Option<&str>) -> Result<crate::speech_models::ModelsState, String> {
        Err(NO_MODELS.into())
    }
    fn speech_models_warm_up(&self, _engine: &str) -> Result<crate::speech_models::ModelsState, String> {
        Err(NO_MODELS.into())
    }
    /// Settings > Models: the groups of models, or why there are none.
    fn models_page(&self) -> Result<crate::models_page::PageState, crate::models_page::ModelsError> {
        Err(crate::models_page::ModelsError::Unavailable)
    }
    fn models_action(&self, _verb: &str, _id: &str) -> Result<crate::models_page::PageState, crate::models_page::ModelsError> {
        Err(crate::models_page::ModelsError::Unavailable)
    }
    /// Settings, General: Claude Code, the built-in agent and the agent programs of the server's computer. An older server, or one
    /// that sets agents up in its own app, is `Unsupported`.
    fn agent_setup(&self) -> Result<crate::agent_setup::AgentSetup, crate::agent_setup::AgentSetupError> {
        Err(crate::agent_setup::AgentSetupError::Unsupported(404))
    }
    /// A button of those groups. The answer is the state after it.
    fn agent_setup_action(&self, _action: &crate::agent_setup::SetupAction) -> Result<crate::agent_setup::AgentSetup, crate::agent_setup::AgentSetupError> {
        Err(crate::agent_setup::AgentSetupError::Failed(NO_AGENT_SETUP.into()))
    }
    /// The Telegram bot's state.
    fn telegram_state(&self) -> Result<crate::telegram::TelegramState, String> {
        Err(NO_TELEGRAM.into())
    }
    /// Saves the bot token. An empty one removes it.
    fn telegram_token(&self, _token: &str) -> Result<crate::telegram::TelegramState, String> {
        Err(NO_TELEGRAM.into())
    }
    /// Asks Telegram who the saved token belongs to.
    fn telegram_test(&self) -> Result<(bool, String), String> {
        Err(NO_TELEGRAM.into())
    }
    fn telegram_decide(&self, _id: i64, _allow: bool) -> Result<crate::telegram::TelegramState, String> {
        Err(NO_TELEGRAM.into())
    }
    fn telegram_add_user(&self, _id: i64) -> Result<crate::telegram::TelegramState, String> {
        Err(NO_TELEGRAM.into())
    }
    fn telegram_remove_user(&self, _id: i64) -> Result<crate::telegram::TelegramState, String> {
        Err(NO_TELEGRAM.into())
    }
    /// Where `config.json` is on the host's computer.
    fn settings_file(&self) -> Result<String, String> {
        Err("config.json is not available on this host.".into())
    }
    /// The Meetings page's speaker list, stored voices and Keep recordings.
    fn meeting_state(&self) -> Result<crate::meeting_page::MeetingState, String> {
        Err(NO_MEETINGS.into())
    }
    /// Names or dismisses a speaker, renames or forgets a voice, or sets Keep recordings. The answer is the new state.
    fn meeting_action(&self, _action: &crate::meeting_page::MeetingAction) -> Result<crate::meeting_page::MeetingState, String> {
        Err(NO_MEETINGS.into())
    }
    /// The key that seals the stored voices, as text for the clipboard.
    fn meeting_voice_key(&self) -> Result<String, String> {
        Err(NO_MEETINGS.into())
    }
    /// The WAV clip of a speaker to play here.
    fn meeting_clip(&self, _speaker: i64) -> Result<Vec<u8>, String> {
        Err(NO_MEETINGS.into())
    }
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
    fn api_keys(&self) -> Result<crate::api_keys::KeyList, crate::api_keys::KeysError> {
        Client::api_keys(self).map_err(|e| match e {
            // An older server has no such route. The Swift Mac app's own server has no secret store, so it answers 503.
            ClientError::Api { status: status @ (404 | 503), .. } => crate::api_keys::KeysError::Unsupported(status),
            other => crate::api_keys::KeysError::Failed(host_message(&other)),
        })
    }
    fn add_api_key(&self, title: &str, value: &str, feature: Option<&str>) -> Result<crate::api_keys::KeyList, String> {
        Client::add_api_key(self, title, value, feature).map_err(|e| host_message(&e))
    }
    fn rename_api_key(&self, id: &str, title: &str) -> Result<crate::api_keys::KeyList, String> {
        Client::rename_api_key(self, id, title).map_err(|e| host_message(&e))
    }
    fn replace_api_key(&self, id: &str, value: &str) -> Result<crate::api_keys::KeyList, String> {
        Client::replace_api_key(self, id, value).map_err(|e| host_message(&e))
    }
    fn remove_api_key(&self, id: &str) -> Result<crate::api_keys::KeyList, String> {
        Client::remove_api_key(self, id).map_err(|e| host_message(&e))
    }
    fn select_api_key(&self, feature: &str, id: Option<&str>) -> Result<crate::api_keys::KeyList, String> {
        Client::select_api_key(self, feature, id).map_err(|e| host_message(&e))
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
    fn composio_connect(&self, slug: &str) -> Result<ConnectAnswer, String> {
        Client::composio_connect(self, slug).map_err(|e| host_message(&e))
    }
    fn composio_catalog(&self) -> Result<Catalog, String> {
        Client::composio_catalog(self).map_err(|e| host_message(&e))
    }
    fn composio_search(&self, query: &str) -> Result<Vec<CatalogApp>, String> {
        Client::composio_search(self, query).map_err(|e| host_message(&e))
    }
    fn composio_sign_in(&self) -> Result<String, String> {
        Client::composio_sign_in(self).map_err(|e| host_message(&e))
    }
    fn composio_cancel_sign_in(&self) -> Result<(), String> {
        Client::composio_cancel_sign_in(self).map_err(|e| host_message(&e))
    }
    fn composio_disconnect(&self, slug: &str) -> Result<Status, String> {
        Client::composio_disconnect(self, slug).map_err(|e| host_message(&e))
    }
    fn connections(&self, check: bool) -> Result<ConnectionList, String> {
        Client::connections(self, check).map_err(|e| host_message(&e))
    }
    fn connections_connect(&self, slug: &str) -> Result<ConnectAnswer, String> {
        Client::connections_connect(self, slug).map_err(|e| host_message(&e))
    }
    fn connections_sign_in(&self, id: &str) -> Result<SignInState, String> {
        Client::connections_sign_in(self, id).map_err(|e| host_message(&e))
    }
    fn connections_cancel_sign_in(&self, id: &str) -> Result<(), String> {
        Client::connections_cancel_sign_in(self, id).map_err(|e| host_message(&e))
    }
    fn connections_remove(&self, id: &str) -> Result<ConnectionList, String> {
        Client::connections_remove(self, id).map_err(|e| host_message(&e))
    }
    fn connections_enable(&self, id: &str, enabled: bool) -> Result<ConnectionList, String> {
        Client::connections_enable(self, id, enabled).map_err(|e| host_message(&e))
    }
    fn connections_test(&self, draft: &serde_json::Value) -> Result<Vec<Tool>, String> {
        Client::connections_test(self, draft).map_err(|e| host_message(&e))
    }
    fn connections_add(&self, draft: &serde_json::Value) -> Result<AddAnswer, String> {
        Client::connections_add(self, draft).map_err(|e| host_message(&e))
    }
    fn connections_update(&self, id: &str, draft: &serde_json::Value) -> Result<Connection, String> {
        Client::connections_update(self, id, draft).map_err(|e| host_message(&e))
    }
    fn local_connections(&self) -> crate::connections::LocalSnapshot {
        crate::device_tools::service::global().local_snapshot()
    }
    fn local_test(&self, draft: &serde_json::Value) -> Result<Vec<Tool>, String> {
        crate::device_tools::service::global().local_test(draft)
    }
    fn local_save(&self, draft: &serde_json::Value) -> Result<(), String> {
        crate::device_tools::service::global().local_save(draft)
    }
    fn local_set_enabled(&self, id: &str, enabled: bool) -> Result<(), String> {
        crate::device_tools::service::global().local_set_enabled(id, enabled)
    }
    fn local_remove(&self, id: &str) -> Result<(), String> {
        crate::device_tools::service::global().local_remove(id)
    }
    fn agent_models(&self, agent: &str) -> Result<crate::onboarding_agent::AgentModels, String> {
        Client::agent_models(self, agent).map_err(|e| host_message(&e))
    }
    fn usage(&self, days: u32) -> Result<Usage, String> {
        Client::usage(self, days).map_err(|e| host_message(&e))
    }
    fn add_fact(&self, page: &str, text: &str) -> Result<String, String> {
        Client::add_fact(self, page, text).map_err(|e| host_message(&e))
    }
    fn forget_fact(&self, fact_ref: &str) -> Result<(), String> {
        Client::forget_fact(self, fact_ref).map_err(|e| host_message(&e))
    }
    fn export_memory(&self) -> Result<Vec<ExportFile>, String> {
        Client::export_memory(self).map_err(|e| host_message(&e))
    }
    fn forget_all_memory(&self) -> Result<(), String> {
        Client::forget_all_memory(self).map_err(|e| host_message(&e))
    }
    fn clear_journal(&self) -> Result<(), String> {
        Client::clear_journal(self).map_err(|e| host_message(&e))
    }
    fn delete_captures(&self) -> Result<(), String> {
        Client::delete_captures(self).map_err(|e| host_message(&e))
    }
    fn review_inbox(&self) -> Result<(), String> {
        Client::review_inbox(self).map_err(|e| host_message(&e))
    }
    fn voice_test(&self) -> Result<VoiceTest, String> {
        Client::voice_test(self).map_err(|e| host_message(&e))
    }
    fn devices(&self) -> Result<Vec<Device>, String> {
        Client::devices(self).map_err(|e| host_message(&e))
    }
    fn devices_pairing(&self) -> Result<String, String> {
        Client::devices_pairing(self).map_err(|e| host_message(&e))
    }
    fn device_revoke(&self, id: &str) -> Result<(), String> {
        Client::device_revoke(self, id).map_err(|e| host_message(&e))
    }
    fn same_machine(&self) -> bool {
        Client::device_me(self).map(|me| me.may_act()).unwrap_or(false)
    }
    fn set_device_full_control(&self, id: &str, granted: bool) -> Result<bool, String> {
        Client::set_device_full_control(self, id, granted).map_err(|e| host_message(&e))
    }
    fn screen_status(&self) -> Result<crate::screen::Status, String> {
        Client::screen_status(self).map_err(|e| host_message(&e))
    }
    fn screen_apps(&self) -> Result<Vec<crate::screen::SeenApp>, String> {
        Client::screen_apps(self).map_err(|e| host_message(&e))
    }
    fn screen_extras(&self) -> Result<crate::screen::Extras, String> {
        Client::screen_extras(self).map_err(|e| host_message(&e))
    }
    fn writing_drafts(&self) -> Result<crate::writing_style::DraftList, String> {
        Client::writing_drafts(self).map_err(|e| host_message(&e))
    }
    fn screen_pause(&self, pause: crate::screen::Pause) -> Result<crate::screen::Status, String> {
        Client::screen_pause(self, pause).map_err(|e| host_message(&e))
    }
    fn screen_resume(&self) -> Result<crate::screen::Status, String> {
        Client::screen_resume(self).map_err(|e| host_message(&e))
    }
    fn set_project_rules(&self, rules: &[(String, String)]) -> Result<Vec<(String, String)>, String> {
        Client::set_project_rules(self, rules).map_err(|e| host_message(&e))
    }
    fn devices_short_code(&self, code: &str) -> Result<(bool, String), String> {
        Client::devices_short_code(self, code).map_err(|e| host_message(&e))
    }
    fn devices_pair_mac(&self, link: &str) -> Result<String, String> {
        Client::devices_pair_mac(self, link).map_err(|e| host_message(&e))
    }
    fn job_host(&self) -> Result<crate::devices::JobHosts, String> {
        Client::job_host(self).map_err(|e| host_message(&e))
    }
    fn skills(&self) -> Result<Option<crate::skills::SkillsList>, String> {
        Client::skills(self).map_err(|e| host_message(&e))
    }
    fn install_skill(&self, name: &str) -> Result<crate::skills::SkillAnswer, String> {
        Client::install_skill(self, name).map_err(|e| host_message(&e))
    }
    fn remove_skill(&self, name: &str) -> Result<crate::skills::SkillAnswer, String> {
        Client::remove_skill(self, name).map_err(|e| host_message(&e))
    }
    fn set_skills_auto_update(&self, on: bool) -> Result<crate::skills::SkillsList, String> {
        Client::set_skills_auto_update(self, on).map_err(|e| host_message(&e))
    }
    fn set_job_host(&self, node: &str) -> Result<crate::devices::JobHosts, String> {
        Client::set_job_host(self, node).map_err(|e| host_message(&e))
    }
    fn session_settings(&self) -> Result<Option<crate::watch_sessions::SessionSettings>, String> {
        Client::session_settings(self).map_err(|e| host_message(&e))
    }
    fn put_session_settings(&self, body: &serde_json::Value) -> Result<crate::watch_sessions::SessionSettings, String> {
        Client::put_session_settings(self, body).map_err(|e| host_message(&e))
    }
    fn devices_revoke_others(&self) -> Result<(), String> {
        Client::devices_revoke_others(self).map_err(|e| host_message(&e))
    }
    fn set_device_screen(&self, id: &str, enabled: bool) -> Result<bool, String> {
        Client::set_device_screen(self, id, enabled).map_err(|e| host_message(&e))
    }
    fn pet_records(&self) -> Result<Vec<PetRecord>, String> {
        Client::pet_records(self).map_err(|e| host_message(&e))
    }
    fn create_pet_record(&self, name: &str, harness: &str) -> Result<PetRecord, String> {
        Client::create_pet_record(self, name, harness).map_err(|e| host_message(&e))
    }
    fn update_pet_record(&self, id: &str, patch: &serde_json::Value) -> Result<PetRecord, String> {
        Client::update_pet_record(self, id, patch).map_err(|e| host_message(&e))
    }
    fn delete_pet_record(&self, id: &str) -> Result<(), String> {
        Client::delete_pet_record(self, id).map_err(|e| host_message(&e))
    }
    fn upload_background(&self, bytes: &[u8]) -> Result<serde_json::Value, String> {
        Client::upload_background(self, bytes).map_err(|e| host_message(&e))
    }
    fn pet_gallery(&self, agent: Option<&str>) -> Result<crate::models::PetChoiceList, String> {
        Client::pets_for(self, agent).map_err(|e| host_message(&e))
    }
    fn pet_choose(&self, id: &str, agent: Option<&str>) -> Result<(), String> {
        Client::select_pet_for(self, id, agent).map_err(|e| host_message(&e))
    }
    fn pet_reset(&self, agent: Option<&str>) -> Result<(), String> {
        Client::reset_pet(self, agent).map_err(|e| host_message(&e))
    }
    fn pet_upload(&self, name: &str, bytes: &[u8], agent: Option<&str>) -> Result<(), String> {
        Client::upload_pet(self, name, bytes, agent).map_err(|e| host_message(&e))
    }
    fn pet_build_prompt(&self, description: &str) -> Result<String, String> {
        Client::pet_build_prompt(self, description).map_err(|e| host_message(&e))
    }
    fn voice_voices(&self) -> Result<Vec<crate::voice_page::Voice>, String> {
        Client::voice_voices(self).map_err(|e| host_message(&e))
    }
    fn voice_preview(&self) -> Result<crate::voice_page::Preview, String> {
        Client::voice_preview(self).map_err(|e| host_message(&e))
    }
    fn word_list(&self) -> Result<Vec<crate::voice_page::Word>, String> {
        Client::word_list(self).map_err(|e| host_message(&e))
    }
    fn word_add(&self, term: &str, misheard: &[String]) -> Result<Vec<crate::voice_page::Word>, String> {
        Client::word_add(self, term, misheard).map_err(|e| host_message(&e))
    }
    fn word_update(&self, id: &str, term: &str, misheard: &[String]) -> Result<Vec<crate::voice_page::Word>, String> {
        Client::word_update(self, id, term, misheard).map_err(|e| host_message(&e))
    }
    fn word_remove(&self, id: &str) -> Result<Vec<crate::voice_page::Word>, String> {
        Client::word_remove(self, id).map_err(|e| host_message(&e))
    }
    fn speech_models(&self) -> Result<crate::speech_models::ModelsState, String> {
        Client::speech_models(self).map_err(|e| host_message(&e))
    }
    fn speech_models_download(&self, id: Option<&str>) -> Result<crate::speech_models::ModelsState, String> {
        Client::speech_models_post(self, "download", serde_json::json!({ "id": id }), id.is_some()).map_err(|e| host_message(&e))
    }
    fn speech_models_cancel(&self) -> Result<crate::speech_models::ModelsState, String> {
        Client::speech_models_post(self, "cancel", serde_json::json!({}), false).map_err(|e| host_message(&e))
    }
    fn speech_models_remove(&self, id: Option<&str>) -> Result<crate::speech_models::ModelsState, String> {
        Client::speech_models_post(self, "remove", serde_json::json!({ "id": id, "confirm": true }), id.is_some()).map_err(|e| host_message(&e))
    }
    fn speech_models_warm_up(&self, engine: &str) -> Result<crate::speech_models::ModelsState, String> {
        Client::speech_models_post(self, "warm-up", serde_json::json!({ "engine": engine }), true).map_err(|e| host_message(&e))
    }
    fn agent_setup(&self) -> Result<crate::agent_setup::AgentSetup, crate::agent_setup::AgentSetupError> {
        Client::agent_setup(self).map_err(agent_setup_error)
    }
    fn agent_setup_action(&self, action: &crate::agent_setup::SetupAction) -> Result<crate::agent_setup::AgentSetup, crate::agent_setup::AgentSetupError> {
        Client::agent_setup_action(self, action).map_err(agent_setup_error)
    }
    fn models_page(&self) -> Result<crate::models_page::PageState, crate::models_page::ModelsError> {
        Client::models_page(self).map_err(models_error)
    }
    fn models_action(&self, verb: &str, id: &str) -> Result<crate::models_page::PageState, crate::models_page::ModelsError> {
        Client::models_post(self, verb, id).map_err(models_error)
    }
    fn telegram_state(&self) -> Result<crate::telegram::TelegramState, String> {
        Client::telegram_state(self).map_err(|e| host_message(&e))
    }
    fn telegram_token(&self, token: &str) -> Result<crate::telegram::TelegramState, String> {
        Client::telegram_token(self, token).map_err(|e| host_message(&e))
    }
    fn telegram_test(&self) -> Result<(bool, String), String> {
        Client::telegram_test(self).map_err(|e| host_message(&e))
    }
    fn telegram_decide(&self, id: i64, allow: bool) -> Result<crate::telegram::TelegramState, String> {
        Client::telegram_decide(self, id, allow).map_err(|e| host_message(&e))
    }
    fn telegram_add_user(&self, id: i64) -> Result<crate::telegram::TelegramState, String> {
        Client::telegram_add_user(self, id).map_err(|e| host_message(&e))
    }
    fn telegram_remove_user(&self, id: i64) -> Result<crate::telegram::TelegramState, String> {
        Client::telegram_remove_user(self, id).map_err(|e| host_message(&e))
    }
    fn memory_counts(&self) -> Result<(usize, usize), String> {
        let pages = Client::memory(self).map_err(|e| host_message(&e))?;
        Ok((pages.iter().map(|p| p.fact_count).sum(), pages.len()))
    }
    fn settings_file(&self) -> Result<String, String> {
        Client::settings_file(self).map_err(|e| host_message(&e))
    }
    fn meeting_state(&self) -> Result<crate::meeting_page::MeetingState, String> {
        Client::meeting_state(self).map_err(|e| host_message(&e))
    }
    fn meeting_action(&self, action: &crate::meeting_page::MeetingAction) -> Result<crate::meeting_page::MeetingState, String> {
        Client::meeting_action(self, action).map_err(|e| host_message(&e))
    }
    fn meeting_voice_key(&self) -> Result<String, String> {
        Client::meeting_voice_key(self).map_err(|e| host_message(&e))
    }
    fn meeting_clip(&self, speaker: i64) -> Result<Vec<u8>, String> {
        Client::meeting_clip(self, speaker).map_err(|e| host_message(&e))
    }
}

const NO_API_KEYS: &str = "API keys are not available on this host.";
const NO_AGENT_SETUP: &str = "Setting up agents is not available on this host.";
const NO_MODELS: &str = "On-device speech models are not available on this host.";
const NO_VOICE: &str = "Voice is not available on this host.";
const NO_TELEGRAM: &str = "Telegram is not available on this host.";
const NO_LOCAL: &str = "Connections on this computer are not available on this host.";
const NO_MEETINGS: &str = "Meeting recording is not available on this host.";

/// What the Data section of Memory says: "6 facts on 4 pages".
pub fn memory_summary(facts: usize, pages: usize) -> String {
    let word = |n: usize, one: &str, many: &str| format!("{n} {}", if n == 1 { one } else { many });
    format!("{} on {}", word(facts, "fact", "facts"), word(pages, "page", "pages"))
}

/// The models of the new tabs. A tab reads what it shows when it opens.
#[derive(Debug, Clone, Default)]
pub struct PagesModel {
    pub form: SettingsForm,
    pub prompts: PromptsModel,
    pub writing: WritingModel,
    pub connections: ConnectionsModel,
    /// The saved API keys, read when the API keys page or a drop-down of a key opens.
    pub api_keys: crate::api_keys::ApiKeysModel,
    pub usage: UsageModel,
    pub data: DataModel,
    pub skills: crate::skills::SkillsModel,
    pub devices: DevicesModel,
    pub pets: PetRecordsModel,
    /// The image gallery of the pet whose details are open.
    pub gallery: crate::pet_gallery::PetGalleryModel,
    /// "6 facts on 4 pages", once the Memory tab has read it.
    pub memory_summary: Option<String>,
    pub telegram: crate::telegram::TelegramModel,
    /// Settings, General: where Open goes and which coding agents are watched.
    pub sessions: crate::watch_sessions::SessionsModel,
    /// The Meetings tab's speakers, stored voices and Keep recordings.
    pub meetings: crate::meeting_page::MeetingModel,
    /// The recorder's state, for the Start buttons of the Meetings tab.
    pub live: crate::meeting_live::LiveModel,
    pub voice: crate::voice_page::VoiceModel,
    pub models: crate::speech_models::ModelsModel,
    /// The Models tab.
    pub models_page: crate::models_page::ModelsPageModel,
    /// Settings, General: Claude Code, the built-in agent and the agent programs.
    pub agent_setup: crate::agent_setup::AgentSetupModel,
    /// The Desktop agent tab (macOS). Its rows come from `form`.
    pub desktop_agent: crate::desktop_agent_settings::DesktopAgentModel,
    /// The capture status of the Screen tab, or the host's refusal.
    pub screen: Option<Result<crate::screen::Status, String>>,
    /// The apps capture has stored text of, for the Add app menu. Empty when the host lists none.
    pub screen_apps: Vec<crate::screen::SeenApp>,
    /// Last skipped and Recent actions of the Screen tab. Empty when the host has none.
    pub screen_extras: crate::screen::Extras,
    /// The models each agent offers, by agent id, for the reply draft model menu. Read when General opens and when the agent changes.
    pub reply_models: std::collections::HashMap<String, Vec<crate::onboarding_agent::ModelChoice>>,
}

impl PagesModel {
    pub fn new() -> Self {
        Self::default()
    }

    /// Reads the models of `agent` for the reply draft model menu. A host that cannot list them leaves the menu with its fixed entries.
    pub fn load_reply_models(&mut self, host: &dyn PagesHost, agent: &str) {
        let models = match host.agent_models(agent) {
            Ok(answer) if answer.available => answer.models,
            _ => Vec::new(),
        };
        self.reply_models.insert(agent.to_string(), models);
    }

    /// Chooses who writes reply drafts (`None` is the chat's own agent) and reads the models of the agent that will write them.
    /// `chat_agent` is the chat's agent, used when none is chosen.
    pub fn set_reply_agent(&mut self, host: &dyn PagesHost, agent: Option<&str>, chat_agent: &str) {
        self.form.set_agent(host, "replyDraft.agent", agent);
        self.load_reply_models(host, agent.unwrap_or(chat_agent));
    }

    /// Pauses screen capture. The status the host answers replaces the one shown.
    pub fn pause_screen(&mut self, host: &dyn PagesHost, pause: crate::screen::Pause) {
        self.screen = Some(host.screen_pause(pause));
    }

    pub fn resume_screen(&mut self, host: &dyn PagesHost) {
        self.screen = Some(host.screen_resume());
    }

    /// Runs a button of the Models tab. Use also reads the settings and the older speech-models state again, so the Voice page's
    /// engine select shows the new choice.
    pub fn models_run(&mut self, host: &dyn PagesHost, action: &crate::models_page::RowAction, id: &str) {
        self.models_page.run(host, action, id);
        if *action == crate::models_page::RowAction::Use {
            self.form.load(host);
            self.models.load(host);
        }
    }

    /// Reads what `tab` shows from the host.
    pub fn load_tab(&mut self, tab: SettingsTab, host: &dyn PagesHost) {
        self.data.clear();
        // The page and the drop-downs of Voice, Connect apps and Integrations read the same list.
        if matches!(tab, SettingsTab::ApiKeys | SettingsTab::Voice | SettingsTab::Connections | SettingsTab::Integrations) {
            self.api_keys.load(host);
        }
        match tab {
            SettingsTab::General => {
                self.form.load(host);
                self.pets.load(host);
                self.skills.load(host);
                self.sessions.load(host);
                self.agent_setup.load(host);
            }
            SettingsTab::Memory => {
                self.form.load(host);
                self.memory_summary = host.memory_counts().ok().map(|(facts, pages)| memory_summary(facts, pages));
            }
            SettingsTab::Voice => {
                self.form.load(host);
                let on = self.form.bool("voice.enabled");
                self.voice.load(host, on);
                self.models.load(host);
            }
            SettingsTab::Models => {
                self.models_page.confirm = None;
                self.models_page.load(host);
            }
            // The page reads its settings and the agent's routes itself, because it needs to know where the server is.
            SettingsTab::DesktopAgent => {}
            SettingsTab::Automations
            | SettingsTab::Inbox
            | SettingsTab::Meetings
            | SettingsTab::Screen => {
                self.form.load(host);
                if tab == SettingsTab::Meetings {
                    self.meetings.load(host);
                }
                if tab == SettingsTab::Screen {
                    self.screen = Some(host.screen_status());
                    self.screen_apps = host.screen_apps().unwrap_or_default();
                    self.screen_extras = host.screen_extras().unwrap_or_default();
                }
            }
            // Read from the system, or from the desktop app's own settings, not the host.
            SettingsTab::Permissions | SettingsTab::Shortcuts => {}
            SettingsTab::ApiKeys => {
                // The server's name for its computer is in its settings.
                self.form.load(host);
                self.api_keys.set_machine_name(self.form.text("remote.machineName"));
            }
            SettingsTab::Prompts => self.prompts.load(host),
            SettingsTab::WritingStyle => self.writing.load(host),
            SettingsTab::Connections => {
                self.connections.load(host, false);
                self.connections.load_catalog(host);
            }
            SettingsTab::Usage => self.usage.load(host),
            SettingsTab::Devices => {
                self.devices.load(host);
                self.devices.load_job_hosts(host);
            }
            SettingsTab::Integrations => {
                self.form.load(host);
                self.telegram.load(host);
            }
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
        /// The connections made straight to a server, as the host lists them.
        pub connection_list: RefCell<ConnectionList>,
        /// What a check of a direct or custom sign-in answers.
        pub sign_in_state: RefCell<SignInState>,
        /// The tools a test of a custom server finds.
        pub tools: RefCell<Vec<Tool>>,
        /// The drafts sent to test, add and update a custom server, as the host got them.
        pub drafts: RefCell<Vec<Value>>,
        pub catalog: RefCell<Catalog>,
        /// Every app a search can find, picked or not.
        pub catalog_search: RefCell<Vec<CatalogApp>>,
        pub usage: RefCell<Usage>,
        pub calls: RefCell<Vec<String>>,
        pub fail: RefCell<Option<String>>,
        pub export: RefCell<Vec<ExportFile>>,
        pub voice_test: RefCell<VoiceTest>,
        /// Refs handed out by `add_fact`, in order, as `fact_1`, `fact_2`.
        pub facts: RefCell<Vec<(String, String, String)>>,
        /// A call that fails while the others work: its name as it is recorded in `calls`, with the message.
        pub fail_call: RefCell<Option<(String, String)>>,
        pub devices: RefCell<Vec<Device>>,
        /// Whether the fake app is on the server's computer.
        pub same_machine: std::cell::Cell<bool>,
        pub pet_records: RefCell<Vec<PetRecord>>,
        /// What the pet image gallery answers.
        pub gallery: RefCell<Option<crate::models::PetChoiceList>>,
        pub meeting: RefCell<crate::meeting_page::MeetingState>,
        /// What the group "On this computer" shows, and the drafts that went to this computer's own store.
        pub local: RefCell<crate::connections::LocalSnapshot>,
        pub local_drafts: RefCell<Vec<Value>>,
        /// The skills the host lists. None is a server without the routes.
        pub skills: RefCell<Option<crate::skills::SkillsList>>,
        /// What an install or a remove answers.
        pub skill_answer: RefCell<crate::skills::SkillAnswer>,
        /// The saved API keys the fake server holds (no values), and the status an older server answers instead of them.
        pub keys: RefCell<crate::api_keys::KeyList>,
        pub keys_unsupported: RefCell<Option<u16>>,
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
                connection_list: RefCell::new(ConnectionList::default()),
                sign_in_state: RefCell::new(SignInState { state: "waiting".into(), ..Default::default() }),
                tools: RefCell::new(Vec::new()),
                drafts: RefCell::new(Vec::new()),
                catalog: RefCell::new(Catalog::default()),
                catalog_search: RefCell::new(Vec::new()),
                usage: RefCell::new(Usage::default()),
                calls: RefCell::new(Vec::new()),
                fail: RefCell::new(None),
                export: RefCell::new(Vec::new()),
                voice_test: RefCell::new(VoiceTest { ok: true, message: "Connected.".into() }),
                facts: RefCell::new(Vec::new()),
                fail_call: RefCell::new(None),
                devices: RefCell::new(Vec::new()),
                same_machine: std::cell::Cell::new(false),
                pet_records: RefCell::new(Vec::new()),
                gallery: RefCell::new(None),
                meeting: RefCell::new(crate::meeting_page::MeetingState::default()),
                local: RefCell::new(crate::connections::LocalSnapshot::default()),
                local_drafts: RefCell::new(Vec::new()),
                skills: RefCell::new(None),
                skill_answer: RefCell::new(Default::default()),
                keys: RefCell::new(crate::api_keys::KeyList::default()),
                keys_unsupported: RefCell::new(None),
            }
        }

        /// The features the fake server's API keys list knows, as `(use, name)`.
        pub fn seed_api_keys(&self, features: &[(&str, &str)]) {
            self.keys.borrow_mut().features = features
                .iter()
                .map(|(feature, name)| crate::api_keys::Feature { feature: feature.to_string(), name: name.to_string(), selected: None, choices: Vec::new() })
                .collect();
        }

        /// What the server answers: each row lists the features that selected it, and each feature the keys it may pick.
        fn answer_keys(&self, affected: Vec<String>) -> crate::api_keys::KeyList {
            let mut list = self.keys.borrow_mut();
            let names: Vec<(String, String)> = list.features.iter().map(|f| (f.feature.clone(), f.name.clone())).collect();
            let selected: Vec<(String, Option<String>)> = list.features.iter().map(|f| (f.feature.clone(), f.selected.clone())).collect();
            for row in list.keys.iter_mut() {
                row.used_by = selected
                    .iter()
                    .filter(|(_, id)| id.as_deref() == Some(row.id.as_str()))
                    .filter_map(|(feature, _)| names.iter().find(|(f, _)| f == feature))
                    .map(|(feature, name)| crate::api_keys::KeyUse { feature: feature.clone(), name: name.clone() })
                    .collect();
            }
            let ids: Vec<String> = list.keys.iter().map(|k| k.id.clone()).collect();
            for feature in list.features.iter_mut() {
                feature.choices = ids.clone();
            }
            crate::api_keys::KeyList { affected, ..list.clone() }
        }

        fn check(&self, call: String) -> Result<(), String> {
            if let Some((name, message)) = self.fail_call.borrow().clone() {
                if call.starts_with(&name) {
                    self.calls.borrow_mut().push(call);
                    return Err(message);
                }
            }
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
        fn skills(&self) -> Result<Option<crate::skills::SkillsList>, String> {
            self.check("skills".into())?;
            Ok(self.skills.borrow().clone())
        }
        fn install_skill(&self, name: &str) -> Result<crate::skills::SkillAnswer, String> {
            self.check(format!("install_skill {name}"))?;
            Ok(self.skill_answer.borrow().clone())
        }
        fn remove_skill(&self, name: &str) -> Result<crate::skills::SkillAnswer, String> {
            self.check(format!("remove_skill {name}"))?;
            Ok(self.skill_answer.borrow().clone())
        }
        fn set_skills_auto_update(&self, on: bool) -> Result<crate::skills::SkillsList, String> {
            self.check(format!("set_skills_auto_update {on}"))?;
            Ok(self.skills.borrow().clone().unwrap_or_default())
        }
        fn api_keys(&self) -> Result<crate::api_keys::KeyList, crate::api_keys::KeysError> {
            self.check("api_keys".into())?;
            if let Some(status) = *self.keys_unsupported.borrow() {
                return Err(crate::api_keys::KeysError::Unsupported(status));
            }
            Ok(self.answer_keys(Vec::new()))
        }
        fn add_api_key(&self, title: &str, _value: &str, feature: Option<&str>) -> Result<crate::api_keys::KeyList, String> {
            // The value is never recorded, so a test can tell it stays out of every call.
            self.check(format!("api_key_add {title} {}", feature.unwrap_or("-")))?;
            {
                let mut list = self.keys.borrow_mut();
                if list.keys.iter().any(|k| k.title.to_lowercase() == title.trim().to_lowercase()) {
                    return Err(format!("A key titled \"{}\" already exists. Pick another title.", title.trim()));
                }
                let id = format!("key-{}", list.keys.len() + 1);
                list.keys.push(crate::api_keys::KeyRow { id: id.clone(), title: title.trim().into(), used_by: Vec::new() });
                if let Some(f) = list.features.iter_mut().find(|f| Some(f.feature.as_str()) == feature) {
                    f.selected = Some(id);
                }
            }
            Ok(self.answer_keys(Vec::new()))
        }
        fn rename_api_key(&self, id: &str, title: &str) -> Result<crate::api_keys::KeyList, String> {
            self.check(format!("api_key_rename {id} {title}"))?;
            if let Some(row) = self.keys.borrow_mut().keys.iter_mut().find(|k| k.id == id) {
                row.title = title.trim().into();
            }
            Ok(self.answer_keys(Vec::new()))
        }
        fn replace_api_key(&self, id: &str, _value: &str) -> Result<crate::api_keys::KeyList, String> {
            self.check(format!("api_key_replace {id}"))?;
            Ok(self.answer_keys(Vec::new()))
        }
        fn remove_api_key(&self, id: &str) -> Result<crate::api_keys::KeyList, String> {
            self.check(format!("api_key_remove {id}"))?;
            let affected: Vec<String> = {
                let mut list = self.keys.borrow_mut();
                list.keys.retain(|k| k.id != id);
                let mut names = Vec::new();
                for f in list.features.iter_mut().filter(|f| f.selected.as_deref() == Some(id)) {
                    f.selected = None;
                    names.push(f.name.clone());
                }
                names
            };
            Ok(self.answer_keys(affected))
        }
        fn select_api_key(&self, feature: &str, id: Option<&str>) -> Result<crate::api_keys::KeyList, String> {
            self.check(format!("api_key_select {feature} {}", id.unwrap_or("-")))?;
            if let Some(f) = self.keys.borrow_mut().features.iter_mut().find(|f| f.feature == feature) {
                f.selected = id.map(str::to_string);
            }
            Ok(self.answer_keys(Vec::new()))
        }
        fn meeting_state(&self) -> Result<crate::meeting_page::MeetingState, String> {
            self.check("meeting_state".into())?;
            Ok(self.meeting.borrow().clone())
        }
        fn meeting_action(&self, action: &crate::meeting_page::MeetingAction) -> Result<crate::meeting_page::MeetingState, String> {
            use crate::meeting_page::MeetingAction as A;
            self.check(format!("meeting_action {action:?}"))?;
            let mut state = self.meeting.borrow_mut();
            match action {
                A::KeepRecordings(id) => state.keep_recordings = id.clone(),
                A::Name { speaker, .. } | A::Dismiss { speaker, .. } => state.speakers.retain(|s| s.id != *speaker),
                A::RegenerateSummary => state.regenerating_summary = true,
                A::RenameVoice { id, name } => state.voices.iter_mut().filter(|v| v.id == *id).for_each(|v| v.name = name.clone()),
                A::ForgetVoice(id) => state.voices.retain(|v| v.id != *id),
                A::ForgetAllVoices => state.voices.clear(),
                A::EnterVoiceKey(_) => state.unreadable_voices = 0,
            }
            Ok(state.clone())
        }
        fn meeting_voice_key(&self) -> Result<String, String> {
            self.check("meeting_voice_key".into())?;
            Ok("fake-voice-key".into())
        }
        fn meeting_clip(&self, speaker: i64) -> Result<Vec<u8>, String> {
            self.check(format!("meeting_clip {speaker}"))?;
            Ok(vec![1, 2, 3])
        }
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
        fn composio_sign_in(&self) -> Result<String, String> {
            self.check("composio_sign_in".into())?;
            self.composio.borrow_mut().state = "signing_in".into();
            Ok("https://auth.composio.dev/authorize?client_id=c".into())
        }
        fn composio_cancel_sign_in(&self) -> Result<(), String> {
            self.check("composio_cancel_sign_in".into())?;
            self.composio.borrow_mut().state = "signed_out".into();
            Ok(())
        }
        fn composio_connect(&self, slug: &str) -> Result<ConnectAnswer, String> {
            self.check(format!("composio_connect {slug}"))?;
            if self.composio.borrow().apps.iter().any(|a| a.slug == slug && a.connected) {
                return Ok(ConnectAnswer { url: None, connected: true, sign_in: None });
            }
            Ok(ConnectAnswer { url: Some(format!("https://connect.example.com/{slug}")), connected: false, sign_in: None })
        }
        fn composio_catalog(&self) -> Result<Catalog, String> {
            self.check("composio_catalog".into())?;
            Ok(self.catalog.borrow().clone())
        }
        fn composio_search(&self, query: &str) -> Result<Vec<CatalogApp>, String> {
            self.check(format!("composio_search {query}"))?;
            let needle = query.to_lowercase();
            Ok(self.catalog_search.borrow().iter().filter(|a| a.name.to_lowercase().contains(&needle)).cloned().collect())
        }
        fn composio_disconnect(&self, slug: &str) -> Result<Status, String> {
            self.check(format!("composio_disconnect {slug}"))?;
            let mut status = self.composio.borrow_mut();
            let app: &mut App = status.apps.iter_mut().find(|a| a.slug == slug).ok_or("no such app")?;
            app.connected = false;
            app.account = None;
            Ok(status.clone())
        }
        fn connections(&self, check: bool) -> Result<ConnectionList, String> {
            self.check(format!("connections check={check}"))?;
            Ok(self.connection_list.borrow().clone())
        }
        fn connections_connect(&self, slug: &str) -> Result<ConnectAnswer, String> {
            self.check(format!("connections_connect {slug}"))?;
            if self.connection_list.borrow().connections.iter().any(|c| c.app.as_deref() == Some(slug)) {
                return Ok(ConnectAnswer { url: None, connected: true, sign_in: None });
            }
            Ok(ConnectAnswer { url: Some(format!("https://auth.example.com/authorize/{slug}")), connected: false, sign_in: Some(format!("si_{slug}")) })
        }
        fn connections_sign_in(&self, id: &str) -> Result<SignInState, String> {
            self.check(format!("connections_sign_in {id}"))?;
            Ok(self.sign_in_state.borrow().clone())
        }
        fn connections_cancel_sign_in(&self, id: &str) -> Result<(), String> {
            self.check(format!("connections_cancel_sign_in {id}"))
        }
        fn connections_remove(&self, id: &str) -> Result<ConnectionList, String> {
            self.check(format!("connections_remove {id}"))?;
            self.connection_list.borrow_mut().connections.retain(|c| c.id != id);
            Ok(self.connection_list.borrow().clone())
        }
        fn connections_enable(&self, id: &str, enabled: bool) -> Result<ConnectionList, String> {
            self.check(format!("connections_enable {id} {enabled}"))?;
            if let Some(c) = self.connection_list.borrow_mut().connections.iter_mut().find(|c| c.id == id) {
                c.enabled = enabled;
            }
            Ok(self.connection_list.borrow().clone())
        }
        fn connections_test(&self, draft: &Value) -> Result<Vec<Tool>, String> {
            self.check("connections_test".into())?;
            self.drafts.borrow_mut().push(draft.clone());
            Ok(self.tools.borrow().clone())
        }
        fn connections_add(&self, draft: &Value) -> Result<AddAnswer, String> {
            self.check("connections_add".into())?;
            self.drafts.borrow_mut().push(draft.clone());
            if draft["auth"] == "oauth" {
                return Ok(AddAnswer { connection: None, sign_in: Some("si_custom".into()), url: Some("https://auth.example.com/authorize/custom".into()) });
            }
            let mut list = self.connection_list.borrow_mut();
            let connection = Connection {
                id: format!("c_{}", list.connections.len() + 1),
                name: draft["name"].as_str().unwrap_or_default().into(),
                route: "custom".into(),
                url: draft["url"].as_str().map(str::to_string),
                command: draft["command"].as_str().map(str::to_string),
                auth: draft["auth"].as_str().unwrap_or("none").into(),
                enabled: true,
                has_secret: draft["token"].is_string() || draft["header_value"].is_string(),
                ..Default::default()
            };
            list.connections.push(connection.clone());
            Ok(AddAnswer { connection: Some(connection), sign_in: None, url: None })
        }
        fn connections_update(&self, id: &str, draft: &Value) -> Result<Connection, String> {
            self.check(format!("connections_update {id}"))?;
            self.drafts.borrow_mut().push(draft.clone());
            let mut list = self.connection_list.borrow_mut();
            let connection = list.connections.iter_mut().find(|c| c.id == id).ok_or("no such connection")?;
            connection.name = draft["name"].as_str().unwrap_or_default().into();
            Ok(connection.clone())
        }
        fn local_connections(&self) -> crate::connections::LocalSnapshot {
            self.local.borrow().clone()
        }
        fn local_test(&self, draft: &Value) -> Result<Vec<Tool>, String> {
            self.check("local_test".into())?;
            self.local_drafts.borrow_mut().push(draft.clone());
            Ok(self.tools.borrow().clone())
        }
        fn local_save(&self, draft: &Value) -> Result<(), String> {
            self.check("local_save".into())?;
            self.local_drafts.borrow_mut().push(draft.clone());
            Ok(())
        }
        fn local_set_enabled(&self, id: &str, enabled: bool) -> Result<(), String> {
            self.check(format!("local_set_enabled {id} {enabled}"))
        }
        fn local_remove(&self, id: &str) -> Result<(), String> {
            self.check(format!("local_remove {id}"))
        }
        fn agent_models(&self, agent: &str) -> Result<crate::onboarding_agent::AgentModels, String> {
            self.check(format!("agent_models {agent}"))?;
            Ok(crate::onboarding_agent::AgentModels {
                models: vec![crate::onboarding_agent::ModelChoice { id: format!("{agent}-big"), name: format!("{agent} big") }],
                available: true,
            })
        }
        fn usage(&self, days: u32) -> Result<Usage, String> {
            self.check(format!("usage {days}"))?;
            Ok(self.usage.borrow().clone())
        }
        fn add_fact(&self, page: &str, text: &str) -> Result<String, String> {
            self.check(format!("add_fact {page} {text}"))?;
            let mut facts = self.facts.borrow_mut();
            let fact_ref = format!("fact_{}", facts.len() + 1);
            facts.push((fact_ref.clone(), page.into(), text.into()));
            Ok(fact_ref)
        }
        fn forget_fact(&self, fact_ref: &str) -> Result<(), String> {
            self.check(format!("forget_fact {fact_ref}"))?;
            self.facts.borrow_mut().retain(|(r, _, _)| r != fact_ref);
            Ok(())
        }
        fn export_memory(&self) -> Result<Vec<ExportFile>, String> {
            self.check("export_memory".into())?;
            Ok(self.export.borrow().clone())
        }
        fn forget_all_memory(&self) -> Result<(), String> {
            self.check("forget_all_memory".into())
        }
        fn clear_journal(&self) -> Result<(), String> {
            self.check("clear_journal".into())
        }
        fn delete_captures(&self) -> Result<(), String> {
            self.check("delete_captures".into())
        }
        fn review_inbox(&self) -> Result<(), String> {
            self.check("review_inbox".into())
        }
        fn voice_test(&self) -> Result<VoiceTest, String> {
            self.check("voice_test".into())?;
            Ok(self.voice_test.borrow().clone())
        }
        fn devices(&self) -> Result<Vec<Device>, String> {
            self.fails()?;
            Ok(self.devices.borrow().clone())
        }
        fn set_device_screen(&self, id: &str, enabled: bool) -> Result<bool, String> {
            self.check(format!("set_device_screen {id} {enabled}"))?;
            let mut devices = self.devices.borrow_mut();
            let device = devices.iter_mut().find(|d| d.id == id).ok_or("no such device")?;
            device.screen = enabled;
            Ok(enabled)
        }
        fn same_machine(&self) -> bool {
            self.same_machine.get()
        }
        fn set_device_full_control(&self, id: &str, granted: bool) -> Result<bool, String> {
            self.check(format!("set_device_full_control {id} {granted}"))?;
            let mut devices = self.devices.borrow_mut();
            let device = devices.iter_mut().find(|d| d.id == id).ok_or("no such device")?;
            device.full_control = granted;
            Ok(granted)
        }
        fn pet_records(&self) -> Result<Vec<PetRecord>, String> {
            self.fails()?;
            Ok(self.pet_records.borrow().clone())
        }
        fn create_pet_record(&self, name: &str, harness: &str) -> Result<PetRecord, String> {
            self.check(format!("create_pet_record {name} {harness}"))?;
            let mut records = self.pet_records.borrow_mut();
            let record = PetRecord {
                id: format!("agent-{}", records.len() + 1),
                number: records.len() as i64 + 1,
                name: name.into(),
                pet: None,
                agent_cli: harness.into(),
                model: None,
                instructions: String::new(),
                enabled: true,
            };
            records.push(record.clone());
            Ok(record)
        }
        fn update_pet_record(&self, id: &str, patch: &Value) -> Result<PetRecord, String> {
            self.check(format!("update_pet_record {id} {patch}"))?;
            let mut records = self.pet_records.borrow_mut();
            let record = records.iter_mut().find(|r| r.id == id).ok_or("no such pet")?;
            if let Some(on) = patch.get("enabled").and_then(Value::as_bool) {
                record.enabled = on;
            }
            if let Some(name) = patch.get("name").and_then(Value::as_str) {
                record.name = name.into();
            }
            Ok(record.clone())
        }
        fn delete_pet_record(&self, id: &str) -> Result<(), String> {
            self.check(format!("delete_pet_record {id}"))?;
            self.pet_records.borrow_mut().retain(|r| r.id != id);
            Ok(())
        }
        fn pet_gallery(&self, agent: Option<&str>) -> Result<crate::models::PetChoiceList, String> {
            self.check(format!("gallery {}", agent.unwrap_or("-")))?;
            Ok(self.gallery.borrow().clone().unwrap_or(crate::models::PetChoiceList { pets: Vec::new(), formats: Vec::new(), has_image: false }))
        }
        fn pet_choose(&self, id: &str, agent: Option<&str>) -> Result<(), String> {
            self.check(format!("choose {id} {}", agent.unwrap_or("-")))
        }
        fn pet_reset(&self, agent: Option<&str>) -> Result<(), String> {
            self.check(format!("reset {}", agent.unwrap_or("-")))
        }
        fn pet_upload(&self, name: &str, bytes: &[u8], agent: Option<&str>) -> Result<(), String> {
            self.check(format!("upload {name} {} {}", bytes.len(), agent.unwrap_or("-")))
        }
        fn pet_build_prompt(&self, description: &str) -> Result<String, String> {
            self.check("build_prompt".into())?;
            Ok(format!("/ironpet-pets {description}"))
        }
        fn upload_background(&self, bytes: &[u8]) -> Result<Value, String> {
            self.check(format!("upload_background {}", bytes.len()))?;
            Ok(serde_json::json!({"chat": {"background": "custom"}}))
        }
        fn memory_counts(&self) -> Result<(usize, usize), String> {
            self.check("memory_counts".into())?;
            Ok((6, 4))
        }
        fn settings_file(&self) -> Result<String, String> {
            self.check("settings_file".into())?;
            Ok("/home/me/.ironpet/config.json".into())
        }
    }
}

#[cfg(test)]
mod summary_tests {
    use super::*;

    #[test]
    fn a_host_without_capture_answers_the_pause_and_resume_buttons_with_its_own_line() {
        let mut model = PagesModel::new();
        model.pause_screen(&fake::FakePages::new(), crate::screen::Pause::Minutes(15));
        assert_eq!(model.screen, Some(Err("Screen capture is not available on this host.".into())));
        model.screen = None;
        model.resume_screen(&fake::FakePages::new());
        assert!(matches!(model.screen, Some(Err(_))));
    }

    #[test]
    fn the_memory_summary_counts_in_the_macs_words() {
        assert_eq!(memory_summary(6, 4), "6 facts on 4 pages");
        assert_eq!(memory_summary(1, 1), "1 fact on 1 page");
        assert_eq!(memory_summary(0, 0), "0 facts on 0 pages");
    }
}

/// 404 is an older server and 503 a server without on-device models. Every other failure keeps the host's own message.
fn models_error(error: crate::client::ClientError) -> crate::models_page::ModelsError {
    use crate::models_page::ModelsError;
    match &error {
        crate::client::ClientError::Api { status: 404, .. } => ModelsError::OldServer,
        crate::client::ClientError::Api { status: 503, .. } => ModelsError::Unavailable,
        _ => ModelsError::Failed(host_message(&error)),
    }
}

/// 404 is a server older than the page and 503 a host that sets agents up in its own app. Every other failure keeps the host's message.
fn agent_setup_error(error: crate::client::ClientError) -> crate::agent_setup::AgentSetupError {
    use crate::agent_setup::AgentSetupError;
    match &error {
        crate::client::ClientError::Api { status: status @ (404 | 503), .. } => AgentSetupError::Unsupported(*status),
        _ => AgentSetupError::Failed(host_message(&error)),
    }
}

impl<T: PagesHost + ?Sized> crate::agent_setup::AgentSetupApi for T {
    fn setup(&self) -> Result<crate::agent_setup::AgentSetup, crate::agent_setup::AgentSetupError> {
        self.agent_setup()
    }
    fn act(&self, action: &crate::agent_setup::SetupAction) -> Result<crate::agent_setup::AgentSetup, crate::agent_setup::AgentSetupError> {
        self.agent_setup_action(action)
    }
}

impl<T: PagesHost + ?Sized> crate::models_page::ModelsApi for T {
    fn page(&self) -> Result<crate::models_page::PageState, crate::models_page::ModelsError> {
        self.models_page()
    }
    fn act(&self, verb: &str, id: &str) -> Result<crate::models_page::PageState, crate::models_page::ModelsError> {
        self.models_action(verb, id)
    }
    fn legacy_state(&self) -> Result<crate::speech_models::ModelsState, String> {
        self.speech_models()
    }
    fn legacy_download(&self, id: &str) -> Result<crate::speech_models::ModelsState, String> {
        self.speech_models_download(Some(id))
    }
    fn legacy_cancel(&self) -> Result<crate::speech_models::ModelsState, String> {
        self.speech_models_cancel()
    }
    fn legacy_remove(&self, id: &str) -> Result<crate::speech_models::ModelsState, String> {
        self.speech_models_remove(Some(id))
    }
}
