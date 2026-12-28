//! The Secret Service store against a real service: a private D-Bus session with a throwaway gnome-keyring. The GitHub Linux runner
//! has no Secret Service, so these tests are ignored in a plain `cargo test`. Run them in a container with `dbus` and `gnome-keyring`
//! installed, one session per command:
//!
//! ```text
//! T='cargo test -p ironpet-shell-core --locked --test secret_service -- --ignored --test-threads=1'
//! dbus-run-session -- sh -c "eval \$(printf pw | gnome-keyring-daemon --unlock) && $T secret_service_puts secret_service_pairing secret_service_moves secret_service_connection"
//! dbus-run-session -- sh -c "eval \$(printf pw | gnome-keyring-daemon --unlock) && $T secret_service_locked"
//! env -u DBUS_SESSION_BUS_ADDRESS cargo test -p ironpet-shell-core --locked --test secret_service -- --ignored secret_service_absent
//! ```
//!
//! The locked test leaves the keyring locked, so it has its own session. `secret_service_absent` needs no session bus at all. The
//! locked test also needs `python3` with `dbus-python` to lock the collection.
#![cfg(target_os = "linux")]

use std::time::Duration;

use ironpet_shell_core::pairing::{Pairing, PairingStore};
use ironpet_shell_core::secret::secret_service::SecretService;
use ironpet_shell_core::device_tools::local_servers::LocalStore;
use ironpet_shell_core::secret::secret_service::{attributes, label};
use ironpet_shell_core::secret::{connection_account, system_store, FileReason, SecretStore, StoreError, TokenKeeping};

const TOKEN: &str = "ss-token-known-3917";

fn pairing(account: &str) -> Pairing {
    Pairing { base_url: "http://127.0.0.1:1".into(), token: TOKEN.into(), device_id: account.into(), node_id: None, host_name: None, fingerprint: None, pairing_id: None }
}

fn bytes_of(dir: &std::path::Path) -> Vec<u8> {
    let mut all = Vec::new();
    for entry in std::fs::read_dir(dir).unwrap() {
        all.extend(std::fs::read(entry.unwrap().path()).unwrap());
    }
    all
}

fn has(haystack: &[u8], needle: &str) -> bool {
    haystack.windows(needle.len()).any(|w| w == needle.as_bytes())
}

#[test]
#[ignore = "needs a private D-Bus session with a Secret Service, see the file comment"]
fn secret_service_puts_gets_replaces_and_deletes_an_item() {
    let store = SecretService::new();
    assert_eq!(store.kind(), TokenKeeping::SecretService);
    assert_eq!(store.get("dev_ss_a").unwrap(), None);
    store.put("dev_ss_a", "one").unwrap();
    assert_eq!(store.get("dev_ss_a").unwrap().as_deref(), Some("one"));
    store.put("dev_ss_a", "two").unwrap();
    assert_eq!(store.get("dev_ss_a").unwrap().as_deref(), Some("two"));
    store.delete("dev_ss_a").unwrap();
    assert_eq!(store.get("dev_ss_a").unwrap(), None);
    store.delete("dev_ss_a").unwrap();
}

#[test]
#[ignore = "needs a private D-Bus session with a Secret Service, see the file comment"]
fn secret_service_pairing_is_not_in_the_files_loads_back_and_is_deleted_on_clear() {
    let dir = tempfile::tempdir().unwrap();
    assert!(matches!(system_store().kind(), TokenKeeping::SecretService), "the probe must find the service");
    let store = PairingStore::with_store(dir.path().join("p.json"), system_store());
    store.save(&pairing("dev_ss_b")).unwrap();
    assert!(!has(&bytes_of(dir.path()), TOKEN));
    assert_eq!(store.load().unwrap(), Some(pairing("dev_ss_b")));
    assert_eq!(SecretService::new().get("dev_ss_b").unwrap().as_deref(), Some(TOKEN));
    store.clear().unwrap();
    assert_eq!(SecretService::new().get("dev_ss_b").unwrap(), None);
}

#[test]
#[ignore = "needs a private D-Bus session with a Secret Service, see the file comment"]
fn secret_service_moves_a_plain_token_from_an_old_file() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("p.json");
    let plain = ironpet_shell_core::secret::FileStore::plain(FileReason::Plain);
    PairingStore::with_store(&path, Box::new(plain)).save(&pairing("dev_ss_c")).unwrap();
    assert!(has(&bytes_of(dir.path()), TOKEN));
    let store = PairingStore::with_store(&path, system_store());
    assert_eq!(store.load().unwrap().unwrap().token, TOKEN);
    assert!(!has(&bytes_of(dir.path()), TOKEN));
    assert_eq!(SecretService::new().get("dev_ss_c").unwrap().as_deref(), Some(TOKEN));
    store.clear().unwrap();
}

#[test]
#[ignore = "needs a private D-Bus session with a Secret Service, see the file comment"]
fn secret_service_locked_collection_is_an_error_and_never_a_file_fallback() {
    let service = SecretService::with_timeouts(Duration::from_secs(10), Duration::from_secs(3));
    service.put("dev_ss_d", TOKEN).unwrap();
    // Lock the default collection through the service's own interface.
    let locked = std::process::Command::new("python3")
        .arg("-c")
        .arg(LOCK)
        .status()
        .map(|s| s.success())
        .unwrap_or(false);
    assert!(locked, "could not lock the collection (python3 with dbus is needed in the container)");
    let err = service.get("dev_ss_d").unwrap_err();
    assert!(matches!(err, StoreError::Locked(_) | StoreError::Refused(_)), "{err:?}");
    assert!(!err.to_string().contains(TOKEN));
    // The probe still sees a service, so the app does not drop to a file.
    assert!(matches!(system_store().kind(), TokenKeeping::SecretService));
    let dir = tempfile::tempdir().unwrap();
    let store = PairingStore::with_store(dir.path().join("p.json"), Box::new(SecretService::with_timeouts(Duration::from_secs(10), Duration::from_secs(3))));
    assert!(store.save(&pairing("dev_ss_e")).is_err());
    assert!(bytes_of(dir.path()).is_empty(), "nothing is written when the service is locked");
}

