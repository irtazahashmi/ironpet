//! Linux and Windows: finds a newer signed release, downloads it in the background and installs it when the person presses "Restart to
//! update". What is decided is in `ironpet_shell_core::updates::self_update` and, for Windows, `windows_install`, with their tests. This
//! file runs the thread, reads the activity that holds a restart back, and restarts the app after the install.

use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use gpui::App;
use ironpet_shell_core::client::Client;
use ironpet_shell_core::desktop_settings::{DesktopSettings, SettingsStore};
use ironpet_shell_core::updates::self_update::{
    public_key, Activity, Env, Feed, HttpDownloader, HttpFeed, Installer, LinuxInstaller, Outcome, Pick, Platform, State, Updater,
};
#[cfg(windows)]
use ironpet_shell_core::updates::windows_install::WindowsInstaller;
use ironpet_shell_core::updates::RELEASE_VERSION;

use super::{settings_now, View};

#[cfg(windows)]
fn platform_installer() -> impl Installer {
    WindowsInstaller
}
#[cfg(not(windows))]
fn platform_installer() -> impl Installer {
    LinuxInstaller
}
#[cfg(windows)]
const PLATFORM: Platform = Platform::Windows;
#[cfg(not(windows))]
const PLATFORM: Platform = Platform::Linux;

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
/// What the start of the app found about an update that was cut off, for Settings. Taken once by the updater thread.
static START_NOTE: Mutex<Option<String>> = Mutex::new(None);

/// Called by `main` before the server starts, with the text of an update that was undone at this start.
#[cfg(windows)]
pub fn set_start_note(text: String) {
    *lock(&START_NOTE) = Some(text);
}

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
            platform_installer().available().err()
        })
        .clone()
}

