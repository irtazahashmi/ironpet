//! The host's answers for the first-run Agent and Pet steps: the models an agent offers, the built-in agent's download and key, and
//! the drawing of a new pet. The routes are `/v1/onboarding/...`, desktop only. No GUI code.

use serde::Deserialize;

use crate::client::{Client, ClientError};
use crate::setup::PetDraw;

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct ModelChoice {
    pub id: String,
    pub name: String,
}

/// `GET /v1/onboarding/agent-models`. `available` is false when the agent could not list its models.
#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
pub struct AgentModels {
    #[serde(default)]
    pub models: Vec<ModelChoice>,
    #[serde(default)]
    pub available: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct Provider {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub key_set: bool,
}

/// `GET /v1/onboarding/builtin-agent`: `state` is `not_installed`, `installing`, `ready` or `failed`.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct BuiltinState {
    #[serde(default)]
    pub state: String,
    #[serde(default)]
    pub phase: Option<String>,
    #[serde(default)]
    pub detail: Option<String>,
    #[serde(default)]
    pub fraction: Option<f64>,
    #[serde(default)]
    pub version: Option<String>,
    #[serde(default)]
    pub message: Option<String>,
    #[serde(default)]
    pub provider: String,
    #[serde(default)]
    pub providers: Vec<Provider>,
}

impl BuiltinState {
    pub fn installing(&self) -> bool {
        self.state == "installing"
    }
    pub fn ready(&self) -> bool {
        self.state == "ready"
    }
    /// Whether a key is saved for the provider that is picked.
    pub fn key_set(&self) -> bool {
        self.providers.iter().any(|p| p.id == self.provider && p.key_set)
    }
    /// The name of the provider that is picked, such as "Anthropic".
    pub fn provider_name(&self) -> String {
        self.providers.iter().find(|p| p.id == self.provider).map_or_else(|| self.provider.clone(), |p| p.name.clone())
    }
}

#[derive(Debug, Deserialize)]
struct PetStatus {
    #[serde(default)]
    state: String,
    #[serde(default)]
    description: String,
    #[serde(default)]
    name: String,
    #[serde(default)]
    reason: String,
}

impl PetStatus {
    fn into_draw(self) -> PetDraw {
        match self.state.as_str() {
            "creating" => PetDraw::Drawing(self.description),
            "ready" => PetDraw::Ready { description: self.description, name: self.name },
            "failed" => PetDraw::Failed { description: self.description, reason: self.reason },
            _ => PetDraw::Idle,
        }
    }
}

impl Client {
    /// `GET /v1/onboarding/agent-models?agent=<id>`.
    pub fn agent_models(&self, agent: &str) -> Result<AgentModels, ClientError> {
        self.get(&format!("/v1/onboarding/agent-models?agent={}", crate::client::path_segment(agent)))
    }

    pub fn builtin_agent(&self) -> Result<BuiltinState, ClientError> {
        self.get("/v1/onboarding/builtin-agent")
    }

    pub fn install_builtin_agent(&self) -> Result<BuiltinState, ClientError> {
        self.post("/v1/onboarding/builtin-agent/install", serde_json::json!({}))
    }

    /// `PUT /v1/onboarding/builtin-agent/key`. The host keeps the key and never sends it back.
    pub fn save_builtin_key(&self, provider: &str, key: &str) -> Result<BuiltinState, ClientError> {
        self.put("/v1/onboarding/builtin-agent/key", serde_json::json!({ "provider": provider, "key": key }))
    }

    /// Makes a provider the built-in agent's. The body has no key, so the host keeps every saved key.
    pub fn set_builtin_provider(&self, provider: &str) -> Result<BuiltinState, ClientError> {
        self.put("/v1/onboarding/builtin-agent/key", serde_json::json!({ "provider": provider }))
    }

    pub fn onboarding_pet(&self) -> Result<PetDraw, ClientError> {
        self.get::<PetStatus>("/v1/onboarding/pet").map(PetStatus::into_draw)
    }

    pub fn start_pet(&self, description: &str) -> Result<PetDraw, ClientError> {
        self.post::<PetStatus>("/v1/onboarding/pet", serde_json::json!({ "description": description })).map(PetStatus::into_draw)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_pet_state_becomes_the_draw_the_card_shows() {
        let read = |json: &str| serde_json::from_str::<PetStatus>(json).unwrap().into_draw();
        assert_eq!(read(r#"{"state":"idle"}"#), PetDraw::Idle);
        assert_eq!(read(r#"{"state":"creating","description":"a fox"}"#), PetDraw::Drawing("a fox".into()));
        assert_eq!(
            read(r#"{"state":"ready","description":"a fox","name":"Fox"}"#),
            PetDraw::Ready { description: "a fox".into(), name: "Fox".into() }
        );
        assert_eq!(
            read(r#"{"state":"failed","description":"a fox","reason":"No sheet."}"#),
            PetDraw::Failed { description: "a fox".into(), reason: "No sheet.".into() }
        );
    }

    #[test]
    fn the_builtin_state_names_the_provider_and_whether_its_key_is_saved() {
        let state: BuiltinState = serde_json::from_str(
            r#"{"state":"installing","fraction":0.4,"provider":"openai","providers":[{"id":"anthropic","name":"Anthropic","key_set":false},{"id":"openai","name":"OpenAI","key_set":true}]}"#,
        )
        .unwrap();
        assert!(state.installing() && !state.ready());
        assert!(state.key_set());
        assert_eq!(state.provider_name(), "OpenAI");
    }
}
