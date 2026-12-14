//! Open at login: the entry that starts the app when the person signs in to the computer. Each system has its own place. The paths and
//! the text each one holds are pure functions, so they are tested everywhere. `SystemLogin` writes them.
//!
//! - Windows: the per-user Run key, `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`, value `IronPet`.
//! - Linux: an XDG autostart file, `$XDG_CONFIG_HOME/autostart/ironpet.desktop` (`~/.config/autostart` without the variable).
//! - macOS (the test copy): a LaunchAgent, `~/Library/LaunchAgents/ai.ironpet.desktop.plist`.

use std::path::{Path, PathBuf};

use crate::setup::Platform;

pub const RUN_KEY: &str = r"Software\Microsoft\Windows\CurrentVersion\Run";
pub const RUN_VALUE: &str = "IronPet";
pub const MAC_LABEL: &str = "ai.ironpet.desktop";

/// The Run key's value: the program's path in quotes, so a path with spaces starts.
pub fn windows_run_value(exe: &Path) -> String {
    format!("\"{}\"", exe.display())
}

/// The autostart file of the XDG spec.
pub fn linux_autostart_path(xdg_config_home: Option<&str>, home: &Path) -> PathBuf {
    let base = match xdg_config_home {
        Some(dir) if dir.starts_with('/') || Path::new(dir).is_absolute() => PathBuf::from(dir),
        _ => home.join(".config"),
    };
    base.join("autostart").join("ironpet.desktop")
}

/// The text of the autostart file. `Exec` quotes the path as the desktop entry spec asks, with `"` and `\` escaped.
pub fn linux_desktop_entry(exe: &Path) -> String {
    let path = exe.display().to_string().replace('\\', "\\\\").replace('"', "\\\"").replace('%', "%%");
    format!(
        "[Desktop Entry]\nType=Application\nName=IronPet\nComment=Your desktop pet\nExec=\"{path}\"\nTerminal=false\nX-GNOME-Autostart-enabled=true\n"
    )
}

pub fn mac_agent_path(home: &Path) -> PathBuf {
    home.join("Library").join("LaunchAgents").join(format!("{MAC_LABEL}.plist"))
}

/// The LaunchAgent: runs the program once at login and leaves it alone afterwards.
pub fn mac_plist(exe: &Path) -> String {
    let path = exe.display().to_string().replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;");
    format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n<plist version=\"1.0\">\n<dict>\n\t<key>Label</key>\n\t<string>{MAC_LABEL}</string>\n\t<key>ProgramArguments</key>\n\t<array>\n\t\t<string>{path}</string>\n\t</array>\n\t<key>RunAtLoad</key>\n\t<true/>\n</dict>\n</plist>\n"
    )
}

/// Where the system's own list of startup apps is, for a person who has to switch the entry on there. None on Linux, which has none.
pub fn settings_url(platform: Platform) -> Option<&'static str> {
    match platform {
        Platform::Windows => Some("ms-settings:startupapps"),
        Platform::Mac => Some("x-apple.systempreferences:com.apple.LoginItems-Extension"),
        Platform::Linux => None,
    }
}

/// What the button that opens that list says.
pub fn settings_label(platform: Platform) -> Option<&'static str> {
    match platform {
        Platform::Windows => Some("Open Startup apps settings"),
        Platform::Mac => Some("Open Login Items settings"),
        Platform::Linux => None,
    }
}

/// "Windows", "macOS" or "Linux", for the line that says the system refused.
pub fn system_name(platform: Platform) -> &'static str {
    match platform {
        Platform::Windows => "Windows",
        Platform::Mac => "macOS",
        Platform::Linux => "Linux",
    }
}

/// The one line that says what this system does for the switch, shown under it.
pub fn how_it_works(platform: Platform) -> &'static str {
    match platform {
        Platform::Windows => "Adds IronPet to your startup apps for this Windows account. Nothing is installed for other accounts.",
        Platform::Mac => "Adds a login item for this account.",
        Platform::Linux => "Adds an autostart entry in your config folder. Nothing is installed for other users.",
    }
}

/// What the first-run step and Settings call. A test gives its own.
pub trait LoginService {
    fn is_enabled(&self) -> bool;
    /// Switches the entry on or off. The error says why the system refused.
    fn set_enabled(&self, on: bool) -> Result<(), String>;
}