const LOCK: &str = r#"
import dbus
bus = dbus.SessionBus()
svc = bus.get_object('org.freedesktop.secrets', '/org/freedesktop/secrets')
iface = dbus.Interface(svc, 'org.freedesktop.Secret.Service')
alias = iface.ReadAlias('default')
iface.Lock([alias])
"#;

#[test]
#[ignore = "needs a Linux session with no Secret Service and no session bus, see the file comment"]
fn secret_service_absent_keeps_the_token_in_a_file_with_mode_0600() {
    use std::os::unix::fs::PermissionsExt;
    assert!(std::env::var_os("DBUS_SESSION_BUS_ADDRESS").is_none(), "run this one without dbus-run-session");
    let kind = system_store().kind();
    assert_eq!(kind, TokenKeeping::File { reason: FileReason::NoSecretService });
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("p.json");
    let store = PairingStore::with_store(&path, system_store());
    store.save(&pairing("dev_ss_f")).unwrap();
    assert!(has(&std::fs::read(&path).unwrap(), TOKEN));
    assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    assert_eq!(store.token_keeping().description(), "The pairing token is in a file only your user can read, because no Secret Service is running.");
    assert_eq!(store.load().unwrap(), Some(pairing("dev_ss_f")));
    // The values of a connection stay in the 0600 file too, and Settings says so.
    let local = LocalStore::with_store(dir.path(), system_store());
    local.save(&serde_json::json!({"name": "Notes", "command": "npx", "environment": {"API_KEY": "sk-test-connection-4821"}})).unwrap();
    assert_eq!(std::fs::metadata(local.secrets_path()).unwrap().permissions().mode() & 0o777, 0o600);
    assert!(has(&std::fs::read(local.secrets_path()).unwrap(), "sk-test-connection-4821"));
    assert_eq!(local.migrate().moved, 0);
    assert_eq!(
        local.keeping().as_deref(),
        Some("Environment values are in a file only your user can read, because no Secret Service is running.")
    );
}

/// The pairing keeps the attributes and label an earlier build gave it, or its item would not be found again.
#[test]
fn the_pairing_keeps_its_attributes_and_a_connection_gets_its_own() {
    let pairing = attributes("dev_ss_a");
    assert_eq!(pairing.len(), 3);
    assert_eq!(pairing["application"], "ironpet");
    assert_eq!(pairing["kind"], "desktop-pairing");
    assert_eq!(pairing["device_id"], "dev_ss_a");
    assert_eq!(label("dev_ss_a"), "IronPet pairing token");
    let account = connection_account("lc-1");
    let connection = attributes(&account);
    assert_eq!(connection.len(), 3);
    assert_eq!(connection["application"], "ironpet");
    assert_eq!(connection["kind"], "device-connection");
    assert_eq!(connection["account"], account.as_str());
    assert_eq!(label(&account), "IronPet connection values");
}

#[test]
#[ignore = "needs a private D-Bus session with a Secret Service, see the file comment"]
fn secret_service_connection_values_are_put_read_and_deleted_next_to_a_pairing_item() {
    const VALUE: &str = "sk-test-connection-4821";
    let store = SecretService::new();
    store.put("dev_ss_c", TOKEN).unwrap();
    let account = connection_account("lc-ss-1");
    assert_eq!(store.get(&account).unwrap(), None);
    store.put(&account, "{\"API_KEY\":\"one\"}").unwrap();
    store.put(&account, "{\"API_KEY\":\"two\"}").unwrap();
    assert_eq!(store.get(&account).unwrap().as_deref(), Some("{\"API_KEY\":\"two\"}"));
    // The largest JSON the form allows: 32 values of 8192 bytes.
    let big: std::collections::BTreeMap<String, String> = (0..32).map(|i| (format!("VAR_{i}"), "x".repeat(8192))).collect();
    let big = serde_json::to_string(&big).unwrap();
    store.put(&account, &big).unwrap();
    assert_eq!(store.get(&account).unwrap().as_deref(), Some(big.as_str()));
    store.delete(&account).unwrap();
    assert_eq!(store.get(&account).unwrap(), None);
    store.delete(&account).unwrap();
    assert_eq!(store.get("dev_ss_c").unwrap().as_deref(), Some(TOKEN), "the pairing item is untouched");
    store.delete("dev_ss_c").unwrap();

    // Through the store of a connection: an old file moves in, and removing the server deletes the item.
    let dir = tempfile::tempdir().unwrap();
    let draft = serde_json::json!({"name": "Notes", "command": "npx", "environment": {"API_KEY": VALUE}});
    let old = LocalStore::new(dir.path()).save(&draft).unwrap();
    let local = LocalStore::with_store(dir.path(), Box::new(SecretService::new()));
    assert_eq!(local.migrate().moved, 1);
    assert!(!has(&bytes_of(dir.path()), VALUE));
    assert_eq!(local.environment(&old.id).unwrap().get("API_KEY").map(String::as_str), Some(VALUE));
    local.remove(&old.id).unwrap();
    assert_eq!(SecretService::new().get(&connection_account(&old.id)).unwrap(), None);
}
