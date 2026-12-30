//! The reply draft shortcut on Windows. The press reads the focused message box and the window around it with UI Automation, has the
//! server write the reply, and types it into the box without sending it. `ironpet_shell_core::reply_compose` holds the order of the steps and
//! every rule; this file starts it on a thread, watches the cancel key, and shows what it reports on the overlay (`reply_overlay`).

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use ironpet_shell_core::client::Client;
use ironpet_shell_core::reply_compose::{Display, Flow, Press, Runner};
use ironpet_shell_core::reply_draft::{Rect, Status};
use ironpet_shell_core::screen_history::privacy::Privacy;

use crate::desktop_control::windows::WindowsReplyTarget;

/// How long a line stays up when nothing was written.
const LINE_SECONDS: u64 = 6;

fn runner() -> &'static Runner {
    static RUNNER: OnceLock<Runner> = OnceLock::new();
    RUNNER.get_or_init(Runner::default)
}

/// The overlay. A line takes itself down after a few seconds, unless a newer press showed something else.
struct Overlay;

impl Display for Overlay {
    fn working(&self, anchor: Option<Rect>) {
        crate::reply_overlay::show(Some(Status { state: "working".into(), message: None, anchor, seq: 0 }));
    }

    fn message(&self, text: &str, anchor: Option<Rect>) {
        let mine = crate::reply_overlay::show(Some(Status { state: "message".into(), message: Some(text.to_string()), anchor, seq: 0 }));
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_secs(LINE_SECONDS));
            crate::reply_overlay::hide_if_latest(mine);
        });
    }

    fn clear(&self) {
        crate::reply_overlay::show(None);
    }
}

/// The shortcut went down. It starts a draft, or cancels the one that runs.
pub fn press(client: Arc<Client>) {
    match runner().press() {
        Press::Cancel(token) => {
            std::thread::spawn(move || token.cancel(&*client));
        }
        Press::Start(token) => {
            std::thread::spawn(move || {
                // The Never capture list lives on the server. A server that cannot say keeps the built-in lists, and the server checks again.
                let excluded = ironpet_shell_core::screen_history::server::read_settings(&client).map(|s| s.excluded_apps).unwrap_or_default();
                let privacy = Privacy::new(&excluded);
                // The key of the `listening.cancelReplyDraft` row, Esc unless the settings say otherwise. An Esc held when the shortcut went
                // down does not cancel the draft.
                let cancel_key = client
                    .settings()
                    .map(|s| ironpet_shell_core::watched_key::from_settings(&s, ironpet_shell_core::watched_key::REPLY_DRAFT_ID))
                    .unwrap_or_default();
                let done = Arc::new(AtomicBool::new(false));
                let watcher = {
                    let (token, client, done, key) = (token.clone(), client.clone(), done.clone(), cancel_key);
                    std::thread::spawn(move || {
                        let mut esc = ironpet_shell_core::spoken::KeyEdge::new(crate::global_esc::down(&key));
                        while !done.load(Ordering::SeqCst) {
                            std::thread::sleep(Duration::from_millis(50));
                            if esc.rose(crate::global_esc::down(&key)) {
                                token.cancel(&*client);
                            }
                        }
                    })
                };
                let target = WindowsReplyTarget;
                let finish = Flow { target: &target, host: &*client, display: &Overlay, privacy: &privacy, cancel: &token }.run();
                eprintln!("ironpet: reply draft: {finish:?}");
                done.store(true, Ordering::SeqCst);
                let _ = watcher.join();
                runner().finish(&token);
            });
        }
    }
}
