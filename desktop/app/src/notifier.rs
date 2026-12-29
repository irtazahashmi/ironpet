//! Shows a `NotificationRequest` with the operating system's notifications. What a notification says is decided in shell-core.

use std::sync::Arc;

use ironpet_shell_core::device_tools::notify::Notify;
use ironpet_shell_core::notify::{Click, NotificationRequest};

use crate::signal::Tx;

/// Shows a notification. A click on it sends the window to open into the channel the notifier was built with, where the app's
/// loop opens the window. Callable from any thread.
pub type Notifier = Arc<dyn Fn(NotificationRequest) + Send + Sync>;

/// The notifier of bubbles and approvals, behind the "Show system notifications" switch. The flag is read when each announcement
/// arrives, so a change applies without a restart. With the switch off nothing reaches `inner`: what waits still shows in the banner,
/// the Notifications page and the count. The update notices and the `notify` tool do not go through this.
pub fn gated(inner: Notifier, off: Arc<std::sync::atomic::AtomicBool>) -> Notifier {
    Arc::new(move |request: NotificationRequest| {
        if !off.load(std::sync::atomic::Ordering::Relaxed) {
            inner(request);
        }
    })
}

#[cfg(windows)]
pub fn system_notifier(clicks: Tx<Click>) -> Notifier {
    use tauri_winrt_notification::Toast;
    Arc::new(move |request: NotificationRequest| {
        let tx = clicks.clone();
        // The app has no installed shortcut yet, so it has no AppUserModelID of its own. The toast names PowerShell as its origin
        // until the installer registers one (phase 4).
        let mut toast = Toast::new(Toast::POWERSHELL_APP_ID).title(&request.title);
        if !request.body.is_empty() {
            toast = toast.text1(&request.body);
        }
        // Each button reports its index, and `click_for` turns it into the press. A click on the toast itself reports none.
        for (index, button) in request.buttons.iter().enumerate() {
            toast = toast.add_button(&button.label, &NotificationRequest::button_argument(index));
        }
        let shown = toast
            .on_activated(move |argument| {
                let _ = tx.send(request.click_for(argument.as_deref()));
                Ok(())
            })
            .show();
        if let Err(e) = shown {
            eprintln!("ironpet: cannot show the notification: {e}");
        }
    })
}

/// The bundle id that macOS shows a notification under. Only a run inside the app bundle has an identity of its own: a plain binary
/// keeps the library's default, which the system attributes to the terminal that started it.
#[cfg(target_os = "macos")]
fn mac_application_id(in_bundle: bool) -> Option<&'static str> {
    in_bundle.then_some(ironpet_shell_core::login_item::MAC_LABEL)
}

/// Names the app as the sender of every notification, once, before the first one. A failure is logged and the notification still shows.
#[cfg(target_os = "macos")]
fn name_the_sender() {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        let in_bundle = std::env::current_exe().is_ok_and(|exe| ironpet_shell_core::login_item::in_app_bundle(&exe));
        if let Some(id) = mac_application_id(in_bundle) {
            if let Err(e) = notify_rust::set_application(id) {
                eprintln!("ironpet: cannot name the notification sender: {e}");
            }
        }
    });
}

