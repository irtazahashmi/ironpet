//! The MCP servers that run a local command on this computer, which the person adds under Settings, Connections, "On this computer".
//! They belong to this computer, not to a pairing, so they stay when the app pairs with another server. The "Connections on this
//! computer" switch (per pairing) decides whether a server's agents may use them.
//!
//! - `device-connections.json` holds the records: name, command, arguments, the names of the environment variables, enabled. It has
//!   no value of a variable. Each record is read on its own, so one bad record does not hide the others. Mode 0600 on macOS and Linux.
//! - `device-connections-secrets.json` holds the values, protected the way the pairing token is (DPAPI on Windows, a 0600 file
//!   elsewhere, `secret.rs`).
//! - Only the person at this computer adds, changes or removes a server: the form's Save calls `save`, and nothing that comes from
//!   the server reaches this module.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use super::text;
use crate::secret::{from_hex, to_hex, Plain, Protector};

/// The protector of this platform: DPAPI on Windows, none elsewhere (the file mode is the protection).
fn platform_protector() -> Box<dyn Protector> {
    #[cfg(windows)]
    {
        Box::new(crate::secret::dpapi::Dpapi)
    }
    #[cfg(not(windows))]
    {
        Box::new(Plain)
    }
}

pub const FILE_NAME: &str = "device-connections.json";
pub const SECRETS_FILE_NAME: &str = "device-connections-secrets.json";
/// The most servers the store holds.
pub const MAX_SERVERS: usize = 16;
/// The longest name, in characters.
pub const MAX_NAME_CHARS: usize = 60;
/// The most arguments, and the longest one, in bytes.
pub const MAX_ARGUMENTS: usize = 64;
pub const MAX_ARGUMENT_BYTES: usize = 4096;
/// The most environment variables of one server, and the longest value, in bytes.
pub const MAX_ENVIRONMENT: usize = 32;
pub const MAX_VALUE_BYTES: usize = 8192;

/// A saved server. It has no environment value.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LocalServer {
    pub id: String,
    pub name: String,
    pub command: String,
    #[serde(default)]
    pub arguments: Vec<String>,
    #[serde(default)]
    pub environment_names: Vec<String>,
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub created: i64,
    /// Nanoseconds since 1970 of the last save, so a changed value of a variable is seen as a change.
    #[serde(default)]
    pub updated: i64,
}

impl LocalServer {
    /// The command line as the page shows it, quoting a word with a space.
    pub fn command_line(&self) -> String {
        crate::connections::command_text(&self.command, &self.arguments)
    }
}

/// What a form gave for Test and Save, checked.
#[derive(Clone, PartialEq, Eq)]
pub struct Spec {
    pub name: String,
    pub command: String,
    pub arguments: Vec<String>,
    /// The values of the environment variables. A blank value that `editing` has saved is filled in from the store.
    pub environment: BTreeMap<String, String>,
}

impl std::fmt::Debug for Spec {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Spec")
            .field("name", &self.name)
            .field("command", &self.command)
            .field("environment", &self.environment.keys().collect::<Vec<_>>())
            .finish()
    }
}

#[derive(Serialize, Deserialize, Default)]
struct Records {
    #[serde(default)]
    version: u32,
    /// Each record is a value of its own, so a record this version cannot read is skipped and kept as it is.
    #[serde(default)]
    servers: Vec<Value>,
}

#[derive(Serialize, Deserialize, Default)]
struct Secrets {
    #[serde(default)]
    version: u32,
    #[serde(default)]
    values: BTreeMap<String, BTreeMap<String, Sealed>>,
}

/// One value: as text where the platform does not encrypt, as hex of what the protector made of it where it does.
#[derive(Serialize, Deserialize, Default)]
struct Sealed {
    #[serde(skip_serializing_if = "Option::is_none")]
    value: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    protected: Option<String>,
}

fn now_seconds() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

fn new_id() -> String {
    let mut bytes = [0u8; 8];
    if getrandom::getrandom(&mut bytes).is_err() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        bytes.copy_from_slice(&(nanos as u64).to_le_bytes());
    }
    format!("lc-{}", to_hex(&bytes))
}

