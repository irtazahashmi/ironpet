//! The MCP servers that run a local command on this computer, which the person adds under Settings, Connections, "On this computer".
//! They belong to this computer, not to a pairing, so they stay when the app pairs with another server. The "Connections on this
//! computer" switch (per pairing) decides whether a server's agents may use them.
//!
//! - `device-connections.json` holds the records: name, command, arguments, the names of the environment variables, enabled, and
//!   `values_in`, the store that holds the values. It has no value of a variable. Each record is read on its own, so one bad record
//!   does not hide the others. Mode 0600 on macOS and Linux.
//! - The values of one server are one item of the secret store of this platform (`secret.rs`), as the pairing token is: the account
//!   is `device-connection:<id>` and the text is a JSON object of name to value. The store is the Keychain on macOS and the Secret
//!   Service on Linux. Where there is none (Linux with no Secret Service, Windows), `device-connections-secrets.json` holds them, in
//!   plain text with mode 0600 or encrypted with DPAPI. Values that an older build left in that file move into the store at the first
//!   start (`migrate`), and a value leaves the file only after the store returned the same text.
//! - Only the person at this computer adds, changes or removes a server: the form's Save calls `save`, and nothing that comes from
//!   the server reaches this module.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use super::text;
use crate::secret::{connection_account, from_hex, system_store, to_hex, FileReason, FileStore, Plain, Protector, SecretStore, StoreError, TokenKeeping};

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
    /// Where the values are: `keychain` or `secret_service`. Absent when `device-connections-secrets.json` holds them.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub values_in: Option<String>,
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

/// What `LocalStore::migrate` did, for one log line. It never holds a value.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct Migration {
    /// Servers whose values moved into the store.
    pub moved: usize,
    /// Servers whose values are still in the file because a step failed.
    pub failed: usize,
}

/// The store of one config folder.
pub struct LocalStore {
    records: PathBuf,
    secrets: PathBuf,
    /// The secret store, made on first use so building a `LocalStore` never reaches the Keychain or the session bus.
    store: OnceLock<Box<dyn SecretStore>>,
    factory: Option<fn() -> Box<dyn SecretStore>>,
    /// One writer at a time: a read-change-write of a file or an item must not interleave with another.
    lock: Mutex<()>,
    /// The line Settings shows about where the values are. Set once the store is known, so building a snapshot never asks the store.
    keeping: Mutex<Option<String>>,
    migrated: AtomicBool,
}

impl std::fmt::Debug for LocalStore {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("LocalStore").field("records", &self.records).field("secrets", &self.secrets).finish()
    }
}

impl LocalStore {
    /// A store that keeps the values in the secrets file as plain text. For tests and tools: it never reaches a system store.
    pub fn new(config_dir: &Path) -> Self {
        Self::with_store(config_dir, Box::new(FileStore::plain(FileReason::Plain)))
    }

    /// A store with the given secret store. Tests pass a `MemoryStore` or a `FileStore`.
    pub fn with_store(config_dir: &Path, store: Box<dyn SecretStore>) -> Self {
        let keeping = store.kind().values_description();
        let cell = OnceLock::new();
        let _ = cell.set(store);
        Self::make(config_dir, cell, None, Some(keeping))
    }

    /// The store of this platform (`secret::system_store`), asked on first use and never on the thread that builds this. Only app code
    /// calls it.
    pub fn system(config_dir: &Path) -> Self {
        Self::make(config_dir, OnceLock::new(), Some(system_store), None)
    }

    fn make(config_dir: &Path, store: OnceLock<Box<dyn SecretStore>>, factory: Option<fn() -> Box<dyn SecretStore>>, keeping: Option<String>) -> Self {
        Self {
            records: config_dir.join(FILE_NAME),
            secrets: config_dir.join(SECRETS_FILE_NAME),
            store,
            factory,
            lock: Mutex::new(()),
            keeping: Mutex::new(keeping),
            migrated: AtomicBool::new(false),
        }
    }