/// The macOS notification centre. It shows the notification but does not report a click, so `clicks` is unused there.
#[cfg(target_os = "macos")]
pub fn system_notifier(_clicks: Tx<Click>) -> Notifier {
    Arc::new(|request: NotificationRequest| {
        name_the_sender();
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
pub fn system_notifier(_clicks: Tx<Click>) -> Notifier {
    Arc::new(|request: NotificationRequest| {
        eprintln!("ironpet: notification: {} {}", request.title, request.body);
    })
}

// MARK: The notification tool

/// How this computer shows a notification an agent asked for with the tool `notify`. The outcome says what the system did, so the
/// agent hears when the system would not show it.
///
/// - Windows: reads `ToastNotifier.Setting` for the toast's app id and refuses when it is not `Enabled`. A click opens the main chat.
/// - macOS: hands it to the notification centre, which does not say whether it showed it.
/// - Linux: sends it over the session D-Bus, and refuses with the D-Bus error when no notification service answers.
pub fn tool_notifier(clicks: Tx<Click>) -> Arc<dyn Notify> {
    let notifier: Arc<dyn Notify> = Arc::new(ToolNotifier { clicks });
    #[cfg(feature = "e2e-hooks")]
    let notifier: Arc<dyn Notify> = Arc::new(Recording(notifier));
    notifier
}

/// Test-only (the `e2e-hooks` build): keeps what the app was asked to show in `notifications.jsonl` in `IRONPET_E2E_OUT`, so a run on
/// a computer with no one at the screen can prove what went to the system. Not in a normal build.
#[cfg(feature = "e2e-hooks")]
struct Recording(Arc<dyn Notify>);

#[cfg(feature = "e2e-hooks")]
impl Notify for Recording {
    fn show(&self, title: &str, body: &str) -> ironpet_shell_core::device_tools::notify::NotifyOutcome {
        use std::io::Write;
        if let Some(dir) = std::env::var_os("IRONPET_E2E_OUT") {
            let line = serde_json::json!({"title": title, "body": body}).to_string();
            if let Ok(mut file) = std::fs::OpenOptions::new().create(true).append(true).open(std::path::Path::new(&dir).join("notifications.jsonl")) {
                let _ = writeln!(file, "{line}");
            }
        }
        self.0.show(title, body)
    }
}

struct ToolNotifier {
    #[cfg_attr(not(windows), allow(dead_code))]
    clicks: Tx<Click>,
}

#[cfg(windows)]
impl ToolNotifier {
    /// Windows' answer for the toast's app id.
    fn setting() -> Result<Option<ironpet_shell_core::device_tools::notify::NotificationSetting>, String> {
        use ironpet_shell_core::device_tools::notify::NotificationSetting;
        use windows::core::HSTRING;
        use windows::UI::Notifications::ToastNotificationManager;
        let notifier = ToastNotificationManager::CreateToastNotifierWithId(&HSTRING::from(tauri_winrt_notification::Toast::POWERSHELL_APP_ID))
            .map_err(|e| e.to_string())?;
        let setting = notifier.Setting().map_err(|e| e.to_string())?;
        Ok(NotificationSetting::from_value(setting.0))
    }
}

#[cfg(windows)]
impl Notify for ToolNotifier {
    fn show(&self, title: &str, body: &str) -> ironpet_shell_core::device_tools::notify::NotifyOutcome {
        use ironpet_shell_core::device_tools::notify::{windows_setting_outcome, NotifyOutcome};
        use ironpet_shell_core::device_tools::text::clean_to;
        use tauri_winrt_notification::Toast;
        match Self::setting() {
            Ok(setting) => {
                if let Some(refusal) = windows_setting_outcome(setting) {
                    return refusal;
                }
            }
            Err(error) => return NotifyOutcome::Refused(format!("Nothing was shown: Windows would not say whether notifications are on: {}", clean_to(&error, 200))),
        }
        // The body ends with the From line, which is the second text line of the toast. The text before it is the first.
        let (text, from) = body.rsplit_once("\n\n").unwrap_or(("", body));
        let click = Click { target: ironpet_shell_core::notify::Target::Chat, notification: None, agent: None, press: None };
        let tx = self.clicks.clone();
        let mut toast = Toast::new(Toast::POWERSHELL_APP_ID).title(title);
        toast = if text.is_empty() { toast.text1(from) } else { toast.text1(text).text2(from) };
        let shown = toast
            .on_activated(move |_| {
                let _ = tx.send(click.clone());
                Ok(())
            })
            .show();
        match shown {
            Ok(()) => NotifyOutcome::Shown,
            Err(e) => NotifyOutcome::Refused(format!("Nothing was shown: {}", clean_to(&e.to_string(), 200))),
        }
    }
}

#[cfg(target_os = "macos")]
impl Notify for ToolNotifier {
    /// The call is bounded by `NotifyGroup`, which answers an error when this does not return (a session with no one at the screen).
    fn show(&self, title: &str, body: &str) -> ironpet_shell_core::device_tools::notify::NotifyOutcome {
        use ironpet_shell_core::device_tools::notify::{macos_handed, NotifyOutcome};
        name_the_sender();
        match notify_rust::Notification::new().appname("ironpet").summary(title).body(body).show() {
            Ok(_) => macos_handed(),
            Err(e) => NotifyOutcome::Refused(format!("Nothing was shown: {}", ironpet_shell_core::device_tools::text::clean_to(&e.to_string(), 200))),
        }
    }
}

#[cfg(not(any(windows, target_os = "macos")))]
impl Notify for ToolNotifier {
    fn show(&self, title: &str, body: &str) -> ironpet_shell_core::device_tools::notify::NotifyOutcome {
        use ironpet_shell_core::device_tools::notify::dbus_outcome;
        // Many daemons render `<b>`, `<a href>` and `<img>` in the body, and an agent must not get a link or image that way. The
        // spec says a daemon that does not list "body-markup" shows the body as plain text, so escape only when markup may be read.
        let markup = notify_rust::get_capabilities().map(|caps| caps.iter().any(|c| c == "body-markup")).unwrap_or(true);
        let body = if markup { escape_markup(body) } else { body.to_string() };
        dbus_outcome(notify_rust::Notification::new().appname("ironpet").summary(title).body(&body).show().map(|_| ()).map_err(|e| e.to_string()))
    }
}

/// Escapes the three characters that start markup in a notification body.
#[cfg(not(any(windows, target_os = "macos")))]
fn escape_markup(text: &str) -> String {
    text.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;")
}

#[cfg(test)]
mod gate_tests {
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    use super::*;

    fn request() -> NotificationRequest {
        NotificationRequest {
            title: "t".into(),
            body: "b".into(),
            target: ironpet_shell_core::notify::Target::Chat,
            notification: None,
            agent: None,
            buttons: Vec::new(),
        }
    }

    #[test]
    fn the_gate_passes_a_notification_on_and_holds_it_back_off_and_reads_the_flag_each_time() {
        let shown = Arc::new(AtomicUsize::new(0));
        let counter = shown.clone();
        let inner: Notifier = Arc::new(move |_| {
            counter.fetch_add(1, Ordering::Relaxed);
        });
        let off = Arc::new(AtomicBool::new(false));
        let gate = gated(inner, off.clone());
        gate(request());
        assert_eq!(shown.load(Ordering::Relaxed), 1, "on: the inner notifier is called once");
        off.store(true, Ordering::Relaxed);
        gate(request());
        assert_eq!(shown.load(Ordering::Relaxed), 1, "off: the inner notifier is not called");
        off.store(false, Ordering::Relaxed);
        gate(request());
        assert_eq!(shown.load(Ordering::Relaxed), 2, "turned on again without a restart");
    }
}

#[cfg(all(test, not(any(windows, target_os = "macos"))))]
mod linux_tests {
    #[test]
    fn markup_in_a_body_is_escaped() {
        assert_eq!(super::escape_markup("<a href=\"x\">a & b</a>"), "&lt;a href=\"x\"&gt;a &amp; b&lt;/a&gt;");
    }
}

#[cfg(all(test, windows))]
mod tests {
    use super::*;

    /// The one call that only a Windows computer can answer: `ToastNotifier.Setting` for the toast's app id. The computer's own
    /// notification settings decide the answer, and a session with no registered app id (a service account over ssh) answers an error,
    /// so the test accepts both. A value must map as `windows_setting_outcome` says. An error must make `show` refuse, with the
    /// message, and show nothing.
    #[test]
    fn the_setting_of_the_toast_app_id_is_read_and_maps_to_a_show_or_a_refusal() {
        use ironpet_shell_core::device_tools::notify::{windows_setting_outcome, NotificationSetting, NotifyOutcome};
        match ToolNotifier::setting() {
            Ok(setting) => {
                println!("ToastNotifier.Setting for PowerShell: {setting:?}");
                let setting = setting.expect("the value is one that ironpet knows");
                assert_eq!(windows_setting_outcome(Some(setting)).is_none(), setting == NotificationSetting::Enabled);
            }
            Err(error) => {
                println!("ToastNotifier.Setting could not be read: {error}");
                let (tx, _rx) = crate::signal::wake_channel();
                let outcome = tool_notifier(tx).show("ironpet test", "nothing should show");
                assert!(matches!(&outcome, NotifyOutcome::Refused(text) if text.contains("would not say whether notifications are on") && text.contains(&error)), "{outcome:?}");
            }
        }
    }
}

#[cfg(all(test, target_os = "macos"))]
mod mac_tests {
    use super::*;

    #[test]
    fn a_bundle_sets_the_application_id_and_a_plain_binary_does_not() {
        assert_eq!(mac_application_id(true), Some("ai.ironpet.desktop"));
        assert_eq!(mac_application_id(false), None);
    }

    /// Needs a graphical login session: hands a real notification to the notification centre and checks the answer is the one the
    /// agent gets on a Mac. Run by hand with `--ignored`.
    #[test]
    #[ignore = "needs a graphical session and shows a notification"]
    fn the_notification_centre_takes_a_notification_in_a_graphical_session() {
        use ironpet_shell_core::device_tools::notify::{macos_handed, NotifyOutcome};
        let (tx, _rx) = crate::signal::wake_channel();
        let started = std::time::Instant::now();
        let outcome = tool_notifier(tx).show("ironpet test", "Shown by the notifier test.\n\nFrom an agent on Test Server (pin 00000000).");
        println!("outcome {outcome:?} after {:?}", started.elapsed());
        assert!(matches!(outcome, NotifyOutcome::Handed(_)) && outcome == macos_handed(), "{outcome:?}");
        assert!(started.elapsed() < ironpet_shell_core::device_tools::notify::SHOW_TIMEOUT);
    }
}
