//! Shows a `NotificationRequest` with the operating system's notifications. What a notification says is decided in shell-core.

use std::sync::Arc;

use ironpet_shell_core::device_tools::notify::Notify;
use ironpet_shell_core::notify::{body_for_daemon, Click, NotificationRequest, Response, DEFAULT_ACTION};

use crate::signal::Tx;

/// Shows a notification. A click on it sends the window to open into the channel the notifier was built with, where the app's
/// loop opens the window. Callable from any thread.
pub type Notifier = Arc<dyn Fn(NotificationRequest) + Send + Sync>;

/// The notifier of bubbles and approvals, behind the "Show system notifications" switch. The flag is read when each announcement
/// arrives, so a change applies without a restart. With the switch off nothing reaches `inner`: what waits still shows in the card beside the pet,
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

/// The actions the Mac notification gets: the buttons of the request. The body click needs none on macOS.
#[cfg(target_os = "macos")]
fn mac_actions(request: &NotificationRequest) -> Vec<(String, String)> {
    request.actions()
}

/// The label of the one button the Mac draws for two or more actions. With two or more actions notify-rust shows a dropdown, and the
/// button of the dropdown itself makes the FIRST action. So the button is named after the first action, and then it names the press it
/// makes. One action needs no dropdown, and none needs no label.
#[cfg(target_os = "macos")]
fn mac_actions_label(actions: &[(String, String)]) -> Option<&str> {
    (actions.len() >= 2).then(|| actions[0].1.as_str())
}

/// What the Mac's notification centre reported, as a `Response`. A reply and a close make no click.
#[cfg(target_os = "macos")]
fn mac_response(response: &notify_rust::NotificationResponse) -> Option<Response> {
    use notify_rust::NotificationResponse as Mac;
    match response {
        Mac::Default => Some(Response::Default),
        Mac::Action(id) => Some(Response::Action(id.clone())),
        Mac::Closed(_) | Mac::Reply(_) => None,
    }
}

/// The macOS notification centre. Each notification waits for its response on a thread of its own, because `wait_for_response` blocks
/// until the person clicks or closes it. The main run loop that GPUI's NSApplication runs delivers the response to that thread.
/// NSUserNotification draws buttons only in the "Alerts" style.
#[cfg(target_os = "macos")]
pub fn system_notifier(clicks: Tx<Click>) -> Notifier {
    Arc::new(move |request: NotificationRequest| {
        name_the_sender();
        let clicks = clicks.clone();
        let spawned = std::thread::Builder::new().name("ironpet-notification".into()).spawn(move || {
            use notify_rust::NsNotificationExt;
            let actions = mac_actions(&request);
            let mut notification = notify_rust::Notification::new();
            notification.appname("ironpet").summary(&request.title).body(&request.body);
            for (id, label) in &actions {
                notification.action(id, label);
            }
            if let Some(label) = mac_actions_label(&actions) {
                notification.actions_label(label);
            }
            let answered = notification.show().and_then(|handle| {
                handle.wait_for_response(|response: &notify_rust::NotificationResponse| {
                    if let Some(click) = mac_response(response).and_then(|r| request.click_for_response(&r)) {
                        let _ = clicks.send(click);
                    }
                })
            });
            if let Err(e) = answered {
                eprintln!("ironpet: cannot show the notification: {e}");
            }
        });
        if let Err(e) = spawned {
            eprintln!("ironpet: cannot show the notification: {e}");
        }
    })
}

/// A platform with no notification API wired in: the notification goes to the log.
#[cfg(not(any(windows, target_os = "macos", target_os = "linux")))]
pub fn system_notifier(_clicks: Tx<Click>) -> Notifier {
    Arc::new(|request: NotificationRequest| {
        eprintln!("ironpet: notification: {} {}", request.title, request.body);
    })
}

// MARK: The notification service

/// A system's notification service, as `service_notifier` uses it. Linux talks D-Bus. The tests use a stub.
pub(crate) trait NotificationService: Send + Sync {
    /// What the service lists it can do ("actions", "body-markup", ...).
    fn capabilities(&self) -> Result<Vec<String>, String>;
    /// Hands the notification over and returns. `on_response` is called later, once, from a thread of the service's own, when the
    /// person clicks the notification or a button, or closes it.
    fn show(&self, title: &str, body: &str, actions: &[(String, String)], on_response: Box<dyn FnOnce(Response) + Send>) -> Result<(), String>;
}