/// The entry on this computer.
pub struct SystemLogin;

fn home() -> Result<PathBuf, String> {
    let var = if cfg!(windows) { "USERPROFILE" } else { "HOME" };
    std::env::var_os(var).map(PathBuf::from).filter(|p| !p.as_os_str().is_empty()).ok_or_else(|| format!("{var} is not set"))
}

fn exe() -> Result<PathBuf, String> {
    std::env::current_exe().map_err(|e| format!("the program's path is unknown ({e})"))
}

fn write_file(path: &Path, text: &str) -> Result<(), String> {
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(|e| format!("could not create {} ({e})", dir.display()))?;
    }
    std::fs::write(path, text).map_err(|e| format!("could not write {} ({e})", path.display()))
}

fn remove_file(path: &Path) -> Result<(), String> {
    match std::fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(format!("could not remove {} ({e})", path.display())),
    }
}

#[cfg(not(windows))]
fn file_for_this_system() -> Result<(PathBuf, String), String> {
    let home = home()?;
    if cfg!(target_os = "macos") {
        Ok((mac_agent_path(&home), mac_plist(&exe()?)))
    } else {
        let xdg = std::env::var("XDG_CONFIG_HOME").ok();
        Ok((linux_autostart_path(xdg.as_deref(), &home), linux_desktop_entry(&exe()?)))
    }
}

#[cfg(not(windows))]
impl LoginService for SystemLogin {
    fn is_enabled(&self) -> bool {
        file_for_this_system().is_ok_and(|(path, _)| path.is_file())
    }

    fn set_enabled(&self, on: bool) -> Result<(), String> {
        let (path, text) = file_for_this_system()?;
        if on {
            write_file(&path, &text)
        } else {
            remove_file(&path)
        }
    }
}

#[cfg(windows)]
mod registry {
    use windows_sys::Win32::Foundation::ERROR_SUCCESS;
    use windows_sys::Win32::System::Registry::{
        RegCloseKey, RegDeleteValueW, RegOpenKeyExW, RegQueryValueExW, RegSetValueExW, HKEY, HKEY_CURRENT_USER, KEY_QUERY_VALUE,
        KEY_SET_VALUE, REG_SZ,
    };

    fn wide(text: &str) -> Vec<u16> {
        text.encode_utf16().chain(std::iter::once(0)).collect()
    }

    fn open(access: u32) -> Result<HKEY, String> {
        let mut key: HKEY = std::ptr::null_mut();
        let name = wide(super::RUN_KEY);
        // SAFETY: `name` is a NUL-terminated UTF-16 string and `key` is a valid out pointer.
        let status = unsafe { RegOpenKeyExW(HKEY_CURRENT_USER, name.as_ptr(), 0, access, &mut key) };
        if status == ERROR_SUCCESS {
            Ok(key)
        } else {
            Err(format!("the Run key could not be opened (error {status})"))
        }
    }

    pub fn is_set() -> bool {
        let Ok(key) = open(KEY_QUERY_VALUE) else { return false };
        let name = wide(super::RUN_VALUE);
        // SAFETY: a null data pointer asks only whether the value exists.
        let status = unsafe { RegQueryValueExW(key, name.as_ptr(), std::ptr::null(), std::ptr::null_mut(), std::ptr::null_mut(), std::ptr::null_mut()) };
        // SAFETY: `key` was opened above.
        unsafe { RegCloseKey(key) };
        status == ERROR_SUCCESS
    }

    pub fn set(value: Option<&str>) -> Result<(), String> {
        let key = open(KEY_SET_VALUE)?;
        let name = wide(super::RUN_VALUE);
        let status = match value {
            Some(text) => {
                let data = wide(text);
                // SAFETY: `data` holds `len * 2` bytes of UTF-16 with its NUL, which REG_SZ wants counted.
                unsafe { RegSetValueExW(key, name.as_ptr(), 0, REG_SZ, data.as_ptr().cast(), (data.len() * 2) as u32) }
            }
            // SAFETY: `name` is a NUL-terminated UTF-16 string.
            None => unsafe { RegDeleteValueW(key, name.as_ptr()) },
        };
        // SAFETY: `key` was opened above.
        unsafe { RegCloseKey(key) };
        // 2 is ERROR_FILE_NOT_FOUND: deleting a value that is not there is already what was asked.
        if status == ERROR_SUCCESS || (value.is_none() && status == 2) {
            Ok(())
        } else {
            Err(format!("the Run key refused the change (error {status})"))
        }
    }
}

