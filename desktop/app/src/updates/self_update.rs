//! Linux: finds a newer signed release, downloads it in the background and installs it when the person presses "Restart to update".
//! What is decided is in `ironpet_shell_core::updates::self_update`, with its tests. This file runs the thread, reads the activity that
//! holds a restart back, and restarts the app after the install.

use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use gpui::App;
use ironpet_shell_core::client::Client;
use ironpet_shell_core::desktop_settings::{DesktopSettings, SettingsStore};
use ironpet_shell_core::updates::self_update::{
    public_key, Activity, Env, Feed, HttpDownloader, HttpFeed, Installer, LinuxInstaller, Platform, State, Updater,
};
use ironpet_shell_core::updates::RELEASE_VERSION;

use super::{settings_now, View};

static UPDATER: Mutex<Option<Updater>> = Mutex::new(None);
/// What Settings shows. The thread writes it while a check runs, so the screen never waits for the network.
static SHOWN: Mutex<State> = Mutex::new(State::Idle);
static ACTIVITY: Mutex<Activity> = Mutex::new(Activity { agent_turn: false, voice_recording: false, meeting_recording: false });
/// The client of the paired server, when the server is on this computer. The thread asks it whether a session runs.
static LOCAL_CLIENT: Mutex<Option<Arc<Client>>> = Mutex::new(None);
static FORCE: AtomicBool = AtomicBool::new(false);
static INSTALL: AtomicBool = AtomicBool::new(false);
static RESET: AtomicBool = AtomicBool::new(false);
static RESTART: AtomicBool = AtomicBool::new(false);

fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

/// Why this copy does not update itself, or None when it does.
pub fn off_reason() -> Option<String> {
    static REASON: OnceLock<Option<String>> = OnceLock::new();
    REASON
        .get_or_init(|| {
            if RELEASE_VERSION.is_none() {
                return Some("This build has no release version, so it does not look for newer ones.".to_string());
            }
            if public_key().is_none() {
                return Some("This build has no update key, so it only tells you when a newer version exists.".to_string());
            }
            LinuxInstaller.available().err()
        })
        .clone()
}

/// Whether the updater runs: a release version, a public key, and an install that can be updated.
pub fn runs() -> bool {
    cfg!(target_os = "linux") && off_reason().is_none()
}

fn updates_dir() -> PathBuf {
    SettingsStore::default_path().and_then(|p| p.parent().map(|d| d.join("updates"))).unwrap_or_else(|| PathBuf::from("updates"))
}

fn feed() -> Feed {
    match Feed::from_env(std::env::var("IRONPET_UPDATE_FEED").ok().as_deref()) {
        Ok(feed) => feed,
        Err(e) => {
            eprintln!("ironpet: {e}. The release list of GitHub is used.");
            Feed::github()
        }
    }
}

fn publish(state: &State) {
    *lock(&SHOWN) = state.clone();
    crate::signal::ring();
}

/// Whether a session runs on the server on this computer. A server on another computer never holds a restart back.
fn server_busy() -> bool {
    let client = lock(&LOCAL_CLIENT).clone();
    client.is_some_and(|client| client.agent_sessions().is_ok_and(|sessions| sessions.iter().any(|s| s.status == "running")))
}

fn activity() -> Activity {
    let mut activity = *lock(&ACTIVITY);
    activity.agent_turn = activity.agent_turn || server_busy();
    activity
}

/// Starts the thread: it looks at the setting on every turn, so turning it off takes effect at once.
pub fn start() {
    let spawned = std::thread::Builder::new().name("ironpet-self-update".into()).spawn(|| loop {
        turn();
        std::thread::sleep(Duration::from_secs(2));
    });
    if let Err(e) = spawned {
        eprintln!("ironpet: cannot start the updater: {e}");
    }
}