/// Whether the updater runs: a release version, a public key, and an install that can be updated.
pub fn runs() -> bool {
    cfg!(any(target_os = "linux", windows)) && off_reason().is_none()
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
    let installer = platform_installer();
    let source = HttpFeed(rule.url.clone());
    let env = Env { feed: &source, rule: &rule, files: &HttpDownloader, installer: &installer, platform: PLATFORM, public_key: key, dir: &dir };
    let mut on_change = |state: &State| publish(state);
    if let Some(note) = lock(&START_NOTE).take() {
        updater.show_failure(note, &mut on_change);
    }

    // A press, or a press that waited for a recording to end.
    let wants = INSTALL.swap(false, Ordering::SeqCst);
    if wants {
        eprintln!("ironpet: Restart to update was pressed, the updater is {}", updater.state().line());
    }
    let waiting = matches!(updater.state(), State::Waiting { .. });
    let file = if wants || waiting {
        let activity = activity();
        if wants { updater.request_install(&activity, &mut on_change) } else { updater.poll_waiting(&activity, &mut on_change) }
    } else {
        None
    };
    if let Some(file) = file {
        eprintln!("ironpet: installing the update {}", file.path.display());
        let outcome = installer.install(&file);
        eprintln!("ironpet: the update was unpacked: {outcome:?}");
        match replace_files(outcome, &file) {
            Ok(outcome) => {
                if updater.install_done(now, outcome, &mut on_change) {
                    RESTART.store(true, Ordering::SeqCst);
                    crate::signal::ring();
                }
            }
            Err(why) => {
                eprintln!("ironpet: the update was undone: {why}");
                updater.install_undone(format!("The update was not installed and the old version is as it was. {why}"), &mut on_change)
            }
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

/// The server process of this computer, as `server.pid` in the app's config folder names it.
#[cfg(windows)]
struct ServerProcess;

#[cfg(windows)]
impl ironpet_shell_core::updates::windows_install::HostProc for ServerProcess {
    fn pid(&self) -> Option<u32> {
        use ironpet_shell_core::bundled_server::{ServerFile, SERVER_FILE};
        let folder = ironpet_shell_core::pairing::PairingStore::default_path()?.parent()?.to_path_buf();
        ServerFile::parse(&std::fs::read_to_string(folder.join(SERVER_FILE)).ok()?).map(|file| file.pid)
    }
    fn running(&self, pid: u32) -> bool {
        ironpet_shell_core::bundled_server::process_is(pid, "IronPetHost")
    }
    fn terminate(&self, pid: u32) {
        ironpet_shell_core::bundled_server::terminate(pid);
    }
    fn sleep(&self, how_long: Duration) {
        std::thread::sleep(how_long);
    }
}

/// Windows, after the files are unpacked: the local server stops cleanly, the files are swapped and the new `ironpet.exe` starts. On an
/// error the swap is undone and the server runs again, so the old app keeps working. Linux has nothing to do here: its package tool
/// replaced the files already.
#[cfg(windows)]
fn replace_files(outcome: Outcome, file: &Pick) -> Result<Outcome, String> {
    use ironpet_shell_core::updates::windows_install::{rollback, stop_host, swap, wait_until_free, StdFs, JOURNAL_FILE, OLD_DIR, STAGE_DIR};
    if outcome != Outcome::Installed {
        return Ok(outcome);
    }
    let install = WindowsInstaller::install_dir()?;
    // The supervisor is turned off first, so it does not start the server again while the files change.
    crate::server_boot::stop_local_server();
    let fs = StdFs::default();
    let undo = |why: String| {
        // A journal that is still there means an undo failed: `.update-old` holds the only copy of some old files, and the next start
        // retries from it.
        if !install.join(JOURNAL_FILE).exists() {
            let _ = std::fs::remove_dir_all(install.join(STAGE_DIR));
            let _ = std::fs::remove_dir_all(install.join(OLD_DIR));
        }
        crate::server_boot::resume_local_server();
        Err(why)
    };
    // The quit request does not always end the process on a loaded computer. The one `server.pid` names is ended after 15 seconds.
    eprintln!("ironpet: the local server was asked to quit: {:?}", stop_host(&ServerProcess, Duration::from_secs(15)));
    if let Err(why) = wait_until_free(&install, Duration::from_secs(60)).and_then(|()| swap(&fs, &install, Some(&file.path))) {
        return undo(why);
    }
    eprintln!("ironpet: the files were swapped, starting the new version");
    match spawn_new_app(&install) {
        Ok(()) => Ok(outcome),
        Err(e) => match rollback(&fs, &install, &format!("The new version could not start ({e}).")) {
            Ok(()) => undo(format!("The new version could not start: {e}.")),
            Err(left) => undo(format!("The new version could not start: {e}. {left}")),
        },
    }
}

#[cfg(not(windows))]
fn replace_files(outcome: Outcome, _: &Pick) -> Result<Outcome, String> {
    Ok(outcome)
}

/// Linux: after the install the local server stops cleanly, the new `/usr/bin/ironpet` starts once this process is gone, and the app
/// quits. Windows has started the new app already, which waits for this process to end.
fn restart(cx: &mut App) {
    #[cfg(not(windows))]
    {
        crate::server_boot::stop_local_server();
        if let Err(e) = spawn_new_app(std::process::id()) {
            eprintln!("ironpet: cannot start the new version: {e}");
        }
    }
    cx.quit();
}

/// A build with the `e2e-hooks` feature runs a script named by an environment variable. The new app must not inherit it. A normal build
/// has no script driver, so the name stays out of its binary (the packaging scripts grep for it).
#[cfg(all(any(unix, windows), feature = "e2e-hooks"))]
fn without_test_script(command: &mut std::process::Command) {
    command.env_remove("IRONPET_E2E_SCRIPT");
}

#[cfg(all(any(unix, windows), not(feature = "e2e-hooks")))]
fn without_test_script(_command: &mut std::process::Command) {}

/// The shell waits for `pid` to end (at most ten seconds), then runs the new program. The child has a process group of its own, so it
/// outlives this process, and it does not inherit the script of a test run.
#[cfg(unix)]
fn spawn_new_app(pid: u32) -> std::io::Result<()> {
    use std::os::unix::process::CommandExt;
    let script = format!(
        "n=0; while kill -0 {pid} 2>/dev/null && [ $n -lt 50 ]; do sleep 0.2; n=$((n+1)); done; exec {}",
        ironpet_shell_core::updates::self_update::LINUX_EXE
    );
    let mut command = std::process::Command::new("/bin/sh");
    command.args(["-c", &script]);
    without_test_script(&mut command);
    command
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .process_group(0)
        .spawn()
        .map(|_| ())
}

/// Starts the new `ironpet.exe` of `install`, detached from this process. `--after-update <pid>` makes it wait until this process has
/// ended before it cleans up `.update-old`, which still holds this process's program file.
#[cfg(windows)]
fn spawn_new_app(install: &std::path::Path) -> std::io::Result<()> {
    use std::os::windows::process::CommandExt;
    const CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;
    const DETACHED_PROCESS: u32 = 0x0000_0008;
    let mut command = std::process::Command::new(install.join(ironpet_shell_core::updates::windows_install::APP_EXE));
    command.arg(AFTER_UPDATE_ARG).arg(std::process::id().to_string()).current_dir(install);
    without_test_script(&mut command);
    command
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .creation_flags(CREATE_NEW_PROCESS_GROUP | DETACHED_PROCESS)
        .spawn()
        .map(|_| ())
}

/// The argument of the app that an update started.
#[cfg(windows)]
pub const AFTER_UPDATE_ARG: &str = "--after-update";

/// Windows, at the start of the app and before its server boots: waits for the app that started this one, then finishes or undoes an
/// update that was cut off, and deletes `.update-old` and the unpacked update. Only the release zip's layout does this.
#[cfg(windows)]
pub fn recover_at_start() {
    use ironpet_shell_core::updates::windows_install::{recover_or_clean, Recovery, StdFs, JOURNAL_FILE};
    if let Some(pid) = std::env::args().skip_while(|a| a != AFTER_UPDATE_ARG).nth(1).and_then(|p| p.parse::<u32>().ok()) {
        wait_for_process(pid, Duration::from_secs(20));
    }
    let Ok(install) = WindowsInstaller::install_dir() else { return };
    // A swap that was cut off can leave the layout incomplete (a file is in `.update-old`), so a journal is recovered without the check.
    if !install.join(JOURNAL_FILE).exists() && platform_installer().available().is_err() {
        return;
    }
    if let Recovery::Undone(text) = recover_or_clean(&StdFs::default(), &install) {
        eprintln!("ironpet: {text}");
        set_start_note(text);
    }
}

#[cfg(windows)]
fn wait_for_process(pid: u32, timeout: Duration) {
    use windows_sys::Win32::Foundation::CloseHandle;
    use windows_sys::Win32::System::Threading::{OpenProcess, WaitForSingleObject, PROCESS_SYNCHRONIZE};
    // SAFETY: a handle opened for waiting, closed before the function returns. A pid that is gone gives a null handle.
    unsafe {
        let handle = OpenProcess(PROCESS_SYNCHRONIZE, 0, pid);
        if !handle.is_null() {
            WaitForSingleObject(handle, timeout.as_millis() as u32);
            CloseHandle(handle);
        }
    }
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
