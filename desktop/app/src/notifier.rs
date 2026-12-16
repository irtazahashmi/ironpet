//! Shows a `NotificationRequest` with the operating system's notifications. What a notification says is decided in shell-core.

use std::sync::mpsc::Sender;
use std::sync::Arc;

use ironpet_shell_core::notify::{Click, NotificationRequest};

/// Shows a notification. A click on it sends the window to open into the channel the notifier was built with, where the app's
/// loop opens the window. Callable from any thread.
pub type Notifier = Arc<dyn Fn(NotificationRequest) + Send + Sync>;

#[cfg(windows)]
pub fn system_notifier(clicks: Sender<Click>) -> Notifier {
    use tauri_winrt_notification::Toast;
    Arc::new(move |request: NotificationRequest| {
        let click = (request.target, request.notification.clone());
        let tx = clicks.clone();
        // The app has no installed shortcut yet, so it has no AppUserModelID of its own. The toast names PowerShell as its origin
        // until the installer registers one (phase 4).
        let mut toast = Toast::new(Toast::POWERSHELL_APP_ID).title(&request.title);
        if !request.body.is_empty() {
            toast = toast.text1(&request.body);
        }
        let shown = toast
            .on_activated(move |_| {
                let _ = tx.send(click.clone());
                Ok(())
            })
            .show();
        if let Err(e) = shown {
            eprintln!("ironpet: cannot show the notification: {e}");
        }
    })
}

/// The macOS notification centre. It shows the notification but does not report a click, so `clicks` is unused there.
#[cfg(target_os = "macos")]
pub fn system_notifier(_clicks: Sender<Click>) -> Notifier {
    Arc::new(|request: NotificationRequest| {
        let shown = notify_rust::Notification::new()
            .appname("ironpet")
            .summary(&request.title)
            .body(&request.body)
            .show();
        if let Err(e) = shown {
            eprintln!("ironpet: cannot show the notification: {e}");
        }
    })
}

/// A platform with no toast API wired in: the notification goes to the log.
#[cfg(not(any(windows, target_os = "macos")))]
pub fn system_notifier(_clicks: Sender<Click>) -> Notifier {
    Arc::new(|request: NotificationRequest| {
        eprintln!("ironpet: notification: {} {}", request.title, request.body);
    })
}