#[cfg(windows)]
impl LoginService for SystemLogin {
    fn is_enabled(&self) -> bool {
        registry::is_set()
    }

    fn set_enabled(&self, on: bool) -> Result<(), String> {
        if on {
            registry::set(Some(&windows_run_value(&exe()?)))
        } else {
            registry::set(None)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_run_key_value_is_the_quoted_path() {
        assert_eq!(windows_run_value(Path::new(r"C:\Program Files\IronPet\ironpet.exe")), r#""C:\Program Files\IronPet\ironpet.exe""#);
        assert_eq!(RUN_KEY, r"Software\Microsoft\Windows\CurrentVersion\Run");
    }

    #[test]
    fn the_autostart_file_follows_xdg_config_home_when_it_is_absolute() {
        let home = Path::new("/home/me");
        assert_eq!(linux_autostart_path(None, home), Path::new("/home/me/.config/autostart/ironpet.desktop"));
        assert_eq!(linux_autostart_path(Some("/data/cfg"), home), Path::new("/data/cfg/autostart/ironpet.desktop"));
        assert_eq!(linux_autostart_path(Some("relative"), home), Path::new("/home/me/.config/autostart/ironpet.desktop"));
        assert_eq!(linux_autostart_path(Some(""), home), Path::new("/home/me/.config/autostart/ironpet.desktop"));
    }

    #[test]
    fn the_desktop_entry_starts_the_program_and_escapes_its_path() {
        let text = linux_desktop_entry(Path::new("/opt/iron pet/ironpet"));
        assert!(text.starts_with("[Desktop Entry]\nType=Application\n"));
        assert!(text.contains("Exec=\"/opt/iron pet/ironpet\"\n"));
        assert!(text.contains("Name=IronPet\n"));
        assert!(linux_desktop_entry(Path::new("/a\"b")).contains("Exec=\"/a\\\"b\""));
        // A percent sign is a field code in Exec, so it is doubled.
        assert!(linux_desktop_entry(Path::new("/home/a%b/ironpet")).contains("Exec=\"/home/a%%b/ironpet\""));
    }

    #[test]
    fn the_launch_agent_is_in_the_users_library_and_runs_the_program_at_load() {
        assert_eq!(mac_agent_path(Path::new("/Users/me")), Path::new("/Users/me/Library/LaunchAgents/ai.ironpet.desktop.plist"));
        let text = mac_plist(Path::new("/Applications/IronPet & Co/ironpet"));
        assert!(text.contains("<key>Label</key>\n\t<string>ai.ironpet.desktop</string>"));
        assert!(text.contains("<string>/Applications/IronPet &amp; Co/ironpet</string>"));
        assert!(text.contains("<key>RunAtLoad</key>\n\t<true/>"));
    }

    #[test]
    fn each_system_names_where_the_list_of_startup_apps_is() {
        assert_eq!(settings_url(Platform::Windows), Some("ms-settings:startupapps"));
        assert_eq!(settings_label(Platform::Mac), Some("Open Login Items settings"));
        assert_eq!(settings_url(Platform::Linux), None);
        assert_eq!(system_name(Platform::Windows), "Windows");
    }

    #[cfg(not(windows))]
    #[test]
    fn a_file_is_written_and_removed_where_the_system_looks() {
        let dir = std::env::temp_dir().join(format!("ironpet-login-{}", std::process::id()));
        let path = linux_autostart_path(dir.to_str(), Path::new("/unused"));
        write_file(&path, &linux_desktop_entry(Path::new("/x/ironpet"))).unwrap();
        assert!(std::fs::read_to_string(&path).unwrap().contains("Exec=\"/x/ironpet\""));
        remove_file(&path).unwrap();
        assert!(!path.exists());
        remove_file(&path).unwrap();
        let _ = std::fs::remove_dir_all(dir);
    }
}