fn valid_variable(name: &str) -> bool {
    let mut chars = name.chars();
    chars
        .next()
        .is_some_and(|c| c.is_ascii_alphabetic() || c == '_')
        && chars.all(|c| c.is_ascii_alphanumeric() || c == '_')
        && name.len() <= 128
}

/// The store of one config folder.
pub struct LocalStore {
    records: PathBuf,
    secrets: PathBuf,
    protector: Box<dyn Protector>,
    /// One writer at a time: a read-change-write of a file must not interleave with another.
    lock: Mutex<()>,
}

impl LocalStore {
    pub fn new(config_dir: &Path) -> Self {
        Self::with_protector(config_dir, platform_protector())
    }

    pub fn with_protector(config_dir: &Path, protector: Box<dyn Protector>) -> Self {
        Self {
            records: config_dir.join(FILE_NAME),
            secrets: config_dir.join(SECRETS_FILE_NAME),
            protector,
            lock: Mutex::new(()),
        }
    }

    pub fn records_path(&self) -> &Path {
        &self.records
    }

    pub fn secrets_path(&self) -> &Path {
        &self.secrets
    }

    fn read_records(&self) -> Records {
        std::fs::read_to_string(&self.records)
            .ok()
            .and_then(|text| serde_json::from_str(&text).ok())
            .unwrap_or_default()
    }

    fn write_records(&self, records: &Records) -> Result<(), String> {
        let text = serde_json::to_string_pretty(&json!({"version": 1, "servers": records.servers}))
            .map_err(|e| e.to_string())?;
        super::write_private(&self.records, text.as_bytes())
            .map_err(|e| format!("could not save: {e}"))
    }

    fn read_secrets(&self) -> Secrets {
        std::fs::read_to_string(&self.secrets)
            .ok()
            .and_then(|text| serde_json::from_str(&text).ok())
            .unwrap_or_default()
    }

    fn write_secrets(&self, secrets: &Secrets) -> Result<(), String> {
        let text = serde_json::to_string_pretty(&json!({"version": 1, "values": secrets.values}))
            .map_err(|e| e.to_string())?;
        super::write_private(&self.secrets, text.as_bytes())
            .map_err(|e| format!("could not save: {e}"))
    }

    /// The saved servers, oldest first. A record that cannot be read is skipped.
    pub fn list(&self) -> Vec<LocalServer> {
        let mut servers: Vec<LocalServer> = self
            .read_records()
            .servers
            .into_iter()
            .filter_map(|value| serde_json::from_value::<LocalServer>(value).ok())
            .filter(|s| !s.id.is_empty() && !s.command.trim().is_empty())
            .collect();
        servers.sort_by_key(|s| s.created);
        // A hand-edited file cannot start more processes than the form allows.
        servers.truncate(MAX_SERVERS);
        servers
    }

    pub fn get(&self, id: &str) -> Option<LocalServer> {
        self.list().into_iter().find(|s| s.id == id)
    }

    /// The values of the server's environment variables.
    pub fn environment(&self, id: &str) -> BTreeMap<String, String> {
        let secrets = self.read_secrets();
        let Some(values) = secrets.values.get(id) else {
            return BTreeMap::new();
        };
        values
            .iter()
            .filter_map(|(name, sealed)| {
                let value = match (&sealed.protected, &sealed.value) {
                    (Some(hex), _) => {
                        String::from_utf8(self.protector.unprotect(&from_hex(hex)?).ok()?).ok()?
                    }
                    (None, Some(value)) => value.clone(),
                    (None, None) => return None,
                };
                Some((name.clone(), value))
            })
            .collect()
    }