/// A notifier on a notification service. It shows the buttons only when the service lists "actions" (an unknown list counts as none), and
/// then the request says where to answer instead. The body is escaped as the service needs. A click, or a press of a button, sends the
/// `Click` of the response into `clicks`. A notification that cannot be shown writes one line through `say` and the app goes on.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(crate) fn service_notifier(service: Arc<dyn NotificationService>, clicks: Tx<Click>, say: Arc<dyn Fn(String) + Send + Sync>) -> Notifier {
    Arc::new(move |request: NotificationRequest| {
        let capabilities = service.capabilities().ok();
        let has_actions = capabilities.as_ref().is_some_and(|caps| caps.iter().any(|c| c == "actions"));
        let request = if has_actions { request } else { request.without_buttons() };
        let body = body_for_daemon(&request.body, capabilities.as_deref());
        let mut actions = Vec::new();
        if has_actions {
            actions.push((DEFAULT_ACTION.to_string(), "Open".to_string()));
            actions.extend(request.actions());
        }
        let tx = clicks.clone();
        let on_response: Box<dyn FnOnce(Response) + Send> = {
            let request = request.clone();
            Box::new(move |response| {
                if let Some(click) = request.click_for_response(&response) {
                    let _ = tx.send(click);
                }
            })
        };
        if let Err(e) = service.show(&request.title, &body, &actions, on_response) {
            say(format!("ironpet: cannot show the notification: {e}"));
        }
    })
}

/// The session D-Bus notification service of a Linux desktop.
#[cfg(target_os = "linux")]
struct DbusService;

#[cfg(target_os = "linux")]
impl NotificationService for DbusService {
    fn capabilities(&self) -> Result<Vec<String>, String> {
        notify_rust::get_capabilities().map_err(|e| e.to_string())
    }

    fn show(&self, title: &str, body: &str, actions: &[(String, String)], on_response: Box<dyn FnOnce(Response) + Send>) -> Result<(), String> {
        let mut notification = notify_rust::Notification::new();
        notification.appname("ironpet").summary(title).body(body);
        for (id, label) in actions {
            notification.action(id, label);
        }
        let handle = notification.show().map_err(|e| e.to_string())?;
        // `wait_for_action` blocks until the person clicks or closes the notification, so it runs on a thread of its own, and the
        // thread lives until then.
        std::thread::Builder::new()
            .name("ironpet-notification".into())
            .spawn(move || {
                handle.wait_for_action(|id| {
                    on_response(match id {
                        "__closed" => Response::Closed,
                        DEFAULT_ACTION => Response::Default,
                        other => Response::Action(other.to_string()),
                    })
                })
            })
            .map(|_| ())
            .map_err(|e| format!("cannot wait for the answer: {e}"))
    }
}

/// The notifier of a Linux desktop: the session D-Bus notification service, with one log line for a notification it cannot show.
#[cfg(target_os = "linux")]
pub fn system_notifier(clicks: Tx<Click>) -> Notifier {
    service_notifier(Arc::new(DbusService), clicks, Arc::new(|line| eprintln!("{line}")))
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
        let capabilities = notify_rust::get_capabilities().ok();
        let body = ironpet_shell_core::notify::body_for_daemon(body, capabilities.as_deref());
        dbus_outcome(notify_rust::Notification::new().appname("ironpet").summary(title).body(&body).show().map(|_| ()).map_err(|e| e.to_string()))
    }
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

#[cfg(test)]
mod service_tests {
    use std::sync::Mutex;

    use ironpet_shell_core::models::{Automation, Bubble};
    use ironpet_shell_core::notify::{request_for_approval, request_for_bubble, Press, Target};

    use super::*;

    type Shown = (String, String, Vec<(String, String)>);

    /// A notification service that records what it is given and keeps each `on_response` for the test to call.
    struct StubService {
        capabilities: Result<Vec<String>, String>,
        fail_show: bool,
        shown: Mutex<Vec<Shown>>,
        responders: Mutex<Vec<Box<dyn FnOnce(Response) + Send>>>,
    }

    impl StubService {
        fn with(capabilities: &[&str]) -> Arc<StubService> {
            Arc::new(StubService {
                capabilities: Ok(capabilities.iter().map(|c| c.to_string()).collect()),
                fail_show: false,
                shown: Mutex::new(Vec::new()),
                responders: Mutex::new(Vec::new()),
            })
        }

        fn broken() -> Arc<StubService> {
            Arc::new(StubService {
                capabilities: Err("no service".into()),
                fail_show: true,
                shown: Mutex::new(Vec::new()),
                responders: Mutex::new(Vec::new()),
            })
        }

        fn answer(&self, response: Response) {
            let responder = self.responders.lock().unwrap().remove(0);
            responder(response);
        }
    }

