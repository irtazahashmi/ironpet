//! Windows and Linux when the app cannot update itself: a daily look at the latest release. It downloads and installs nothing.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use ironpet_shell_core::desktop_settings::DesktopSettings;
use ironpet_shell_core::notify::{NotificationRequest, Target};
use ironpet_shell_core::updates::{notice_text, GithubReleases, Notices, Turn, RELEASE_VERSION};

use super::{settings_now, View};
use crate::notifier::Notifier;

static NOTICES: Mutex<Option<Notices>> = Mutex::new(None);
/// Set when the person turns the setting off. A check that was already running drops its answer instead of showing it.
static RESET: AtomicBool = AtomicBool::new(false);

fn notices<T>(f: impl FnOnce(&mut Notices) -> T) -> T {
    let mut guard = NOTICES.lock().unwrap_or_else(|e| e.into_inner());
    f(guard.get_or_insert_with(Notices::default))
}

/// Starts the daily check on a thread of its own. It looks at the setting on every turn, so turning it off takes effect at once.
pub fn start(notifier: Notifier) {
    if RELEASE_VERSION.is_none() {
        return;
    }
    let spawned = std::thread::Builder::new().name("ironpet-update-notice".into()).spawn(move || loop {
        let now = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
        let enabled = !settings_now().updates_off;
        // The request waits for the answer outside the lock, so the Settings screen never waits for the network.
        RESET.store(false, Ordering::SeqCst);
        let mut copy = notices(|n| n.clone());
        let mut turn = copy.turn(now, RELEASE_VERSION, enabled, &GithubReleases);
        // The flag is read under the same lock that stores the copy, so a reset cannot slip in between.
        let reset = notices(|shared| {
            let reset = RESET.swap(false, Ordering::SeqCst);
            *shared = if reset { Notices::default() } else { copy };
            reset
        });
        if reset {
            turn = Turn::Idle;
        }
        if let Turn::Announce(release) = turn {
            let (title, body) = notice_text(&release);
            notifier(NotificationRequest { title, body, target: Target::Chat, notification: None, agent: None, buttons: Vec::new() });
        }
        std::thread::sleep(Duration::from_secs(60));
    });
    if let Err(e) = spawned {
        eprintln!("ironpet: cannot start the update check: {e}");
    }
}

pub fn view() -> View {
    View::Notice { version: RELEASE_VERSION.map(str::to_string), available: notices(|n| n.available().cloned()), reason: None }
}

/// The setting is read again on the next turn of the thread. A newer release found earlier stays shown until the check says otherwise,
/// except with the setting off: the row goes away at once.
pub fn apply(settings: &DesktopSettings) {
    if settings.updates_off {
        notices(|n| {
            RESET.store(true, Ordering::SeqCst);
            *n = Notices::default();
        });
    }
}

#[allow(dead_code)]
pub fn check_now() {}
