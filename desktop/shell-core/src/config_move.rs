//! The desktop app's folder on macOS, and the one-time move out of the folder it used before.
//!
//! The Swift app used `~/Library/Application Support/IronPet` before it moved to `~/.ironpet`, and at every start its migration
//! reads `desktop-settings.json` there, backs it up and deletes it. The desktop app therefore keeps its files in
//! `~/Library/Application Support/ai.ironpet.desktop`, a folder named like its bundle id that no other app uses.

use std::path::{Path, PathBuf};

/// The folder of the desktop app's files on macOS, under `home`.
pub fn mac_folder(home: &Path) -> PathBuf {
    home.join("Library").join("Application Support").join("ai.ironpet.desktop")
}

/// The folder the desktop app used on macOS before it had its own, under `home`.
pub fn old_mac_folder(home: &Path) -> PathBuf {
    home.join("Library").join("Application Support").join("IronPet")
}

const PAIRING: &str = "desktop-pairing.json";

/// The files the desktop app writes next to its pairing file, in the order they move. The pairing file is last, so a move that stops
/// halfway leaves the old folder holding the pairing and the next start finishes it.
const FILES: &[&str] = &[
    "desktop-settings.json",
    "device-tools.json",
    "device-notify.json",
    "device-screen.json",
    "device-connections-switch.json",
    "device-desktop.json",
    "device-tools-log.jsonl",
    "device-connections.json",
    "device-connections-secrets.json",
    PAIRING,
];

/// What a move did, for one line in the log.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct MoveReport {
    /// Names that are now in the new folder.
    pub moved: Vec<String>,
    /// Names that stayed in the old folder, with the reason.
    pub left: Vec<(String, String)>,
}

/// Moves the desktop app's own files from `old` to `new`. It does nothing unless `old` holds the pairing file and `new` does not: a
/// legacy folder of the Swift app never has a pairing file, so its `desktop-settings.json` stays for the Swift app's own migration,
/// and a new folder with a pairing is never overwritten. A name already in `new` stays where it is in `old`. Any other file in `old`
/// is left alone. A failure on one file stops the move and the next start tries again.
pub fn move_old_mac_folder(old: &Path, new: &Path) -> MoveReport {
    let mut report = MoveReport::default();
    if !old.join(PAIRING).is_file() || new.join(PAIRING).exists() {
        return report;
    }
    if let Err(e) = std::fs::create_dir_all(new) {
        report.left.push((PAIRING.to_string(), format!("cannot create {} ({e})", new.display())));
        return report;
    }
    for name in FILES {
        let from = old.join(name);
        if !from.is_file() {
            continue;
        }
        let to = new.join(name);
        if to.exists() {
            report.left.push((name.to_string(), "the new folder has it".into()));
            continue;
        }
        // Both folders are in the same `Application Support` folder, so a rename is one step and never leaves half a file.
        match std::fs::rename(&from, &to) {
            Ok(()) => report.moved.push(name.to_string()),
            Err(e) => {
                report.left.push((name.to_string(), e.to_string()));
                break;
            }
        }
    }
    report
}

/// The Swift app deletes `desktop-pairing.json` from the old folder at each start and keeps a copy in
/// `~/.ironpet/.migration-backup/pr1-<stamp>/`. When neither folder has a pairing, this copies the newest backup into `new`. The backup
/// is never moved or changed, and a pairing that exists is never replaced. Returns the file it copied from.
pub fn recover_pairing(home: &Path, old: &Path, new: &Path) -> Option<PathBuf> {
    if new.join(PAIRING).exists() || old.join(PAIRING).exists() {
        return None;
    }
    let backups = home.join(".ironpet").join(".migration-backup");
    let mut stamps: Vec<PathBuf> = std::fs::read_dir(backups)
        .ok()?
        .filter_map(Result::ok)
        .map(|e| e.path())
        .filter(|p| p.file_name().and_then(|n| n.to_str()).is_some_and(|n| n.starts_with("pr1-")) && p.join(PAIRING).is_file())
        .collect();
    // The stamp is `yyyyMMdd-HHmmss`, so the name order is the time order.
    stamps.sort();
    let from = stamps.pop()?.join(PAIRING);
    std::fs::create_dir_all(new).ok()?;
    let temp = new.join(format!("{PAIRING}.recover"));
    std::fs::copy(&from, &temp).ok()?;
    std::fs::rename(&temp, new.join(PAIRING)).ok()?;
    Some(from)
}