    impl NotificationService for StubService {
        fn capabilities(&self) -> Result<Vec<String>, String> {
            self.capabilities.clone()
        }

        fn show(&self, title: &str, body: &str, actions: &[(String, String)], on_response: Box<dyn FnOnce(Response) + Send>) -> Result<(), String> {
            if self.fail_show {
                return Err("no service".into());
            }
            self.shown.lock().unwrap().push((title.into(), body.into(), actions.to_vec()));
            self.responders.lock().unwrap().push(on_response);
            Ok(())
        }
    }

    fn lines() -> (Arc<Mutex<Vec<String>>>, Arc<dyn Fn(String) + Send + Sync>) {
        let kept = Arc::new(Mutex::new(Vec::new()));
        let sink = kept.clone();
        (kept, Arc::new(move |line| sink.lock().unwrap().push(line)))
    }

    fn approval() -> NotificationRequest {
        let automation: Automation = serde_json::from_value(serde_json::json!({"id": "a5", "name": "Nightly tidy"})).unwrap();
        request_for_approval(&automation, true)
    }

    fn plain_request(body: &str) -> NotificationRequest {
        NotificationRequest { title: "Hello".into(), body: body.into(), target: Target::Chat, notification: None, agent: None, buttons: Vec::new() }
    }

    #[test]
    fn a_click_on_the_body_opens_the_automations_window() {
        let stub = StubService::with(&["actions", "body-markup"]);
        let (tx, rx) = crate::signal::wake_channel();
        let (_, say) = lines();
        service_notifier(stub.clone(), tx, say)(approval());
        stub.answer(Response::Default);
        let click = rx.try_recv().expect("a click");
        assert_eq!((click.target, click.press), (Target::Automations, None));
        assert!(rx.try_recv().is_err());
    }

    #[test]
    fn a_pressed_button_sends_the_press_of_the_windows_toast() {
        let stub = StubService::with(&["actions"]);
        let (tx, rx) = crate::signal::wake_channel();
        let (_, say) = lines();
        service_notifier(stub.clone(), tx, say)(approval());
        let shown = stub.shown.lock().unwrap().clone();
        assert_eq!(
            shown[0].2,
            [("default".to_string(), "Open".to_string()), ("button:0".to_string(), "Approve".to_string()), ("button:1".to_string(), "Reject".to_string())]
        );
        stub.answer(Response::Action("button:1".into()));
        assert_eq!(rx.try_recv().unwrap().press, Some(Press::Reject("a5".into())));
    }

    #[test]
    fn the_default_action_and_a_close_make_the_right_click() {
        let stub = StubService::with(&["actions"]);
        let (tx, rx) = crate::signal::wake_channel();
        let (_, say) = lines();
        let notify = service_notifier(stub.clone(), tx, say);
        notify(approval());
        stub.answer(Response::Action("default".into()));
        assert_eq!(rx.try_recv().unwrap().press, None);
        notify(approval());
        stub.answer(Response::Closed);
        assert!(rx.try_recv().is_err(), "a close is no click");
    }

    #[test]
    fn a_service_without_actions_shows_no_buttons_and_says_where_to_answer() {
        let stub = StubService::with(&["body"]);
        let (tx, _rx) = crate::signal::wake_channel();
        let (_, say) = lines();
        service_notifier(stub.clone(), tx, say)(approval());
        let shown = stub.shown.lock().unwrap().clone();
        assert!(shown[0].2.is_empty(), "{:?}", shown[0].2);
        assert!(shown[0].1.ends_with("\nAnswer in IronPet"), "{}", shown[0].1);
        // A request with no buttons gets no hint.
        service_notifier(stub.clone(), crate::signal::wake_channel().0, lines().1)(plain_request("Hi"));
        assert_eq!(stub.shown.lock().unwrap()[1].1, "Hi");
    }

    #[test]
    fn a_bubble_with_actions_shows_the_buttons_when_the_service_lists_actions() {
        let stub = StubService::with(&["actions"]);
        let bubble: Bubble = serde_json::from_value(serde_json::json!({
            "id": "b1", "title": "Ask", "actions": [{"id": "x1", "title": "Allow"}]
        }))
        .unwrap();
        service_notifier(stub.clone(), crate::signal::wake_channel().0, lines().1)(request_for_bubble(&bubble));
        let shown = stub.shown.lock().unwrap().clone();
        assert_eq!(shown[0].2.len(), 2);
        assert!(!shown[0].1.contains("Answer in IronPet"));
    }

