//! A switch of one tool group: one file in the app's config folder, `device-tools.json` for "Commands and files" and one more file for
//! each other group (`Group::switch_file`). It names the pairing it was turned on
//! for, so a new pairing (another server, the same one paired again) finds it off. Only `set` writes it, and only the Settings
//! toggle and a test call `set`. It is read from the file on every list and every call, so nothing held in memory and nothing the
//! server sends can leave it on.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use super::groups::Group;
use crate::pairing::Pairing;

pub const FILE_NAME: &str = "device-tools.json";

#[derive(Serialize, Deserialize)]
struct Stored {
    /// The pairing key the switch was turned on for.
    key: String,
    on: bool,
}

/// The key of a pairing: the random id the app made when it saved the pairing, the device id the server gave this computer and the
/// pin when the pairing has one. It never depends on the address, so pairing the same address again gives a new key. `None` for a
/// pairing that has no id yet, which reads as off.
pub fn pairing_key(pairing: &Pairing) -> Option<String> {
    let id = pairing.pairing_id.as_deref().filter(|id| !id.is_empty())?;
    let pin = pairing.fingerprint.as_deref().map(str::trim).filter(|p| !p.is_empty()).unwrap_or("-");
    Some(format!("{id}:{}:{pin}", pairing.device_id))
}

#[derive(Debug, Clone)]
pub struct SwitchStore {
    path: PathBuf,
}

impl SwitchStore {
    pub fn new(path: impl Into<PathBuf>) -> Self {
        Self { path: path.into() }
    }

    /// A store with no file: it reads off, and `set` fails.
    pub fn never_on() -> Self {
        Self { path: PathBuf::new() }
    }

    /// `device-tools.json` in `config_dir`, the switch of "Commands and files".
    pub fn in_dir(config_dir: &Path) -> Self {
        Self::for_group(config_dir, Group::Commands)
    }

    /// The switch file of `group` in `config_dir`.
    pub fn for_group(config_dir: &Path, group: Group) -> Self {
        Self::new(config_dir.join(group.switch_file()))
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    /// True only when the file says on for exactly this pairing key. A missing, unreadable or foreign file is off.
    pub fn is_on(&self, key: &str) -> bool {
        let Ok(text) = std::fs::read_to_string(&self.path) else { return false };
        serde_json::from_str::<Stored>(&text).is_ok_and(|stored| stored.on && stored.key == key)
    }

    /// Turns the switch on or off for one pairing. The only function that writes the file.
    pub fn set(&self, key: &str, on: bool) -> std::io::Result<()> {
        let text = serde_json::to_string_pretty(&Stored { key: key.to_string(), on }).map_err(std::io::Error::other)?;
        crate::device_tools::write_private(&self.path, text.as_bytes())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pairing(id: Option<&str>, device: &str, pin: Option<&str>, base: &str) -> Pairing {
        Pairing {
            base_url: base.into(),
            token: "tok-123456".into(),
            device_id: device.into(),
            node_id: None,
            host_name: Some("Studio".into()),
            fingerprint: pin.map(str::to_string),
            pairing_id: id.map(str::to_string),
        }
    }

    #[test]
    fn the_key_has_the_pairing_id_the_device_and_the_pin_and_never_the_address() {
        let a = pairing(Some("p1"), "dev", Some("aabb"), "https://one.example:1");
        let b = pairing(Some("p1"), "dev", Some("aabb"), "https://two.example:2");
        assert_eq!(pairing_key(&a).unwrap(), "p1:dev:aabb");
        assert_eq!(pairing_key(&a), pairing_key(&b));
        assert_eq!(pairing_key(&pairing(Some("p1"), "dev", None, "https://one.example:1")).unwrap(), "p1:dev:-");
        assert_eq!(pairing_key(&pairing(None, "dev", None, "https://one.example:1")), None);
        assert_eq!(pairing_key(&pairing(Some(""), "dev", None, "https://one.example:1")), None);
    }

    #[test]
    fn the_address_paired_again_gets_a_new_id_and_so_a_new_key() {
        let first = pairing(Some("id-one"), "dev", None, "https://same.example:1");
        let again = pairing(Some("id-two"), "dev", None, "https://same.example:1");
        assert_ne!(pairing_key(&first), pairing_key(&again));
        let dir = tempfile::tempdir().unwrap();
        let store = SwitchStore::in_dir(dir.path());
        store.set(&pairing_key(&first).unwrap(), true).unwrap();
        assert!(store.is_on(&pairing_key(&first).unwrap()));
        assert!(!store.is_on(&pairing_key(&again).unwrap()), "a new pairing reads off");
    }

    #[test]
    fn it_is_off_without_a_file_with_a_broken_file_and_after_turning_it_off() {
        let dir = tempfile::tempdir().unwrap();
        let store = SwitchStore::in_dir(dir.path());
        assert!(!store.is_on("k"));
        std::fs::write(store.path(), "not json").unwrap();
        assert!(!store.is_on("k"));
        std::fs::write(store.path(), r#"{"key":"k","on":"yes"}"#).unwrap();
        assert!(!store.is_on("k"));
        store.set("k", true).unwrap();
        assert!(store.is_on("k"));
        store.set("k", false).unwrap();
        assert!(!store.is_on("k"));
    }

    #[test]
    fn it_is_read_from_the_file_each_time() {
        let dir = tempfile::tempdir().unwrap();
        let store = SwitchStore::in_dir(dir.path());
        store.set("k", true).unwrap();
        assert!(store.is_on("k"));
        // A change of the file by anything else shows at the next read, so no copy in memory outlives it.
        std::fs::write(store.path(), r#"{"key":"k","on":false}"#).unwrap();
        assert!(!store.is_on("k"));
    }

    #[cfg(unix)]
    #[test]
    fn the_file_has_mode_0600() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let store = SwitchStore::in_dir(dir.path());
        store.set("k", true).unwrap();
        store.set("k", false).unwrap();
        assert_eq!(std::fs::metadata(store.path()).unwrap().permissions().mode() & 0o777, 0o600);
    }
}