/// Runs the move for this account on macOS and prints one line when something moved or could not. Does nothing elsewhere and when
/// `IRONPET_DESKTOP_CONFIG` names the folder.
pub fn move_for_this_account() {
    if !cfg!(target_os = "macos") || crate::desktop_settings::config_dir_override().is_some() {
        return;
    }
    let Some(home) = std::env::var_os("HOME").filter(|h| !h.is_empty()).map(PathBuf::from) else { return };
    let report = move_old_mac_folder(&old_mac_folder(&home), &mac_folder(&home));
    if let Some(from) = recover_pairing(&home, &old_mac_folder(&home), &mac_folder(&home)) {
        eprintln!("ironpet: restored the pairing from {}", from.display());
    }
    if !report.moved.is_empty() {
        eprintln!("ironpet: moved {} into {}", report.moved.join(", "), mac_folder(&home).display());
    }
    for (name, why) in &report.left {
        eprintln!("ironpet: left {name} in the old folder: {why}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn write(dir: &Path, name: &str, text: &str) {
        std::fs::create_dir_all(dir).unwrap();
        std::fs::write(dir.join(name), text).unwrap();
    }

    fn read(dir: &Path, name: &str) -> String {
        std::fs::read_to_string(dir.join(name)).unwrap()
    }

    #[test]
    fn the_newest_backup_pairing_is_copied_when_no_pairing_exists_and_the_backups_stay() {
        let home = tempfile::tempdir().unwrap();
        let (old, new) = (old_mac_folder(home.path()), mac_folder(home.path()));
        let backups = home.path().join(".ironpet").join(".migration-backup");
        write(&backups.join("pr1-20261201-100000"), "desktop-pairing.json", "older");
        write(&backups.join("pr1-20261215-100000"), "desktop-pairing.json", "newer");
        assert_eq!(recover_pairing(home.path(), &old, &new), Some(backups.join("pr1-20261215-100000").join("desktop-pairing.json")));
        assert_eq!(read(&new, "desktop-pairing.json"), "newer");
        assert_eq!(read(&backups.join("pr1-20261201-100000"), "desktop-pairing.json"), "older");
        assert_eq!(read(&backups.join("pr1-20261215-100000"), "desktop-pairing.json"), "newer");
        // With a pairing in the new folder nothing is copied.
        write(&backups.join("pr1-20261220-100000"), "desktop-pairing.json", "newest");
        assert_eq!(recover_pairing(home.path(), &old, &new), None);
        assert_eq!(read(&new, "desktop-pairing.json"), "newer");
    }

    #[test]
    fn no_backup_is_copied_while_the_old_folder_still_has_a_pairing() {
        let home = tempfile::tempdir().unwrap();
        let (old, new) = (old_mac_folder(home.path()), mac_folder(home.path()));
        write(&old, "desktop-pairing.json", "live");
        write(&home.path().join(".ironpet/.migration-backup/pr1-20261201-100000"), "desktop-pairing.json", "b");
        assert_eq!(recover_pairing(home.path(), &old, &new), None);
        assert!(!new.join("desktop-pairing.json").exists());
    }

    #[test]
    fn the_folders_are_named_under_application_support() {
        assert_eq!(mac_folder(Path::new("/Users/me")), Path::new("/Users/me/Library/Application Support/ai.ironpet.desktop"));
        assert_eq!(old_mac_folder(Path::new("/Users/me")), Path::new("/Users/me/Library/Application Support/IronPet"));
    }

    #[test]
    fn the_desktop_files_move_and_the_pairing_stays_valid() {
        let home = tempfile::tempdir().unwrap();
        let (old, new) = (old_mac_folder(home.path()), mac_folder(home.path()));
        write(&old, "desktop-pairing.json", "pairing");
        write(&old, "desktop-settings.json", "settings");
        write(&old, "device-tools.json", "switch");
        write(&old, "device-tools-log.jsonl", "log");
        write(&old, "something-else.txt", "not ours");
        let report = move_old_mac_folder(&old, &new);
        assert_eq!(report.moved, ["desktop-settings.json", "device-tools.json", "device-tools-log.jsonl", "desktop-pairing.json"]);
        assert!(report.left.is_empty());
        assert_eq!(read(&new, "desktop-pairing.json"), "pairing");
        assert_eq!(read(&new, "desktop-settings.json"), "settings");
        assert_eq!(read(&new, "device-tools.json"), "switch");
        assert!(!old.join("desktop-pairing.json").exists());
        assert!(!old.join("desktop-settings.json").exists());
        // A file that is not the desktop app's stays where it was.
        assert_eq!(read(&old, "something-else.txt"), "not ours");
        assert!(!new.join("something-else.txt").exists());
    }

    #[test]
    fn a_folder_with_only_the_swift_apps_legacy_settings_is_left_alone() {
        let home = tempfile::tempdir().unwrap();
        let (old, new) = (old_mac_folder(home.path()), mac_folder(home.path()));
        write(&old, "desktop-settings.json", "legacy");
        let report = move_old_mac_folder(&old, &new);
        assert_eq!(report, MoveReport::default());
        assert_eq!(read(&old, "desktop-settings.json"), "legacy");
        assert!(!new.exists());
    }

    #[test]
    fn a_missing_old_folder_does_nothing() {
        let home = tempfile::tempdir().unwrap();
        assert_eq!(move_old_mac_folder(&old_mac_folder(home.path()), &mac_folder(home.path())), MoveReport::default());
        assert!(!mac_folder(home.path()).exists());
    }

    #[test]
    fn a_new_folder_with_a_pairing_is_never_overwritten() {
        let home = tempfile::tempdir().unwrap();
        let (old, new) = (old_mac_folder(home.path()), mac_folder(home.path()));
        write(&old, "desktop-pairing.json", "old pairing");
        write(&old, "desktop-settings.json", "old settings");
        write(&new, "desktop-pairing.json", "new pairing");
        let report = move_old_mac_folder(&old, &new);
        assert_eq!(report, MoveReport::default());
        assert_eq!(read(&new, "desktop-pairing.json"), "new pairing");
        assert_eq!(read(&old, "desktop-pairing.json"), "old pairing");
        assert_eq!(read(&old, "desktop-settings.json"), "old settings");
        assert!(!new.join("desktop-settings.json").exists());
    }

    #[test]
    fn a_name_the_new_folder_already_has_is_not_overwritten() {
        let home = tempfile::tempdir().unwrap();
        let (old, new) = (old_mac_folder(home.path()), mac_folder(home.path()));
        write(&old, "desktop-pairing.json", "pairing");
        write(&old, "desktop-settings.json", "old settings");
        write(&new, "desktop-settings.json", "new settings");
        let report = move_old_mac_folder(&old, &new);
        assert_eq!(report.moved, ["desktop-pairing.json"]);
        assert_eq!(report.left, [("desktop-settings.json".to_string(), "the new folder has it".to_string())]);
        assert_eq!(read(&new, "desktop-settings.json"), "new settings");
        assert_eq!(read(&old, "desktop-settings.json"), "old settings");
    }

    /// A move that stopped after some files: the pairing, which moves last, is still in the old folder, so the next start finishes it and
    /// nothing is lost or duplicated.
    #[test]
    fn an_interrupted_move_is_finished_by_the_next_start() {
        let home = tempfile::tempdir().unwrap();
        let (old, new) = (old_mac_folder(home.path()), mac_folder(home.path()));
        write(&old, "desktop-pairing.json", "pairing");
        write(&old, "device-notify.json", "notify");
        write(&old, "device-connections.json", "servers");
        // The first run got as far as the settings and one switch file.
        write(&new, "desktop-settings.json", "settings");
        write(&new, "device-tools.json", "switch");
        let report = move_old_mac_folder(&old, &new);
        assert_eq!(report.moved, ["device-notify.json", "device-connections.json", "desktop-pairing.json"]);
        for (name, text) in [("desktop-pairing.json", "pairing"), ("desktop-settings.json", "settings"), ("device-tools.json", "switch"), ("device-notify.json", "notify"), ("device-connections.json", "servers")] {
            assert_eq!(read(&new, name), text, "{name}");
        }
        assert!(!old.join("desktop-pairing.json").exists());
        // A third start finds the pairing in the new folder and does nothing.
        assert_eq!(move_old_mac_folder(&old, &new), MoveReport::default());
    }

    #[test]
    fn a_new_folder_that_cannot_be_made_leaves_everything_in_the_old_one() {
        let home = tempfile::tempdir().unwrap();
        let (old, new) = (old_mac_folder(home.path()), mac_folder(home.path()));
        write(&old, "desktop-pairing.json", "pairing");
        write(&old, "device-notify.json", "notify");
        // A file where the new folder should be makes the folder impossible.
        std::fs::write(&new, "in the way").unwrap();
        let report = move_old_mac_folder(&old, &new);
        assert!(report.moved.is_empty());
        assert_eq!(report.left.len(), 1);
        assert_eq!(read(&old, "desktop-pairing.json"), "pairing");
        assert_eq!(read(&old, "device-notify.json"), "notify");
    }
}