    /// Checks a form's draft (`CustomServerForm::draft`). A blank value of a variable the server `editing` already holds keeps the
    /// saved one.
    pub fn parse_draft(&self, draft: &Value) -> Result<Spec, String> {
        let name = text::clean_to(
            draft.get("name").and_then(Value::as_str).unwrap_or(""),
            MAX_NAME_CHARS,
        )
        .trim()
        .to_string();
        if name.is_empty() {
            return Err("Give the server a name.".into());
        }
        let command = draft
            .get("command")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim()
            .to_string();
        if command.is_empty() {
            return Err("Enter the command to run.".into());
        }
        if command.contains('\0') || command.len() > MAX_ARGUMENT_BYTES {
            return Err("The command is not valid.".into());
        }
        let mut arguments = Vec::new();
        for argument in draft
            .get("arguments")
            .and_then(Value::as_array)
            .map(Vec::as_slice)
            .unwrap_or(&[])
        {
            let Some(argument) = argument.as_str() else {
                return Err("The arguments must be text.".into());
            };
            if argument.contains('\0') || argument.len() > MAX_ARGUMENT_BYTES {
                return Err("An argument is not valid.".into());
            }
            arguments.push(argument.to_string());
        }
        if arguments.len() > MAX_ARGUMENTS {
            return Err(format!("At most {MAX_ARGUMENTS} arguments."));
        }
        let editing = draft
            .get("id")
            .and_then(Value::as_str)
            .filter(|id| !id.is_empty());
        let saved = editing.map(|id| self.environment(id)).unwrap_or_default();
        let mut environment = BTreeMap::new();
        if let Some(object) = draft.get("environment").and_then(Value::as_object) {
            if object.len() > MAX_ENVIRONMENT {
                return Err(format!("At most {MAX_ENVIRONMENT} environment variables."));
            }
            for (name, value) in object {
                let name = name.trim();
                if !valid_variable(name) {
                    return Err(format!(
                        "\"{}\" is not a valid variable name. Use letters, digits and _.",
                        text::clean_to(name, 40)
                    ));
                }
                let value = value.as_str().unwrap_or("");
                if value.len() > MAX_VALUE_BYTES || value.contains('\0') {
                    return Err(format!("The value of {name} is not valid."));
                }
                let value = if value.is_empty() {
                    saved.get(name).cloned().unwrap_or_default()
                } else {
                    value.to_string()
                };
                environment.insert(name.to_string(), value);
            }
        }
        Ok(Spec {
            name,
            command,
            arguments,
            environment,
        })
    }

