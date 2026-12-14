//! Settings, Integrations, Telegram: the bot the host polls, as the Mac's accordion shows it. The host keeps the token, the allowed
//! users and the waiting requests (`/v1/settings/telegram`); this model holds what the page draws. No GUI code.

use serde::Deserialize;

use crate::pages::PagesHost;

/// The line under the header of the accordion, as the Mac words it.
pub const TELEGRAM_NOTE: &str = "Off by default. When on, ironpet asks Telegram for new messages every few seconds through your own bot. A message from an allowed user goes into the chat that is open on this Mac, and the answer comes back to Telegram. Turns you start on the Mac stay on the Mac.";
pub const ALLOWED_NOTE: &str = "Only these Telegram users can reach the chat. Anyone else is ignored.";
pub const SETUP_NOTE: &str = "1. In Telegram, open @BotFather and send /newbot.\n2. Paste the token it gives you above, press Save, then Test.\n3. Turn on the switch.\n4. Message your new bot /start, then press Allow in the bubble that appears next to the pet.\n\nPhotos, files and voice messages work too. Voice messages need voice notes turned on in Settings → Voice. Tool approvals arrive in Telegram with Approve and Reject buttons.";
pub const MCP_NOTE: &str = "Cursor stores MCP sign-ins per folder. With this on, your MCP OAuth tokens are copied into each folder you chat in, so you sign in once. Relies on an internal Cursor file format.";
pub const MCP_CONFIRM_TITLE: &str = "Share MCP sign-ins across folders?";
pub const MCP_CONFIRM_TEXT: &str = "Cursor stores MCP sign-ins per folder. With this on, before each chat ironpet copies your signed-in MCP servers' OAuth tokens from ~/.cursor/projects/*/mcp-auth.json into the chat's folder, so you only sign in once. The tokens stay on this Mac, but any folder you chat in gets them. This relies on an internal Cursor file format.";

#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct TelegramUser {
    pub id: i64,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub username: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct TelegramStatus {
    /// `off`, `connecting`, `connected` or `failed`.
    #[serde(default)]
    pub state: String,
    #[serde(default)]
    pub bot: Option<String>,
    #[serde(default)]
    pub message: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct TelegramState {
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub status: TelegramStatus,
    #[serde(default)]
    pub has_token: bool,
    #[serde(default)]
    pub keychain_access_needed: bool,
    #[serde(default)]
    pub pending: Vec<TelegramUser>,
    #[serde(default)]
    pub users: Vec<TelegramUser>,
}

/// How the badge of the header is coloured.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Badge {
    Good,
    Bad,
    Warn,
    Quiet,
}

/// The header badge: Off, Connecting, Connected, Failed, or Keychain access needed, with the detail the Mac shows behind its info icon.
pub fn badge(state: &TelegramState) -> (&'static str, Badge, Option<String>) {
    match state.status.state.as_str() {
        "connected" => ("Connected", Badge::Good, state.status.bot.as_ref().filter(|b| !b.is_empty()).map(|b| format!("Connected as {b}"))),
        "failed" => (
            "Failed",
            Badge::Bad,
            Some(format!(
                "{}\n\nironpet keeps retrying, waiting longer after each failure.",
                state.status.message.clone().unwrap_or_default()
            )),
        ),
        "connecting" => ("Connecting", Badge::Quiet, None),
        _ if !state.enabled => ("Off", Badge::Quiet, None),
        _ if state.keychain_access_needed => (
            "Keychain access needed",
            Badge::Warn,
            Some("Press Allow Keychain access to let ironpet read the saved bot token.".into()),
        ),
        _ if !state.has_token => ("Failed", Badge::Bad, Some("No bot token saved. Paste the token from BotFather.".into())),
        _ => ("Connecting", Badge::Quiet, None),
    }
}

/// "@ann, id 42" or "id 42".
pub fn user_detail(username: Option<&str>, id: i64) -> String {
    match username.filter(|u| !u.is_empty()) {
        Some(name) => format!("@{name}, id {id}"),
        None => format!("id {id}"),
    }
}

/// The id typed in the "Add a Telegram user id" field, when it is one.
pub fn parse_user_id(text: &str) -> Option<i64> {
    text.trim().parse::<i64>().ok().filter(|id| *id > 0)
}