fn turn() {
    let now = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
    let mut updater = lock(&UPDATER).take().unwrap_or_default();
    if RESET.swap(false, Ordering::SeqCst) {
        updater.reset();
        publish(updater.state());
    }
    let enabled = !settings_now().updates_off;
    let (rule, key, dir) = (feed(), public_key().unwrap_or_default(), updates_dir());
    let installer = LinuxInstaller;
    let source = HttpFeed(rule.url.clone());
    let env = Env { feed: &source, rule: &rule, files: &HttpDownloader, installer: &installer, platform: Platform::Linux, public_key: key, dir: &dir };
    let mut on_change = |state: &State| publish(state);

    // A press, or a press that waited for a recording to end.
    let wants = INSTALL.swap(false, Ordering::SeqCst);
    let waiting = matches!(updater.state(), State::Waiting { .. });
    let file = if wants || waiting {
        let activity = activity();
        if wants { updater.request_install(&activity, &mut on_change) } else { updater.poll_waiting(&activity, &mut on_change) }
    } else {
        None
    };
    if let Some(file) = file {
        let outcome = installer.install(&file);
        if updater.install_done(now, outcome, &mut on_change) {
            RESTART.store(true, Ordering::SeqCst);
            crate::signal::ring();
        }
    } else {
        updater.turn(now, RELEASE_VERSION, enabled, FORCE.swap(false, Ordering::SeqCst), &env, &mut on_change);
    }
    // A reset that arrived during the turn drops what the turn found.
    if RESET.load(Ordering::SeqCst) {
        updater = Updater::default();
        publish(updater.state());
    }
    *lock(&UPDATER) = Some(updater);
}

pub fn view() -> View {
    let state = lock(&SHOWN).clone();
    View::SelfUpdate { version: RELEASE_VERSION.unwrap_or("dev").to_string(), line: state.line(), button: state.button(), page: state.page().map(str::to_string) }
}

/// Turning the check off clears the row at once. A download that is ready stays on disk and is picked up when it is turned on again.
pub fn apply(settings: &DesktopSettings) {
    if settings.updates_off {
        RESET.store(true, Ordering::SeqCst);
        publish(&State::Idle);
    }
}

pub fn check_now() {
    FORCE.store(true, Ordering::SeqCst);
}

pub fn install_now() {
    INSTALL.store(true, Ordering::SeqCst);
}

/// Called on every turn of the main loop: tells the updater what is running, and restarts the app once an install is done.
pub fn tick(cx: &mut App, state: &gpui::Entity<crate::state::AppState>, windows: &std::rc::Rc<std::cell::RefCell<crate::windows::Windows>>) {
    let (agent_turn, local) = {
        let s = state.read(cx);
        (s.chat().running(), s.setup.as_ref().filter(|setup| setup.same_computer()).map(|setup| setup.client.clone()))
    };
    *lock(&LOCAL_CLIENT) = local;
    let handle = windows.borrow().main;
    let voice_recording = handle.and_then(|h| h.update(cx, |view, _, cx| view.voice_busy(cx)).ok()).unwrap_or(false);
    *lock(&ACTIVITY) = Activity { agent_turn, voice_recording, meeting_recording: crate::meeting_panel::recording() };
    if RESTART.swap(false, Ordering::SeqCst) {
        restart(cx);
    }
}

/// After the install: the local server stops cleanly, the new `/usr/bin/ironpet` starts once this process is gone, and the app quits.
fn restart(cx: &mut App) {
    crate::server_boot::stop_local_server();
    match spawn_new_app(std::process::id()) {
        Ok(()) => {}
        Err(e) => eprintln!("ironpet: cannot start the new version: {e}"),
    }
    cx.quit();
}

/// The shell waits for `pid` to end (at most ten seconds), then runs the new program. The child has a process group of its own, so it
/// outlives this process, and it does not inherit the script of a test run.
fn spawn_new_app(pid: u32) -> std::io::Result<()> {
    use std::os::unix::process::CommandExt;
    let script = format!(
        "n=0; while kill -0 {pid} 2>/dev/null && [ $n -lt 50 ]; do sleep 0.2; n=$((n+1)); done; exec {}",
        ironpet_shell_core::updates::self_update::LINUX_EXE
    );
    std::process::Command::new("/bin/sh")
        .args(["-c", &script])
        .env_remove("IRONPET_E2E_SCRIPT")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .process_group(0)
        .spawn()
        .map(|_| ())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_dev_build_never_updates() {
        // A test build has no release version.
        assert!(RELEASE_VERSION.is_none());
        assert!(!runs());
        assert!(off_reason().unwrap().contains("no release version"));
    }
}