    #[test]
    fn no_service_writes_one_line_per_notification_and_does_not_panic() {
        let stub = StubService::broken();
        let (tx, rx) = crate::signal::wake_channel();
        let (kept, say) = lines();
        let notify = service_notifier(stub, tx, say);
        notify(approval());
        notify(plain_request("Hi"));
        let kept = kept.lock().unwrap();
        assert_eq!(kept.len(), 2, "{kept:?}");
        assert!(kept.iter().all(|l| l == "ironpet: cannot show the notification: no service"), "{kept:?}");
        assert!(rx.try_recv().is_err());
    }

    #[test]
    fn the_gate_keeps_a_notification_from_the_service_when_the_switch_is_off() {
        let stub = StubService::with(&["actions"]);
        let (tx, _rx) = crate::signal::wake_channel();
        let off = Arc::new(std::sync::atomic::AtomicBool::new(true));
        let gate = gated(service_notifier(stub.clone(), tx, lines().1), off.clone());
        gate(approval());
        assert!(stub.shown.lock().unwrap().is_empty());
        off.store(false, std::sync::atomic::Ordering::Relaxed);
        gate(approval());
        assert_eq!(stub.shown.lock().unwrap().len(), 1);
    }

    #[test]
    fn markup_is_escaped_when_the_service_reads_it_or_is_unknown_and_passed_on_otherwise() {
        let text = "<b>x</b> <a href=\"https://example.com\">y</a>";
        let escaped = "&lt;b&gt;x&lt;/b&gt; &lt;a href=\"https://example.com\"&gt;y&lt;/a&gt;";
        let markup = StubService::with(&["body-markup"]);
        service_notifier(markup.clone(), crate::signal::wake_channel().0, lines().1)(plain_request(text));
        assert_eq!(markup.shown.lock().unwrap()[0].1, escaped);
        let plain = StubService::with(&["body"]);
        service_notifier(plain.clone(), crate::signal::wake_channel().0, lines().1)(plain_request(text));
        assert_eq!(plain.shown.lock().unwrap()[0].1, text);
        let unknown = Arc::new(StubService {
            capabilities: Err("no answer".into()),
            fail_show: false,
            shown: Mutex::new(Vec::new()),
            responders: Mutex::new(Vec::new()),
        });
        service_notifier(unknown.clone(), crate::signal::wake_channel().0, lines().1)(plain_request(text));
        assert_eq!(unknown.shown.lock().unwrap()[0].1, escaped);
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
    fn the_mac_notification_gets_the_buttons_and_the_first_label_names_the_dropdown_button() {
        let request = request_for_approval_for_test();
        let actions = mac_actions(&request);
        assert_eq!(actions, [("button:0".to_string(), "Approve".to_string()), ("button:1".to_string(), "Reject".to_string())]);
        assert_eq!(mac_actions_label(&actions), Some("Approve"));
        assert_eq!(mac_actions_label(&actions[..1]), None, "one action needs no dropdown");
        assert_eq!(mac_actions_label(&[]), None);
    }

    #[test]
    fn what_the_mac_reports_becomes_a_click_of_the_body_or_a_button_and_a_close_or_reply_none() {
        use notify_rust::{CloseReason, NotificationResponse as Mac};
        let request = request_for_approval_for_test();
        let click = |r: Mac| mac_response(&r).and_then(|r| request.click_for_response(&r));
        assert_eq!(click(Mac::Default), Some(request.click()));
        assert_eq!(click(Mac::Action("button:0".into())).and_then(|c| c.press), Some(ironpet_shell_core::notify::Press::Approve("a5".into())));
        assert_eq!(click(Mac::Closed(CloseReason::Dismissed)), None);
        assert_eq!(click(Mac::Reply("x".into())), None);
    }

    #[test]
    fn a_bubble_click_on_the_mac_opens_the_chat_of_its_pet() {
        let bubble: ironpet_shell_core::models::Bubble =
            serde_json::from_value(serde_json::json!({"id": "b1", "title": "Hi", "agent_id": "bunny"})).unwrap();
        let request = ironpet_shell_core::notify::request_for_bubble(&bubble);
        let click = request.click_for_response(&Response::Default).unwrap();
        assert_eq!((click.target, click.agent.as_deref(), click.press), (ironpet_shell_core::notify::Target::Chat, Some("bunny"), None));
    }

    fn request_for_approval_for_test() -> NotificationRequest {
        let automation: ironpet_shell_core::models::Automation = serde_json::from_value(serde_json::json!({"id": "a5", "name": "Nightly tidy"})).unwrap();
        ironpet_shell_core::notify::request_for_approval(&automation, true)
    }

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