#[derive(Debug, Clone, Default)]
pub struct TelegramModel {
    pub state: Option<TelegramState>,
    pub error: Option<String>,
    /// What Test answered: whether it worked, and the words.
    pub test: Option<(bool, String)>,
    /// The token could not be saved.
    pub token_error: Option<String>,
}

impl TelegramModel {
    pub fn load(&mut self, host: &dyn PagesHost) {
        match host.telegram_state() {
            Ok(state) => {
                self.state = Some(state);
                self.error = None;
            }
            Err(e) => self.error = Some(e),
        }
    }

    fn take(&mut self, answer: Result<TelegramState, String>) -> bool {
        match answer {
            Ok(state) => {
                self.state = Some(state);
                self.error = None;
                true
            }
            Err(e) => {
                self.error = Some(e);
                false
            }
        }
    }

    /// Saves the token. An empty one removes it.
    pub fn save_token(&mut self, host: &dyn PagesHost, token: &str) -> bool {
        self.test = None;
        match host.telegram_token(token.trim()) {
            Ok(state) => {
                self.token_error = None;
                self.take(Ok(state))
            }
            Err(e) => {
                self.token_error = Some(e);
                false
            }
        }
    }

    pub fn run_test(&mut self, host: &dyn PagesHost) {
        self.test = Some(match host.telegram_test() {
            Ok(answer) => answer,
            Err(e) => (false, e),
        });
    }

    pub fn decide(&mut self, host: &dyn PagesHost, id: i64, allow: bool) -> bool {
        let answer = host.telegram_decide(id, allow);
        self.take(answer)
    }

    pub fn add_user(&mut self, host: &dyn PagesHost, id: i64) -> bool {
        let answer = host.telegram_add_user(id);
        self.take(answer)
    }

    pub fn remove_user(&mut self, host: &dyn PagesHost, id: i64) -> bool {
        let answer = host.telegram_remove_user(id);
        self.take(answer)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn state(json: serde_json::Value) -> TelegramState {
        serde_json::from_value(json).unwrap()
    }

    #[test]
    fn the_badge_follows_the_macs_rules() {
        let off = state(serde_json::json!({"enabled": false, "status": {"state": "off"}}));
        assert_eq!(badge(&off).0, "Off");
        let no_token = state(serde_json::json!({"enabled": true, "status": {"state": "off"}, "has_token": false}));
        assert_eq!(badge(&no_token).0, "Failed");
        assert_eq!(badge(&no_token).2.as_deref(), Some("No bot token saved. Paste the token from BotFather."));
        let keychain = state(serde_json::json!({"enabled": true, "status": {"state": "off"}, "keychain_access_needed": true}));
        assert_eq!(badge(&keychain).0, "Keychain access needed");
        let starting = state(serde_json::json!({"enabled": true, "status": {"state": "off"}, "has_token": true}));
        assert_eq!(badge(&starting).0, "Connecting");
        let live = state(serde_json::json!({"enabled": true, "status": {"state": "connected", "bot": "@ghost_bot"}, "has_token": true}));
        assert_eq!(badge(&live), ("Connected", Badge::Good, Some("Connected as @ghost_bot".into())));
        let failed = state(serde_json::json!({"enabled": true, "status": {"state": "failed", "message": "Unauthorized"}, "has_token": true}));
        assert_eq!(badge(&failed).0, "Failed");
        assert!(badge(&failed).2.unwrap().starts_with("Unauthorized"));
    }

    #[test]
    fn a_user_reads_as_the_mac_words_it() {
        assert_eq!(user_detail(Some("ann"), 42), "@ann, id 42");
        assert_eq!(user_detail(None, 42), "id 42");
        assert_eq!(parse_user_id(" 4242 "), Some(4242));
        assert_eq!(parse_user_id("abc"), None);
        assert_eq!(parse_user_id("-3"), None);
    }

    #[test]
    fn the_hosts_answer_decodes_with_nulls() {
        let s = state(serde_json::json!({"enabled": true, "status": {"state": "connected", "bot": "@b"}, "has_token": true,
            "pending": [{"id": 5, "name": "Bo", "username": null}], "users": [{"id": 7, "name": "Ann", "username": "ann"}]}));
        assert_eq!(s.pending[0].username, None);
        assert_eq!(s.users[0].username.as_deref(), Some("ann"));
    }
}
