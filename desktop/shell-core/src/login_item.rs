//! Open at login: the entry that starts the app when the person signs in to the computer. Each system has its own place. The paths and
//! the text each one holds are pure functions, so they are tested everywhere. `SystemLogin` writes them.
//!
//! - Windows: the per-user Run key, `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`, value `IronPet`.
//! - Linux: an XDG autostart file, `$XDG_CONFIG_HOME/autostart/ironpet.desktop` (`~/.config/autostart` without the variable).
//! - macOS in an app bundle (`IronPet Desktop.app`): `SMAppService.mainAppService`, so System Settings, Login Items lists the app by
//!   its name. Turning it on also removes an old LaunchAgent, so the app does not start twice.
//! - macOS outside a bundle (a plain binary, as a developer runs it): a LaunchAgent, `~/Library/LaunchAgents/ai.ironpet.desktop.plist`.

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

/// How a Mac keeps the entry: through the system's login item service for an app bundle, or a LaunchAgent file for a plain binary.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MacLoginWay {
    MainApp,
    LaunchAgent,
}

pub fn mac_way(in_bundle: bool) -> MacLoginWay {
    if in_bundle {
        MacLoginWay::MainApp
    } else {
        MacLoginWay::LaunchAgent
    }
}

/// Whether `exe` is the program of an app bundle: its path ends in `<name>.app/Contents/MacOS/<program>`.
pub fn in_app_bundle(exe: &Path) -> bool {
    let Some(macos) = exe.parent() else { return false };
    let Some(contents) = macos.parent() else { return false };
    let Some(bundle) = contents.parent() else { return false };
    macos.file_name().is_some_and(|n| n == "MacOS")
        && contents.file_name().is_some_and(|n| n == "Contents")
        && bundle.extension().is_some_and(|e| e == "app")
}

/// What the system says about the app's login item.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MainAppStatus {
    NotRegistered,
    Enabled,
    /// Registered, but the person has to allow it in System Settings, Login Items.
    RequiresApproval,
    NotFound,
}

/// `SMAppService.mainAppService`. A test gives its own.
pub trait MainAppService {
    fn status(&self) -> MainAppStatus;
    fn register(&self) -> Result<(), String>;
    fn unregister(&self) -> Result<(), String>;
}

/// Whether the entry is on, for `way`. `agent` is the LaunchAgent file's path.
pub fn mac_is_enabled(way: MacLoginWay, agent: &Path, service: &dyn MainAppService) -> bool {
    match way {
        MacLoginWay::MainApp => service.status() == MainAppStatus::Enabled,
        MacLoginWay::LaunchAgent => agent.is_file(),
    }
}