    /// The secret store. The first call of a `system` store may wait for the session bus, so it belongs on a worker thread.
    fn store(&self) -> &dyn SecretStore {
        &**self.store.get_or_init(|| match self.factory {
            Some(make) => make(),
            None => Box::new(FileStore::plain(FileReason::Plain)),
        })
    }

    /// The line about where the values are, once known. It does not touch the store.
    pub fn keeping(&self) -> Option<String> {
        self.keeping.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    fn set_keeping(&self, text: String) {
        *self.keeping.lock().unwrap_or_else(|e| e.into_inner()) = Some(text);
    }

    pub fn records_path(&self) -> &Path {
        &self.records
    }

    /// The name of the store as a person reads it ("Keychain"). May ask the system store, so not for the UI thread.
    pub fn store_name(&self) -> &'static str {
        self.store().kind().store_name()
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

    /// Writes the secrets file, or deletes it when no value is left.
    fn write_secrets(&self, secrets: &Secrets) -> Result<(), String> {
        if secrets.values.is_empty() {
            return match std::fs::remove_file(&self.secrets) {
                Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(format!("could not save: {e}")),
                _ => Ok(()),
            };
        }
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

    /// The values of the server's environment variables from the secrets file.
    fn file_environment(&self, id: &str, protector: &dyn Protector) -> BTreeMap<String, String> {
        let secrets = self.read_secrets();
        let Some(values) = secrets.values.get(id) else {
            return BTreeMap::new();
        };
        values
            .iter()
            .filter_map(|(name, sealed)| {
                let value = match (&sealed.protected, &sealed.value) {
                    (Some(hex), _) => String::from_utf8(protector.unprotect(&from_hex(hex)?).ok()?).ok()?,
                    (None, Some(value)) => value.clone(),
                    (None, None) => return None,
                };
                Some((name.clone(), value))
            })
            .collect()
    }

    /// The values of the server's environment variables. `Err` when they are in a store that cannot be read now: the caller must not
    /// start the server with fewer variables than it was saved with.
    pub fn environment(&self, id: &str) -> Result<BTreeMap<String, String>, StoreError> {
        let store = self.store();
        let record = self.get(id);
        let Some(place) = record.as_ref().and_then(|r| r.values_in.as_deref()) else {
            // Not moved yet, or never had a value. A store that keeps values in the file decrypts them itself.
            return Ok(match store.protector() {
                Some(protector) => self.file_environment(id, protector),
                None => self.file_environment(id, &Plain),
            });
        };
        let kind = store.kind();
        if store.in_file() || kind.token_in() != Some(place) {
            return Err(StoreError::Unavailable(if place == "secret_service" && kind == (TokenKeeping::File { reason: FileReason::NoSecretService }) {
                "no Secret Service is running".to_string()
            } else {
                format!("the values are in the {}, which this computer does not have", place_name(place))
            }));
        }
        let names = record.as_ref().map(|r| !r.environment_names.is_empty()).unwrap_or(false);
        match store.get(&connection_account(id))? {
            Some(json) => serde_json::from_str(&json).map_err(|_| StoreError::Unavailable("the saved values are not readable. Edit the server and enter the values again".into())),
            None if names => Err(StoreError::Unavailable(
                "the saved values are not there. Edit the server and enter the values again".into(),
            )),
            None => Ok(BTreeMap::new()),
        }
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
        let mut saved: Option<BTreeMap<String, String>> = None;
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
                    // Only a blank value of a saved server needs the saved values, so only then is the store asked.
                    if saved.is_none() {
                        saved = Some(match editing {
                            Some(id) => self.environment(id).map_err(|e| {
                                format!("The saved environment values could not be read from the {}: {}.", self.store().kind().store_name(), e.reason())
                            })?,
                            None => BTreeMap::new(),
                        });
                    }
                    saved.as_ref().and_then(|s| s.get(name)).cloned().unwrap_or_default()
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
        let mut server = LocalServer {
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
            values_in: None,
        };
        let store = self.store();
        let account = connection_account(&server.id);
        if let Some(place) = existing.as_ref().and_then(|e| e.values_in.as_deref()) {
            if store.in_file() || store.kind().token_in() != Some(place) {
                // The old item would stay behind with nothing naming it.
                return Err(format!(
                    "The environment values of {} are in the {}, which this computer does not have now. Nothing was saved. Try again later.",
                    spec.name,
                    place_name(place)
                ));
            }
        }
        // The values go first: a record never names a variable whose value was lost.
        let mut secrets = self.read_secrets();
        // What the store held before, to put back when the record cannot be written.
        let mut previous: Option<Option<String>> = None;
        if store.in_file() {
            let protector = store.protector().unwrap_or(&Plain);
            let mut sealed = BTreeMap::new();
            for (name, value) in &spec.environment {
                let entry = if protector.encrypts() {
                    Sealed {
                        protected: Some(to_hex(
                            &protector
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
        } else {
            let refused = |e: StoreError| {
                format!(
                    "The environment values could not be saved in the {}: {}. Nothing was saved.",
                    store.kind().store_name(),
                    e.reason()
                )
            };
            previous = Some(store.get(&account).ok().flatten());
            if spec.environment.is_empty() {
                store.delete(&account).map_err(refused)?;
            } else {
                let json = serde_json::to_string(&spec.environment).map_err(|e| e.to_string())?;
                store.put(&account, &json).map_err(refused)?;
                server.values_in = store.kind().token_in().map(str::to_string);
            }
        }
        let value = serde_json::to_value(&server).map_err(|e| e.to_string())?;
        let position = records
            .servers
            .iter()
            .position(|v| v.get("id").and_then(Value::as_str) == Some(server.id.as_str()));
        match position {
            Some(at) => records.servers[at] = value,
            None => records.servers.push(value),
        }
        if let Err(e) = self.write_records(&records) {
            // Put the item back as it was, best effort, so a failed save leaves no new value behind.
            match previous {
                Some(Some(old)) => {
                    let _ = store.put(&account, &old);
                }
                Some(None) if server.values_in.is_some() => {
                    let _ = store.delete(&account);
                }
                _ => {}
            }
            return Err(e);
        }
        if !store.in_file() && secrets.values.remove(&server.id).is_some() {
            // The values now live in the store. A stale file entry is also removed by the next `migrate`.
            let _ = self.write_secrets(&secrets);
        }
        if !store.in_file() {
            self.refresh_keeping(&records, &secrets);
        }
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

    /// Deletes the server and its saved values. The item in the store goes first: when the store refuses, the server stays, so no
    /// value is left behind that nothing names.
    pub fn remove(&self, id: &str) -> Result<(), String> {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let mut records = self.read_records();
        let before = records.servers.len();
        let record = self.get(id);
        let store = self.store();
        let place = record.as_ref().and_then(|r| r.values_in.clone());
        if place.is_some() || !store.in_file() {
            let name = record.as_ref().map(|r| r.name.as_str()).unwrap_or(id);
            let still = |store_name: &str, reason: String| {
                format!("The environment values of {name} are still in the {store_name}: {reason}. The server was not removed. Try again.")
            };
            if let Some(place) = place.as_deref().filter(|place| store.kind().token_in() != Some(*place)) {
                return Err(still(place_name(place), StoreError::Unavailable("this computer does not have it now".into()).to_string()));
            }
            if !store.in_file() {
                store
                    .delete(&connection_account(id))
                    .map_err(|e| still(store.kind().store_name(), e.to_string()))?;
            }
        }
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
        if !store.in_file() {
            self.refresh_keeping(&records, &secrets);
        }
        Ok(())
    }

    /// Moves the values an older build left in the secrets file into the store, once per process. For each server: put the values,
    /// read them back, and only when the text is the same write the record with `values_in` and take the server out of the file. A
    /// failing step leaves that server's record and file entry as they were, and the next start tries again. A store that keeps the
    /// values in the file has nothing to move.
    pub fn migrate_once(&self) -> Migration {
        if self.migrated.swap(true, Ordering::SeqCst) {
            return Migration::default();
        }
        self.migrate()
    }

    pub fn migrate(&self) -> Migration {
        let _guard = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        let store = self.store();
        let mut result = Migration::default();
        if store.in_file() {
            self.set_keeping(store.kind().values_description());
            return result;
        }
        let place = store.kind().token_in().map(str::to_string);
        let mut records = self.read_records();
        let mut secrets = self.read_secrets();
        for index in 0..records.servers.len() {
            let Some(id) = records.servers[index].get("id").and_then(Value::as_str).map(str::to_string) else {
                continue;
            };
            if records.servers[index].get("values_in").and_then(Value::as_str).is_some() {
                // A leftover of a move that stopped after the record was written.
                if secrets.values.remove(&id).is_some() {
                    let _ = self.write_secrets(&secrets);
                }
                continue;
            }
            let Some(sealed) = secrets.values.get(&id).filter(|v| !v.is_empty()) else {
                continue;
            };
            let Some(values) = sealed
                .iter()
                .map(|(name, entry)| entry.value.clone().map(|v| (name.clone(), v)))
                .collect::<Option<BTreeMap<String, String>>>()
            else {
                result.failed += 1;
                continue;
            };
            let Ok(json) = serde_json::to_string(&values) else {
                result.failed += 1;
                continue;
            };
            let account = connection_account(&id);
            if store.put(&account, &json).is_err() || store.get(&account).ok().flatten().as_deref() != Some(json.as_str()) {
                result.failed += 1;
                continue;
            }
            let before = records.servers[index].clone();
            records.servers[index]["values_in"] = json!(place);
            if self.write_records(&records).is_err() {
                records.servers[index] = before;
                result.failed += 1;
                continue;
            }
            secrets.values.remove(&id);
            // A failure here leaves a stale entry, which the next start removes.
            let _ = self.write_secrets(&secrets);
            result.moved += 1;
        }
        self.refresh_keeping(&records, &secrets);
        result
    }

    /// Sets the line for Settings: pending when a server still has values in the file while a store is there.
    fn refresh_keeping(&self, records: &Records, secrets: &Secrets) {
        let kind = self.store().kind();
        let pending = records.servers.iter().any(|v| {
            v.get("values_in").and_then(Value::as_str).is_none()
                && v.get("id").and_then(Value::as_str).is_some_and(|id| secrets.values.get(id).is_some_and(|m| !m.is_empty()))
        });
        self.set_keeping(if pending { TokenKeeping::values_move_pending(&kind) } else { kind.values_description() });
    }
}

/// The name of the store that a `values_in` value names.
fn place_name(place: &str) -> &'static str {
    match place {
        "keychain" => "Keychain",
        "secret_service" => "Secret Service",
        _ => "secure store",
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::secret::MemoryStore;
    use std::sync::Arc;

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
                .unwrap()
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
        let values = store.environment(&saved.id).unwrap();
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
        assert!(store.list().is_empty() && store.environment(&saved.id).unwrap().is_empty());
        assert!(!std::fs::read_to_string(store.secrets_path())
            .unwrap_or_default()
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
        let store = LocalStore::with_store(dir.path(), Box::new(FileStore::new(Box::new(Reverse), TokenKeeping::Dpapi)));
        let saved = store
            .save(&draft("Notes", json!({"API_KEY": "sk-protected-value"})))
            .unwrap();
        assert!(!std::fs::read_to_string(store.secrets_path())
            .unwrap()
            .contains("sk-protected-value"));
        assert_eq!(
            store
                .environment(&saved.id)
                .unwrap()
                .get("API_KEY")
                .map(String::as_str),
            Some("sk-protected-value")
        );
    }

    // MARK: Values in a secret store

    const SECRET: &str = "sk-test-connection-4821";

    /// A `MemoryStore` the test keeps a handle on.
    struct Shared(Arc<MemoryStore>);

    impl SecretStore for Shared {
        fn kind(&self) -> TokenKeeping {
            self.0.kind()
        }
        fn put(&self, account: &str, secret: &str) -> Result<(), StoreError> {
            self.0.put(account, secret)
        }
        fn get(&self, account: &str) -> Result<Option<String>, StoreError> {
            self.0.get(account)
        }
        fn delete(&self, account: &str) -> Result<(), StoreError> {
            self.0.delete(account)
        }
    }

    /// A store whose read-back differs from what was put.
    struct Altering(MemoryStore);

    impl SecretStore for Altering {
        fn kind(&self) -> TokenKeeping {
            TokenKeeping::Keychain
        }
        fn put(&self, account: &str, secret: &str) -> Result<(), StoreError> {
            self.0.put(account, secret)
        }
        fn get(&self, account: &str) -> Result<Option<String>, StoreError> {
            Ok(self.0.get(account)?.map(|s| s.replace(SECRET, "something-else")))
        }
        fn delete(&self, account: &str) -> Result<(), StoreError> {
            self.0.delete(account)
        }
    }

    fn all_bytes(dir: &Path) -> Vec<u8> {
        let mut all = Vec::new();
        for entry in std::fs::read_dir(dir).unwrap() {
            all.extend(std::fs::read(entry.unwrap().path()).unwrap());
        }
        all
    }

    fn holds(bytes: &[u8], text: &str) -> bool {
        bytes.windows(text.len()).any(|w| w == text.as_bytes())
    }

    fn with_memory(dir: &Path) -> (Arc<MemoryStore>, LocalStore) {
        let memory = Arc::new(MemoryStore::new());
        (memory.clone(), LocalStore::with_store(dir, Box::new(Shared(memory))))
    }

    /// A folder with a server saved the way an older build did: the value in the secrets file, no `values_in`.
    fn old_format(dir: &Path) -> LocalServer {
        LocalStore::new(dir).save(&draft("Notes", json!({"API_KEY": SECRET}))).unwrap()
    }

    #[test]
    fn a_save_puts_the_values_in_the_store_and_no_file_holds_them() {
        let dir = tempfile::tempdir().unwrap();
        let (memory, store) = with_memory(dir.path());
        let saved = store.save(&draft("Notes", json!({"API_KEY": SECRET}))).unwrap();
        assert_eq!(saved.values_in.as_deref(), Some("keychain"));
        assert_eq!(memory.accounts(), vec![connection_account(&saved.id)]);
        assert_eq!(memory.peek(&connection_account(&saved.id)).unwrap(), format!("{{\"API_KEY\":\"{SECRET}\"}}"));
        assert!(!holds(&all_bytes(dir.path()), SECRET));
        assert!(!store.secrets_path().exists());
        assert_eq!(store.environment(&saved.id).unwrap().get("API_KEY").map(String::as_str), Some(SECRET));
        assert_eq!(store.get(&saved.id).unwrap().values_in.as_deref(), Some("keychain"));
        // Editing with a blank value keeps the saved one, from the store.
        let mut edit = draft("Notes", json!({"API_KEY": ""}));
        edit["id"] = json!(saved.id);
        store.save(&edit).unwrap();
        assert_eq!(store.environment(&saved.id).unwrap().get("API_KEY").map(String::as_str), Some(SECRET));
        // No variable: the item goes.
        let mut none = draft("Notes", json!({}));
        none["id"] = json!(saved.id);
        let again = store.save(&none).unwrap();
        assert!(memory.accounts().is_empty() && again.values_in.is_none());
    }

    #[test]
    fn a_refused_save_writes_nothing() {
        let dir = tempfile::tempdir().unwrap();
        let (memory, store) = with_memory(dir.path());
        memory.fail_with(Some(StoreError::Locked("keychain is locked".into())));
        let error = store.save(&draft("Notes", json!({"API_KEY": SECRET}))).unwrap_err();
        assert_eq!(error, "The environment values could not be saved in the Keychain: keychain is locked. Nothing was saved.");
        assert!(std::fs::read_dir(dir.path()).unwrap().next().is_none(), "no file was made");
        assert!(store.list().is_empty());
    }

    #[test]
    fn migrate_moves_the_values_into_the_store_and_the_server_keeps_them() {
        let dir = tempfile::tempdir().unwrap();
        let old = old_format(dir.path());
        assert!(holds(&all_bytes(dir.path()), SECRET));
        let (memory, store) = with_memory(dir.path());
        assert_eq!(store.environment(&old.id).unwrap().get("API_KEY").map(String::as_str), Some(SECRET), "not moved yet, still readable");
        assert_eq!(store.migrate(), Migration { moved: 1, failed: 0 });
        assert_eq!(memory.accounts(), vec![connection_account(&old.id)]);
        assert!(memory.peek(&connection_account(&old.id)).unwrap().contains(SECRET));
        assert!(!holds(&all_bytes(dir.path()), SECRET), "no file holds the value");
        assert!(!store.secrets_path().exists(), "the empty secrets file is deleted");
        assert_eq!(store.get(&old.id).unwrap().values_in.as_deref(), Some("keychain"));
        assert_eq!(store.environment(&old.id).unwrap().get("API_KEY").map(String::as_str), Some(SECRET));
        assert_eq!(store.keeping().as_deref(), Some("Environment values are in the Keychain."));
        assert_eq!(store.migrate(), Migration::default(), "nothing left to move");
    }

    fn assert_unchanged_after(dir: &Path, store: &LocalStore, expected: Migration) {
        let (records, secrets) = (std::fs::read(store.records_path()).unwrap(), std::fs::read(store.secrets_path()).unwrap());
        assert_eq!(store.migrate(), expected);
        assert_eq!(std::fs::read(store.records_path()).unwrap(), records, "the records file is as it was");
        assert_eq!(std::fs::read(store.secrets_path()).unwrap(), secrets, "the secrets file is as it was");
        assert!(holds(&all_bytes(dir), SECRET));
        let pending = TokenKeeping::values_move_pending(&store.store().kind());
        assert_eq!(store.keeping().as_deref(), Some(pending.as_str()));
    }

    #[test]
    fn migrate_leaves_both_files_as_they_were_when_the_put_fails() {
        let dir = tempfile::tempdir().unwrap();
        old_format(dir.path());
        let (memory, store) = with_memory(dir.path());
        memory.fail_with(Some(StoreError::Refused("denied".into())));
        assert_unchanged_after(dir.path(), &store, Migration { moved: 0, failed: 1 });
        assert!(memory.accounts().is_empty());
        memory.fail_with(None);
        assert_eq!(store.migrate().moved, 1, "the next start moves it");
    }

    #[test]
    fn migrate_leaves_both_files_as_they_were_when_the_read_back_differs() {
        let dir = tempfile::tempdir().unwrap();
        old_format(dir.path());
        let store = LocalStore::with_store(dir.path(), Box::new(Altering(MemoryStore::new())));
        assert_unchanged_after(dir.path(), &store, Migration { moved: 0, failed: 1 });
    }

    #[cfg(unix)]
    #[test]
    fn migrate_leaves_both_files_as_they_were_when_the_record_cannot_be_written() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        old_format(dir.path());
        let (_memory, store) = with_memory(dir.path());
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o500)).unwrap();
        // Root ignores the mode, so a root run (the Linux container) cannot make the write fail.
        let writable = std::fs::File::create(dir.path().join("probe")).is_ok();
        if !writable {
            assert_unchanged_after(dir.path(), &store, Migration { moved: 0, failed: 1 });
        }
        std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700)).unwrap();
        if writable {
            eprintln!("skipped: the folder stays writable for this user");
        }
    }

    #[test]
    fn migrate_removes_a_leftover_file_entry_of_a_server_that_already_moved() {
        let dir = tempfile::tempdir().unwrap();
        let (memory, store) = with_memory(dir.path());
        let saved = store.save(&draft("Notes", json!({"API_KEY": SECRET}))).unwrap();
        // The state after a move that stopped between the record and the file.
        let file = json!({"version": 1, "values": {saved.id.clone(): {"API_KEY": {"value": SECRET}}}});
        std::fs::write(store.secrets_path(), file.to_string()).unwrap();
        assert_eq!(store.migrate().moved, 0);
        assert!(!store.secrets_path().exists());
        assert_eq!(memory.accounts().len(), 1);
    }

    #[test]
    fn a_pairing_item_next_to_the_values_is_untouched_by_save_migrate_and_remove() {
        let dir = tempfile::tempdir().unwrap();
        let old = old_format(dir.path());
        let (memory, store) = with_memory(dir.path());
        memory.seed("dev_1", "pairing-token-known");
        store.migrate();
        let saved = store.save(&draft("Files", json!({"K": "v"}))).unwrap();
        store.remove(&saved.id).unwrap();
        store.remove(&old.id).unwrap();
        assert_eq!(memory.accounts(), vec!["dev_1".to_string()]);
        assert_eq!(memory.peek("dev_1").as_deref(), Some("pairing-token-known"));
    }

    #[test]
    fn remove_deletes_the_item_and_the_record() {
        let dir = tempfile::tempdir().unwrap();
        let (memory, store) = with_memory(dir.path());
        let saved = store.save(&draft("Notes", json!({"API_KEY": SECRET}))).unwrap();
        store.remove(&saved.id).unwrap();
        assert!(memory.accounts().is_empty());
        assert!(store.list().is_empty());
        assert!(!holds(&all_bytes(dir.path()), SECRET));
    }

    #[test]
    fn remove_keeps_the_server_when_the_store_refuses_the_delete_and_says_which_store() {
        let dir = tempfile::tempdir().unwrap();
        let (memory, store) = with_memory(dir.path());
        let saved = store.save(&draft("Notes", json!({"API_KEY": SECRET}))).unwrap();
        memory.fail_delete_with(Some(StoreError::Locked("the keychain is locked".into())));
        let error = store.remove(&saved.id).unwrap_err();
        assert_eq!(
            error,
            "The environment values of Notes are still in the Keychain: locked: the keychain is locked. The server was not removed. Try again."
        );
        assert_eq!(store.list().len(), 1);
        assert_eq!(memory.accounts().len(), 1);
        memory.fail_delete_with(None);
        store.remove(&saved.id).unwrap();
        assert!(store.list().is_empty() && memory.accounts().is_empty());
    }

    #[test]
    fn a_locked_store_is_an_error_for_the_environment_and_a_missing_item_says_to_enter_the_values_again() {
        let dir = tempfile::tempdir().unwrap();
        let (memory, store) = with_memory(dir.path());
        let saved = store.save(&draft("Notes", json!({"API_KEY": SECRET}))).unwrap();
        memory.fail_with(Some(StoreError::Locked("locked".into())));
        assert_eq!(store.environment(&saved.id), Err(StoreError::Locked("locked".into())));
        let mut blank = draft("Notes", json!({"API_KEY": ""}));
        blank["id"] = json!(saved.id);
        let error = store.parse_draft(&blank).unwrap_err();
        assert!(error.starts_with("The saved environment values could not be read from the Keychain"), "{error}");
        memory.fail_with(None);
        memory.delete(&connection_account(&saved.id)).unwrap();
        let Err(StoreError::Unavailable(reason)) = store.environment(&saved.id) else { panic!("not an error") };
        assert!(reason.contains("Edit the server and enter the values again"), "{reason}");
    }

    #[test]
    fn values_kept_for_a_secret_service_that_is_not_running_are_an_error_and_the_file_is_not_used() {
        let dir = tempfile::tempdir().unwrap();
        let service = LocalStore::with_store(dir.path(), Box::new(MemoryStore::secret_service()));
        let saved = service.save(&draft("Notes", json!({"API_KEY": SECRET}))).unwrap();
        assert_eq!(saved.values_in.as_deref(), Some("secret_service"));
        let none = LocalStore::with_store(dir.path(), Box::new(FileStore::plain(FileReason::NoSecretService)));
        assert_eq!(none.environment(&saved.id), Err(StoreError::Unavailable("no Secret Service is running".into())));
        let error = none.remove(&saved.id).unwrap_err();
        assert!(error.contains("still in the Secret Service") && error.contains("The server was not removed"), "{error}");
        assert_eq!(none.list().len(), 1);
    }

    #[test]
    fn a_save_while_the_store_of_the_values_is_missing_changes_nothing() {
        let dir = tempfile::tempdir().unwrap();
        let service = LocalStore::with_store(dir.path(), Box::new(MemoryStore::secret_service()));
        let saved = service.save(&draft("Notes", json!({"API_KEY": SECRET}))).unwrap();
        let none = LocalStore::with_store(dir.path(), Box::new(FileStore::plain(FileReason::NoSecretService)));
        let mut edit = draft("Notes", json!({"API_KEY": "other"}));
        edit["id"] = json!(saved.id);
        let error = none.save(&edit).unwrap_err();
        assert!(error.contains("in the Secret Service") && error.contains("Nothing was saved"), "{error}");
        assert!(!none.secrets_path().exists());
    }

    #[cfg(unix)]
    #[test]
    fn with_no_secret_service_the_values_stay_in_the_0600_file_and_settings_says_so() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let store = LocalStore::with_store(dir.path(), Box::new(FileStore::plain(FileReason::NoSecretService)));
        let saved = store.save(&draft("Notes", json!({"API_KEY": SECRET}))).unwrap();
        assert!(saved.values_in.is_none());
        assert_eq!(std::fs::metadata(store.secrets_path()).unwrap().permissions().mode() & 0o777, 0o600);
        assert!(holds(&std::fs::read(store.secrets_path()).unwrap(), SECRET));
        assert_eq!(store.environment(&saved.id).unwrap().get("API_KEY").map(String::as_str), Some(SECRET));
        assert_eq!(store.migrate(), Migration::default());
        assert_eq!(
            store.keeping().as_deref(),
            Some("Environment values are in a file only your user can read, because no Secret Service is running.")
        );
    }

    #[test]
    fn debug_output_of_a_store_and_a_spec_holds_no_value() {
        let dir = tempfile::tempdir().unwrap();
        let (_memory, store) = with_memory(dir.path());
        let spec = store.parse_draft(&draft("Notes", json!({"API_KEY": SECRET}))).unwrap();
        store.save(&draft("Notes", json!({"API_KEY": SECRET}))).unwrap();
        assert!(!format!("{store:?} {spec:?}").contains(SECRET));
    }

    #[test]
    fn a_system_store_is_not_asked_until_it_is_used() {
        fn forbidden() -> Box<dyn SecretStore> {
            panic!("the system store was asked");
        }
        let dir = tempfile::tempdir().unwrap();
        let store = LocalStore::make(dir.path(), OnceLock::new(), Some(forbidden), None);
        assert_eq!(store.keeping(), None);
        assert!(store.list().is_empty());
        assert!(store.get("x").is_none());
        store.set_enabled("x", true).unwrap_err();
    }
}
