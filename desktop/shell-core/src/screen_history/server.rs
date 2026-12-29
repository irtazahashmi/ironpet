//! The server side of the loop for a real server: `POST /v1/screen/captures` and the server's own Screen settings.

use serde_json::{json, Value};

use super::{Capture, Host, SendError};
use crate::client::{Client, ClientError};

pub struct ServerHost {
    client: Client,
}

impl ServerHost {
    pub fn new(client: Client) -> Self {
        Self { client }
    }
}

/// A refusal the server will repeat (no Full control, a bad capture) drops the batch. A server that did not answer, was busy or
/// failed keeps it.
pub fn classify(error: &ClientError) -> SendError {
    match error {
        ClientError::Transport(message) => SendError::Unreachable(message.clone()),
        ClientError::Api { status, message, .. } if *status == 429 || *status >= 500 || *status == 401 => SendError::Unreachable(format!("the server answered {status}: {message}")),
        ClientError::Api { status, message, .. } => SendError::Refused(format!("the server refused the captures ({status}): {message}")),
        ClientError::Decode(message) => SendError::Unreachable(message.clone()),
    }
}

impl Host for ServerHost {
    fn send(&self, batch: &[Capture]) -> Result<(), SendError> {
        let body = json!({ "captures": batch.iter().map(Capture::to_json).collect::<Vec<_>>() });
        self.client.post::<Value>("/v1/screen/captures", body).map(|_| ()).map_err(|e| classify(&e))
    }
}

/// What the server's own settings say about screen history: whether Screen capture is on there, and its Never capture list.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ServerScreen {
    pub enabled: bool,
    pub excluded_apps: Vec<String>,
}

pub fn parse_settings(settings: &Value) -> ServerScreen {
    let capture = &settings["screenCapture"];
    ServerScreen {
        enabled: capture["enabled"].as_bool().unwrap_or(false),
        excluded_apps: capture["excludedApps"].as_array().map(|a| a.iter().filter_map(|v| v.as_str().map(str::to_string)).collect()).unwrap_or_default(),
    }
}

pub fn read_settings(client: &Client) -> Result<ServerScreen, ClientError> {
    client.settings().map(|s| parse_settings(&s))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn api(status: u16) -> ClientError {
        ClientError::Api { status, code: String::new(), message: "no".into(), retry_after: None }
    }

    #[test]
    fn a_missing_server_or_a_busy_one_keeps_the_batch_and_a_refusal_drops_it() {
        assert!(matches!(classify(&ClientError::Transport("down".into())), SendError::Unreachable(_)));
        assert!(matches!(classify(&api(429)), SendError::Unreachable(_)));
        assert!(matches!(classify(&api(503)), SendError::Unreachable(_)));
        assert!(matches!(classify(&api(403)), SendError::Refused(_)));
        assert!(matches!(classify(&api(400)), SendError::Refused(_)));
    }

    #[test]
    fn the_servers_settings_give_the_switch_and_the_never_capture_list() {
        let s = parse_settings(&json!({"screenCapture": {"enabled": true, "excludedApps": ["com.example.secret", "Vault"]}}));
        assert!(s.enabled);
        assert_eq!(s.excluded_apps, vec!["com.example.secret", "Vault"]);
        assert_eq!(parse_settings(&json!({})), ServerScreen::default());
    }
}