/// Switches the entry on or off for the bundle's way. In a bundle both directions remove the old LaunchAgent file. Switching on
/// answers an error when the system wants the person's approval, and the error points at the Login Items button.
pub fn mac_set_bundle_login(on: bool, agent: &Path, service: &dyn MainAppService) -> Result<(), String> {
    if on {
        // Register first: if it fails, the old LaunchAgent still starts the app at login.
        if service.status() != MainAppStatus::Enabled {
            service.register()?;
        }
        remove_file(agent)?;
        match service.status() {
            MainAppStatus::Enabled => Ok(()),
            MainAppStatus::RequiresApproval => Err("macOS needs you to allow IronPet Desktop under Login Items. Use the button below to open that list.".into()),
            MainAppStatus::NotFound => Err("macOS did not find this app to start at login. Run it from the Applications folder.".into()),
            MainAppStatus::NotRegistered => Err("macOS did not register the login item.".into()),
        }
    } else {
        remove_file(agent)?;
        match service.status() {
            MainAppStatus::NotRegistered | MainAppStatus::NotFound => Ok(()),
            _ => service.unregister(),
        }
    }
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
        Platform::Mac => "Adds IronPet Desktop to your login items for this account.",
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

#[cfg(target_os = "macos")]
mod main_app {
    use super::{MainAppService, MainAppStatus};
    use objc2_service_management::{SMAppService, SMAppServiceStatus};

    /// The real service of this process's bundle.
    pub struct System;

    impl MainAppService for System {
        fn status(&self) -> MainAppStatus {
            // SAFETY: `mainAppService` and `status` take no pointers.
            let status = unsafe { SMAppService::mainAppService().status() };
            match status {
                SMAppServiceStatus::Enabled => MainAppStatus::Enabled,
                SMAppServiceStatus::RequiresApproval => MainAppStatus::RequiresApproval,
                SMAppServiceStatus::NotFound => MainAppStatus::NotFound,
                _ => MainAppStatus::NotRegistered,
            }
        }

        fn register(&self) -> Result<(), String> {
            // SAFETY: the call takes no pointers and answers the error as a value.
            unsafe { SMAppService::mainAppService().registerAndReturnError() }.map_err(|e| format!("macOS refused the login item ({})", e.localizedDescription()))
        }

        fn unregister(&self) -> Result<(), String> {
            // SAFETY: as above.
            unsafe { SMAppService::mainAppService().unregisterAndReturnError() }.map_err(|e| format!("macOS refused to remove the login item ({})", e.localizedDescription()))
        }
    }
}

#[cfg(target_os = "macos")]
impl LoginService for SystemLogin {
    fn is_enabled(&self) -> bool {
        let Ok(home) = home() else { return false };
        let way = mac_way(exe().is_ok_and(|e| in_app_bundle(&e)));
        mac_is_enabled(way, &mac_agent_path(&home), &main_app::System)
    }

    fn set_enabled(&self, on: bool) -> Result<(), String> {
        let home = home()?;
        let exe = exe()?;
        match mac_way(in_app_bundle(&exe)) {
            MacLoginWay::MainApp => mac_set_bundle_login(on, &mac_agent_path(&home), &main_app::System),
            MacLoginWay::LaunchAgent if on => write_file(&mac_agent_path(&home), &mac_plist(&exe)),
            MacLoginWay::LaunchAgent => remove_file(&mac_agent_path(&home)),
        }
    }
}

#[cfg(not(any(windows, target_os = "macos")))]
fn autostart_file() -> Result<(PathBuf, String), String> {
    let home = home()?;
    let xdg = std::env::var("XDG_CONFIG_HOME").ok();
    Ok((linux_autostart_path(xdg.as_deref(), &home), linux_desktop_entry(&exe()?)))
}

#[cfg(not(any(windows, target_os = "macos")))]
impl LoginService for SystemLogin {
    fn is_enabled(&self) -> bool {
        autostart_file().is_ok_and(|(path, _)| path.is_file())
    }

    fn set_enabled(&self, on: bool) -> Result<(), String> {
        let (path, text) = autostart_file()?;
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
    fn a_path_inside_an_app_bundle_is_a_bundle() {
        assert!(in_app_bundle(Path::new("/Applications/IronPet Desktop.app/Contents/MacOS/ironpet")));
        assert!(!in_app_bundle(Path::new("/Users/me/ironpet/desktop/target/release/ironpet")));
        assert!(!in_app_bundle(Path::new("/Applications/IronPet Desktop.app/Contents/Resources/ironpet")));
        assert!(!in_app_bundle(Path::new("/Applications/Tools/Contents/MacOS/ironpet")));
        assert!(!in_app_bundle(Path::new("ironpet")));
    }

    #[test]
    fn a_bundle_uses_the_login_item_service_and_a_plain_binary_the_launch_agent() {
        assert_eq!(mac_way(true), MacLoginWay::MainApp);
        assert_eq!(mac_way(false), MacLoginWay::LaunchAgent);
    }

    struct FakeService {
        status: std::cell::Cell<MainAppStatus>,
        after_register: MainAppStatus,
        calls: std::cell::RefCell<Vec<&'static str>>,
    }

    impl FakeService {
        fn new(status: MainAppStatus, after_register: MainAppStatus) -> Self {
            Self { status: status.into(), after_register, calls: Default::default() }
        }
    }

    impl MainAppService for FakeService {
        fn status(&self) -> MainAppStatus {
            self.status.get()
        }
        fn register(&self) -> Result<(), String> {
            self.calls.borrow_mut().push("register");
            self.status.set(self.after_register);
            Ok(())
        }
        fn unregister(&self) -> Result<(), String> {
            self.calls.borrow_mut().push("unregister");
            self.status.set(MainAppStatus::NotRegistered);
            Ok(())
        }
    }

    fn agent_file(dir: &Path) -> PathBuf {
        let path = mac_agent_path(dir);
        write_file(&path, "old agent").unwrap();
        path
    }

    #[test]
    fn turning_it_on_in_a_bundle_registers_the_app_and_removes_the_old_launch_agent() {
        let home = tempfile::tempdir().unwrap();
        let agent = agent_file(home.path());
        let service = FakeService::new(MainAppStatus::NotRegistered, MainAppStatus::Enabled);
        assert!(!mac_is_enabled(MacLoginWay::MainApp, &agent, &service));
        mac_set_bundle_login(true, &agent, &service).unwrap();
        assert_eq!(*service.calls.borrow(), ["register"]);
        assert!(!agent.exists());
        assert!(mac_is_enabled(MacLoginWay::MainApp, &agent, &service));
    }

    #[test]
    fn turning_it_off_in_a_bundle_unregisters_the_app() {
        let home = tempfile::tempdir().unwrap();
        let agent = agent_file(home.path());
        let service = FakeService::new(MainAppStatus::Enabled, MainAppStatus::Enabled);
        mac_set_bundle_login(false, &agent, &service).unwrap();
        assert_eq!(*service.calls.borrow(), ["unregister"]);
        assert!(!agent.exists());
        assert!(!mac_is_enabled(MacLoginWay::MainApp, &agent, &service));
        // Off again with nothing registered is not an error and calls nothing.
        mac_set_bundle_login(false, &agent, &service).unwrap();
        assert_eq!(*service.calls.borrow(), ["unregister"]);
    }

    #[test]
    fn turning_it_on_when_already_enabled_does_not_register_again() {
        let home = tempfile::tempdir().unwrap();
        let agent = agent_file(home.path());
        let service = FakeService::new(MainAppStatus::Enabled, MainAppStatus::Enabled);
        mac_set_bundle_login(true, &agent, &service).unwrap();
        assert!(service.calls.borrow().is_empty());
        assert!(!agent.exists());
    }

    #[test]
    fn a_login_item_that_needs_approval_is_an_error_that_names_the_button() {
        let home = tempfile::tempdir().unwrap();
        let agent = home.path().join("none.plist");
        let service = FakeService::new(MainAppStatus::NotRegistered, MainAppStatus::RequiresApproval);
        let error = mac_set_bundle_login(true, &agent, &service).unwrap_err();
        assert!(error.contains("Login Items") && error.contains("button"), "{error}");
        assert!(!mac_is_enabled(MacLoginWay::MainApp, &agent, &service));
    }

    #[test]
    fn a_plain_binary_checks_the_launch_agent_file() {
        let home = tempfile::tempdir().unwrap();
        let agent = mac_agent_path(home.path());
        let service = FakeService::new(MainAppStatus::Enabled, MainAppStatus::Enabled);
        assert!(!mac_is_enabled(MacLoginWay::LaunchAgent, &agent, &service));
        write_file(&agent, "x").unwrap();
        assert!(mac_is_enabled(MacLoginWay::LaunchAgent, &agent, &service));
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