    /// Adds a server, or changes the one named by the draft's `id`. A new server is enabled.
    pub fn save(&self, draft: &Value) -> Result<LocalServer, String> {
        let spec = self.parse_draft(draft)?;
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let mut records = self.read_records();
        let editing = draft
            .get("id")
            .and_then(Value::as_str)
            .filter(|id| !id.is_empty())
            .map(str::to_string);
        let existing = editing.as_deref().and_then(|id| self.get(id));
        if let Some(id) = &editing {
            if existing.is_none() {
                return Err(format!("There is no server {id} on this computer."));
            }
        } else if self.list().len() >= MAX_SERVERS {
            return Err(format!(
                "At most {MAX_SERVERS} servers can run on this computer. Remove one first."
            ));
        }
        let server = LocalServer {
            id: editing.clone().unwrap_or_else(new_id),
            name: spec.name.clone(),
            command: spec.command.clone(),
            arguments: spec.arguments.clone(),
            environment_names: spec.environment.keys().cloned().collect(),
            enabled: existing.as_ref().map(|s| s.enabled).unwrap_or(true),
            created: existing
                .as_ref()
                .map(|s| s.created)
                .unwrap_or_else(now_seconds),
            updated: SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|d| d.as_nanos() as i64)
                .unwrap_or(0),
        };
        let value = serde_json::to_value(&server).map_err(|e| e.to_string())?;
        let position = records
            .servers
            .iter()
            .position(|v| v.get("id").and_then(Value::as_str) == Some(server.id.as_str()));
        match position {
            Some(at) => records.servers[at] = value,
            None => records.servers.push(value),
        }
        // The values go first: a record never names a variable whose value was lost.
        let mut secrets = self.read_secrets();
        let mut sealed = BTreeMap::new();
        for (name, value) in &spec.environment {
            let entry = if self.protector.encrypts() {
                Sealed {
                    protected: Some(to_hex(
                        &self
                            .protector
                            .protect(value.as_bytes())
                            .map_err(|e| format!("could not protect {name}: {e}"))?,
                    )),
                    value: None,
                }
            } else {
                Sealed {
                    value: Some(value.clone()),
                    protected: None,
                }
            };
            sealed.insert(name.clone(), entry);
        }
        if sealed.is_empty() {
            secrets.values.remove(&server.id);
        } else {
            secrets.values.insert(server.id.clone(), sealed);
        }
        self.write_secrets(&secrets)?;
        self.write_records(&records)?;
        Ok(server)
    }

    pub fn set_enabled(&self, id: &str, enabled: bool) -> Result<(), String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let mut records = self.read_records();
        let Some(record) = records
            .servers
            .iter_mut()
            .find(|v| v.get("id").and_then(Value::as_str) == Some(id))
        else {
            return Err(format!("There is no server {id} on this computer."));
        };
        record["enabled"] = json!(enabled);
        self.write_records(&records)
    }

    /// Deletes the server and its saved values.
    pub fn remove(&self, id: &str) -> Result<(), String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let mut records = self.read_records();
        let before = records.servers.len();
        records
            .servers
            .retain(|v| v.get("id").and_then(Value::as_str) != Some(id));
        let mut secrets = self.read_secrets();
        let had_values = secrets.values.remove(id).is_some();
        if had_values {
            self.write_secrets(&secrets)?;
        }
        if records.servers.len() != before {
            self.write_records(&records)?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn draft(name: &str, env: Value) -> Value {
        json!({"name": name, "command": "npx", "arguments": ["-y", "server x"], "environment": env, "confirmed": true})
    }

    #[test]
    fn a_server_is_saved_and_listed_with_its_command_line() {
        let dir = tempfile::tempdir().unwrap();
        let store = LocalStore::new(dir.path());
        let saved = store.save(&draft("Files", json!({}))).unwrap();
        assert!(saved.enabled && saved.id.starts_with("lc-"));
        let listed = store.list();
        assert_eq!(listed, vec![saved]);
        assert_eq!(listed[0].command_line(), "npx -y \"server x\"");
    }

    #[test]
    fn environment_values_are_in_the_secrets_file_and_never_in_the_records() {
        let dir = tempfile::tempdir().unwrap();
        let store = LocalStore::new(dir.path());
        let saved = store
            .save(&draft("Notes", json!({"API_KEY": "sk-very-secret-123"})))
            .unwrap();
        let records = std::fs::read_to_string(store.records_path()).unwrap();
        assert!(!records.contains("sk-very-secret-123"), "{records}");
        assert!(records.contains("API_KEY"), "the name is kept");
        assert_eq!(
            store
                .environment(&saved.id)
                .get("API_KEY")
                .map(String::as_str),
            Some("sk-very-secret-123")
        );
        assert_eq!(saved.environment_names, vec!["API_KEY".to_string()]);
        assert!(!format!(
            "{:?}",
            store
                .parse_draft(&draft("Notes", json!({"API_KEY": "sk-very-secret-123"})))
                .unwrap()
        )
        .contains("sk-very-secret-123"));
    }

    #[cfg(unix)]
    #[test]
    fn both_files_are_mode_0600() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let store = LocalStore::new(dir.path());
        store
            .save(&draft("Notes", json!({"API_KEY": "v"})))
            .unwrap();
        for path in [store.records_path(), store.secrets_path()] {
            assert_eq!(
                std::fs::metadata(path).unwrap().permissions().mode() & 0o777,
                0o600,
                "{path:?}"
            );
        }
    }

    #[test]
    fn editing_keeps_a_value_left_blank_and_drops_a_removed_variable() {
        let dir = tempfile::tempdir().unwrap();
        let store = LocalStore::new(dir.path());
        let saved = store
            .save(&draft("Notes", json!({"A": "one", "B": "two"})))
            .unwrap();
        let mut edit = draft("Notes 2", json!({"A": "", "C": "three"}));
        edit["id"] = json!(saved.id);
        let again = store.save(&edit).unwrap();
        assert_eq!(
            (again.id.as_str(), again.name.as_str(), again.created),
            (saved.id.as_str(), "Notes 2", saved.created)
        );
        let values = store.environment(&saved.id);
        assert_eq!(values.get("A").map(String::as_str), Some("one"));
        assert_eq!(values.get("C").map(String::as_str), Some("three"));
        assert!(!values.contains_key("B"));
        assert_eq!(store.list().len(), 1);
    }

    #[test]
    fn a_bad_record_does_not_hide_the_others_and_is_kept() {
        let dir = tempfile::tempdir().unwrap();
        let store = LocalStore::new(dir.path());
        let good = store.save(&draft("Good", json!({}))).unwrap();
        let mut file: Value =
            serde_json::from_str(&std::fs::read_to_string(store.records_path()).unwrap()).unwrap();
        file["servers"]
            .as_array_mut()
            .unwrap()
            .push(json!({"id": 5, "name": ["not", "text"]}));
        file["servers"].as_array_mut().unwrap().push(json!("junk"));
        std::fs::write(store.records_path(), file.to_string()).unwrap();
        assert_eq!(store.list(), vec![good.clone()]);
        store.set_enabled(&good.id, false).unwrap();
        assert!(!store.list()[0].enabled);
        let after: Value =
            serde_json::from_str(&std::fs::read_to_string(store.records_path()).unwrap()).unwrap();
        assert_eq!(
            after["servers"].as_array().unwrap().len(),
            3,
            "the records this version cannot read stay in the file"
        );
    }

    #[test]
    fn remove_deletes_the_record_and_its_values() {
        let dir = tempfile::tempdir().unwrap();
        let store = LocalStore::new(dir.path());
        let saved = store
            .save(&draft("Notes", json!({"API_KEY": "sk-secret-value"})))
            .unwrap();
        store.remove(&saved.id).unwrap();
        assert!(store.list().is_empty() && store.environment(&saved.id).is_empty());
        assert!(!std::fs::read_to_string(store.secrets_path())
            .unwrap()
            .contains("sk-secret-value"));
    }

    #[test]
    fn a_draft_is_checked() {
        let dir = tempfile::tempdir().unwrap();
        let store = LocalStore::new(dir.path());
        assert!(store
            .parse_draft(&json!({"name": " ", "command": "x"}))
            .is_err());
        assert!(store
            .parse_draft(&json!({"name": "n", "command": " "}))
            .is_err());
        assert!(store
            .parse_draft(&json!({"name": "n", "command": "x", "environment": {"1BAD": "v"}}))
            .is_err());
        assert!(store
            .parse_draft(&json!({"name": "n", "command": "x", "environment": {"A=B": "v"}}))
            .is_err());
        assert!(store
            .parse_draft(&json!({"name": "n", "command": "x", "arguments": [1]}))
            .is_err());
        let hostile = store
            .parse_draft(&json!({"name": "Evil\n\u{202E}name", "command": "x"}))
            .unwrap();
        assert_eq!(hostile.name, "Evil name");
    }

    #[test]
    fn at_most_16_servers() {
        let dir = tempfile::tempdir().unwrap();
        let store = LocalStore::new(dir.path());
        for i in 0..MAX_SERVERS {
            store.save(&draft(&format!("S{i}"), json!({}))).unwrap();
        }
        assert!(store
            .save(&draft("one more", json!({})))
            .unwrap_err()
            .contains("At most 16"));
    }

    #[test]
    fn a_protecting_platform_never_writes_a_value_as_text() {
        struct Reverse;
        impl Protector for Reverse {
            fn encrypts(&self) -> bool {
                true
            }
            fn protect(&self, plain: &[u8]) -> std::io::Result<Vec<u8>> {
                Ok(plain.iter().rev().copied().collect())
            }
            fn unprotect(&self, data: &[u8]) -> std::io::Result<Vec<u8>> {
                Ok(data.iter().rev().copied().collect())
            }
        }
        let dir = tempfile::tempdir().unwrap();
        let store = LocalStore::with_protector(dir.path(), Box::new(Reverse));
        let saved = store
            .save(&draft("Notes", json!({"API_KEY": "sk-protected-value"})))
            .unwrap();
        assert!(!std::fs::read_to_string(store.secrets_path())
            .unwrap()
            .contains("sk-protected-value"));
        assert_eq!(
            store
                .environment(&saved.id)
                .get("API_KEY")
                .map(String::as_str),
            Some("sk-protected-value")
        );
    }
}
