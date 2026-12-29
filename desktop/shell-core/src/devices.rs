//! Settings, Devices: the devices paired with the host and each one's Screen text switch, like the Mac's Settings > Devices. The host
//! lists them (`GET /v1/devices`) and changes a switch (`PUT /v1/devices/:id/screen`). Both routes are for the desktop app only. No GUI
//! code.

use serde::Deserialize;

use crate::inbox::ago;
use crate::pages::PagesHost;

/// The help under the switch, as the Mac words it.
pub const SCREEN_TEXT_HELP: &str =
    "Lets this device read redacted screen capture text and pause capture. Off until you turn it on here.";

/// What the list says when the host has no paired devices.
pub const NO_DEVICES: &str = "No device is paired with this host.";

#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct Device {
    pub id: String,
    #[serde(default)]
    pub name: String,
    /// `mac`, `phone` or `windows`.
    #[serde(default)]
    pub kind: String,
    /// Whether the device may read screen text.
    #[serde(default)]
    pub screen: bool,
    /// Whether the device holds Full control: the desktop-only routes from another computer.
    #[serde(default)]
    pub full_control: bool,
    /// The desktop app that asked is this device.
    #[serde(default)]
    pub this_device: bool,
    /// When the device last called the host, ISO 8601. Absent for a device that never did.
    #[serde(default)]
    pub last_seen: Option<String>,
    /// Where the device paired from, as the host noted it.
    #[serde(default)]
    pub origin: Option<String>,
    /// When the device paired, ISO 8601.
    #[serde(default)]
    pub created: Option<String>,
}

/// A machine that can run the background jobs.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct JobHostChoice {
    pub node: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub this_mac: bool,
    #[serde(default)]
    pub host: bool,
}

/// `GET /v1/settings/job-host`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
pub struct JobHosts {
    #[serde(default)]
    pub runs_jobs: bool,
    #[serde(default)]
    pub choices: Vec<JobHostChoice>,
}

impl JobHosts {
    /// The node of the machine that answers, which owns the chat the desktop shows, and the names of every machine listed.
    /// Nothing when the host does not mark itself.
    pub fn owner_and_names(&self) -> Option<(String, Vec<(String, String)>)> {
        let owner = self.choices.iter().find(|c| c.this_mac)?;
        Some((owner.node.clone(), self.choices.iter().map(|c| (c.node.clone(), c.name.clone())).collect()))
    }
}

#[derive(Debug, Deserialize)]
pub struct DeviceList {
    #[serde(default)]
    pub devices: Vec<Device>,
}

/// A row of the list, ready to draw.
#[derive(Debug, Clone, PartialEq)]
pub struct DeviceRow {
    pub id: String,
    /// The device's name, or "This PC" for the desktop app's own device.
    pub title: String,
    /// "iPhone, last seen 5 min. ago".
    pub detail: String,
    pub screen: bool,
    pub full_control: bool,
    /// The row has a Full control switch: this app may act on the server and the device is another desktop device.
    pub full_control_switch: bool,
    /// The row has a Screen text switch. A desktop app has none: its Full control includes screen text.
    pub screen_switch: bool,
    /// "Paired 2. Dec 2026 at 9:43, last seen 14. Dec 2026 at 9:42, from 100.101.102.103", as the Mac's rows say it.
    pub lines: Vec<String>,
}

/// The device kind as a person says it.
pub fn kind_label(kind: &str) -> &str {
    match kind {
        "mac" => "Mac",
        "phone" => "iPhone",
        "windows" => "Windows PC",
        other => other,
    }
}

impl Device {
    fn row(&self, now: i64, offset: i32) -> DeviceRow {
        let seen = match self.last_seen.as_deref().and_then(|t| ago(t, now)) {
            Some(when) => format!("last seen {when}"),
            None => "never seen".to_string(),
        };
        let detail = match kind_label(&self.kind) {
            "" => seen,
            kind => format!("{kind}, {seen}"),
        };
        let detail = match self.origin.as_deref().filter(|o| !o.is_empty()) {
            Some(origin) => format!("{detail}, from {origin}"),
            None => detail,
        };
        let mut parts = Vec::new();
        if let Some(created) = self.created.as_deref().filter(|c| !c.is_empty()) {
            parts.push(format!("Paired {}", crate::transcripts::date_label(created, offset)));
        }
        if let Some(seen) = self.last_seen.as_deref().filter(|c| !c.is_empty()) {
            parts.push(format!("last seen {}", crate::transcripts::date_label(seen, offset)));
        }
        if let Some(origin) = self.origin.as_deref().filter(|o| !o.is_empty()) {
            parts.push(format!("from {origin}"));
        }
        let mut line = parts.join(", ");
        if let Some(first) = line.get(..1) {
            let upper = first.to_uppercase();
            line.replace_range(..1, &upper);
        }
        DeviceRow {
            lines: if line.is_empty() { Vec::new() } else { vec![line] },
            id: self.id.clone(),
            title: if self.this_device { "This PC".to_string() } else { self.name.clone() },
            detail,
            screen: self.screen,
            full_control: self.full_control,
            full_control_switch: false,
            screen_switch: self.kind != "windows",
        }
    }
}

/// The devices the host lists and the last refusal.
#[derive(Debug, Clone, Default)]
pub struct DevicesModel {
    devices: Vec<Device>,
    message: Option<String>,
    loaded: bool,
    /// The loopback link of the current pairing code, which the app turns into the link a phone scans.
    pub loopback: Option<String>,
    /// This app runs on the server's own computer or holds Full control, so it may give and take back Full control. Read with the list.
    same_machine: bool,
    pub pairing_error: Option<String>,
    /// The machines the Background jobs picker lists, or the host's refusal.
    pub job_hosts: Option<Result<JobHosts, String>>,
    /// The line under Pair with a code or Pair with another Mac.
    pub pair_note: Option<(bool, String)>,
}

impl DevicesModel {
    pub fn new() -> Self {
        Self::default()
    }

    /// A model filled with devices, for previews.
    pub fn with_devices(devices: Vec<Device>) -> Self {
        let mut model = Self { devices: Vec::new(), message: None, loaded: true, ..Self::default() };
        model.devices = devices;
        model.sort();
        model
    }

    /// Previews: the app is on the server's own computer, so another desktop device gets a Full control switch.
    pub fn with_same_machine(mut self, same_machine: bool) -> Self {
        self.same_machine = same_machine;
        self
    }

    pub fn loaded(&self) -> bool {
        self.loaded
    }

    pub fn message(&self) -> Option<&str> {
        self.message.as_deref()
    }

    /// This device first, then the others by name, so a row does not move when its switch changes or the list is read again.
    fn sort(&mut self) {
        self.devices
            .sort_by_cached_key(|d| (!d.this_device, d.name.to_lowercase(), d.id.clone()));
    }

    /// The rows in order. `now` is seconds since 1970, for the "last seen" text.
    pub fn rows(&self, now: i64) -> Vec<DeviceRow> {
        self.rows_at(now, 0)
    }

    /// The rows with their dates in the zone `offset` seconds east of UTC names.
    pub fn rows_at(&self, now: i64, offset: i32) -> Vec<DeviceRow> {
        self.devices
            .iter()
            .map(|d| {
                let mut row = d.row(now, offset);
                row.full_control_switch = self.same_machine && d.kind == "windows" && !d.this_device;
                row
            })
            .collect()
    }

    pub fn load(&mut self, host: &dyn PagesHost) {
        match host.devices() {
            Ok(devices) => {
                self.same_machine = host.same_machine();
                self.devices = devices;
                self.sort();
                self.loaded = true;
                self.message = None;
            }
            Err(e) => self.message = Some(e),
        }
    }

    /// Shows the switch in its new position before the host has answered. Returns the position it had, or `None` when the device is
    /// unknown or the switch already is there, and then nothing needs to be sent.
    pub fn begin_screen(&mut self, id: &str, on: bool) -> Option<bool> {
        let device = self.devices.iter_mut().find(|d| d.id == id)?;
        if device.screen == on {
            return None;
        }
        let previous = device.screen;
        device.screen = on;
        self.message = None;
        Some(previous)
    }

    /// Shows the Full control switch in its new position. Like `begin_screen`, and `None` when the row has no such switch.
    pub fn begin_full_control(&mut self, id: &str, on: bool) -> Option<bool> {
        let allowed = self.same_machine;
        let device = self.devices.iter_mut().find(|d| d.id == id)?;
        if !allowed || device.kind != "windows" || device.this_device || device.full_control == on {
            return None;
        }
        let previous = device.full_control;
        device.full_control = on;
        self.message = None;
        Some(previous)
    }

    /// Takes the server's answer to `begin_full_control`. A refusal puts the switch back and keeps the server's message.
    pub fn finish_full_control(&mut self, id: &str, previous: bool, answer: Result<bool, String>) {
        let Some(device) = self.devices.iter_mut().find(|d| d.id == id) else {
            return;
        };
        match answer {
            Ok(granted) => {
                device.full_control = granted;
                self.message = None;
            }
            Err(e) => {
                device.full_control = previous;
                self.message = Some(e);
            }
        }
    }

    /// Takes the host's answer to a switch that `begin_screen` moved. The host's own state wins when it answers, and a refusal puts the
    /// switch back where it was and keeps the host's message.
    pub fn finish_screen(&mut self, id: &str, previous: bool, answer: Result<bool, String>) {
        let Some(device) = self.devices.iter_mut().find(|d| d.id == id) else {
            return;
        };
        match answer {
            Ok(screen) => {
                device.screen = screen;
                self.message = None;
            }
            Err(e) => {
                device.screen = previous;
                self.message = Some(e);
            }
        }
    }

    /// Asks the host for a new pairing code. The old one stops working.
    pub fn make_pairing(&mut self, host: &dyn PagesHost) -> bool {
        match host.devices_pairing() {
            Ok(link) => {
                self.loopback = Some(link);
                self.pairing_error = None;
                true
            }
            Err(e) => {
                self.loopback = None;
                self.pairing_error = Some(e);
                false
            }
        }
    }

    pub fn load_job_hosts(&mut self, host: &dyn PagesHost) {
        self.job_hosts = Some(host.job_host());
    }

    /// Makes a machine the background jobs host.
    pub fn pick_job_host(&mut self, host: &dyn PagesHost, node: &str) {
        self.job_hosts = Some(host.set_job_host(node));
    }

    /// Hands a phone's six digits to the host. The line to show goes in `pair_note`, true when a phone matched.
    pub fn submit_code(&mut self, host: &dyn PagesHost, code: &str) {
        self.pair_note = Some(match host.devices_short_code(code.trim()) {
            Ok((matched, message)) => (matched, message),
            Err(e) => (false, e),
        });
    }

    /// Pairs the host to another Mac with its pairing link. Blocks until the other Mac allows it or the host gives up.
    pub fn pair_mac(&mut self, host: &dyn PagesHost, link: &str) {
        self.pair_note = Some(match host.devices_pair_mac(link.trim()) {
            Ok(name) => {
                self.load(host);
                (true, format!("Paired with {name}."))
            }
            Err(e) => (false, e),
        });
    }

    /// Whether the list holds a device other than this app's own.
    pub fn has_others(&self) -> bool {
        self.devices.iter().any(|d| !d.this_device)
    }

    /// Whether a device is this app's own, which has no Revoke.
    pub fn is_own(&self, id: &str) -> bool {
        self.devices.iter().any(|d| d.id == id && d.this_device)
    }

    /// Revokes a device. The list is read again on success.
    pub fn revoke(&mut self, host: &dyn PagesHost, id: &str) -> bool {
        match host.device_revoke(id) {
            Ok(()) => {
                self.load(host);
                true
            }
            Err(e) => {
                self.message = Some(e);
                false
            }
        }
    }

    /// Revokes every other device and makes a new certificate. Returns false when the host refused.
    pub fn revoke_others(&mut self, host: &dyn PagesHost) -> bool {
        match host.devices_revoke_others() {
            Ok(()) => {
                self.load(host);
                true
            }
            Err(e) => {
                self.message = Some(e);
                false
            }
        }
    }

    /// Moves a switch and sends the change in one go. Returns whether the host accepted it.
    pub fn set_screen(&mut self, host: &dyn PagesHost, id: &str, on: bool) -> bool {
        let Some(previous) = self.begin_screen(id, on) else {
            return true;
        };
        let answer = host.set_device_screen(id, on);
        let accepted = answer.is_ok();
        self.finish_screen(id, previous, answer);
        accepted
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pages::fake::FakePages;

    const NOW: i64 = 1_800_000_000;

    fn device(id: &str, name: &str, kind: &str, screen: bool, this: bool) -> Device {
        Device {
            id: id.into(),
            name: name.into(),
            kind: kind.into(),
            screen,
            full_control: false,
            this_device: this,
            last_seen: None,
            origin: None,
            created: None,
        }
    }

    fn host() -> FakePages {
        let host = FakePages::new();
        *host.devices.borrow_mut() = vec![
            device("d2", "Work iPhone", "phone", true, false),
            device("d3", "Ana's iPhone", "phone", false, false),
            device("d1", "OFFICE-PC", "windows", false, true),
        ];
        host
    }

    #[test]
    fn this_device_comes_first_and_is_called_this_pc_then_the_others_by_name() {
        let host = host();
        let mut model = DevicesModel::new();
        assert!(!model.loaded());
        model.load(&host);
        let rows = model.rows(NOW);
        let titles: Vec<&str> = rows.iter().map(|r| r.title.as_str()).collect();
        assert_eq!(titles, ["This PC", "Ana's iPhone", "Work iPhone"]);
        assert_eq!(rows.iter().map(|r| r.screen).collect::<Vec<_>>(), [false, false, true]);
        assert!(model.loaded());
    }

    #[test]
    fn a_row_says_the_kind_and_when_the_device_was_last_seen() {
        let mut seen = device("d2", "Work iPhone", "phone", true, false);
        seen.last_seen = Some("2027-01-15T07:55:00Z".into());
        let now = crate::inbox::epoch("2027-01-15T08:00:00Z").unwrap();
        assert_eq!(seen.row(now, 0).detail, "iPhone, last seen 5 min. ago");
        assert_eq!(device("d1", "PC", "windows", false, true).row(now, 0).detail, "Windows PC, never seen");
        assert_eq!(device("d4", "Odd", "", false, false).row(now, 0).detail, "never seen");
        assert_eq!(device("d5", "Mac", "mac", false, false).row(now, 0).detail, "Mac, never seen");
    }

    #[test]
    fn the_order_does_not_change_when_a_switch_does() {
        let host = host();
        let mut model = DevicesModel::new();
        model.load(&host);
        let before: Vec<String> = model.rows(NOW).into_iter().map(|r| r.id).collect();
        assert!(model.set_screen(&host, "d3", true));
        model.load(&host);
        let after: Vec<String> = model.rows(NOW).into_iter().map(|r| r.id).collect();
        assert_eq!(before, after);
    }

    #[test]
    fn a_switch_is_one_put_with_the_new_state_and_shows_the_hosts_answer() {
        let host = host();
        let mut model = DevicesModel::new();
        model.load(&host);
        assert!(model.set_screen(&host, "d3", true));
        assert_eq!(host.calls.borrow().as_slice(), ["set_device_screen d3 true"]);
        let rows = model.rows(NOW);
        assert!(rows.iter().find(|r| r.id == "d3").unwrap().screen);
        assert_eq!(model.message(), None);
        assert!(model.set_screen(&host, "d2", false));
        assert!(!model.rows(NOW).iter().find(|r| r.id == "d2").unwrap().screen);
    }

    #[test]
    fn a_switch_that_is_already_there_sends_nothing() {
        let host = host();
        let mut model = DevicesModel::new();
        model.load(&host);
        assert!(model.set_screen(&host, "d3", false));
        assert!(model.set_screen(&host, "nobody", true));
        assert!(host.calls.borrow().is_empty());
    }

    #[test]
    fn the_switch_moves_before_the_host_answers() {
        let host = host();
        let mut model = DevicesModel::new();
        model.load(&host);
        let previous = model.begin_screen("d3", true);
        assert_eq!(previous, Some(false));
        assert!(model.rows(NOW).iter().find(|r| r.id == "d3").unwrap().screen);
        model.finish_screen("d3", false, Ok(true));
        assert!(model.rows(NOW).iter().find(|r| r.id == "d3").unwrap().screen);
    }

    #[test]
    fn a_refusal_puts_the_switch_back_and_keeps_the_hosts_message() {
        let host = host();
        let mut model = DevicesModel::new();
        model.load(&host);
        *host.fail_call.borrow_mut() = Some(("set_device_screen".into(), "no such device".into()));
        assert!(!model.set_screen(&host, "d2", false));
        assert!(model.rows(NOW).iter().find(|r| r.id == "d2").unwrap().screen, "rolled back to on");
        assert_eq!(model.message(), Some("no such device"));
        // The next change that works clears the line.
        *host.fail_call.borrow_mut() = None;
        assert!(model.set_screen(&host, "d2", false));
        assert_eq!(model.message(), None);
    }

    #[test]
    fn a_failed_load_keeps_the_list_and_says_why() {
        let host = host();
        let mut model = DevicesModel::new();
        model.load(&host);
        *host.fail.borrow_mut() = Some("The host is not reachable.".into());
        model.load(&host);
        assert_eq!(model.rows(NOW).len(), 3);
        assert_eq!(model.message(), Some("The host is not reachable."));
    }

    #[test]
    fn the_chats_owner_is_the_machine_that_answers() {
        let choice = |node: &str, name: &str, this_mac: bool| JobHostChoice { node: node.into(), name: name.into(), this_mac, host: false };
        let hosts = JobHosts { runs_jobs: true, choices: vec![choice("n1", "Studio", true), choice("n2", "Laptop", false)] };
        let (owner, names) = hosts.owner_and_names().unwrap();
        assert_eq!(owner, "n1");
        assert_eq!(names[1], ("n2".to_string(), "Laptop".to_string()));
        assert!(JobHosts { runs_jobs: false, choices: vec![choice("n2", "Laptop", false)] }.owner_and_names().is_none());
    }

    #[test]
    fn pairing_with_a_code_or_a_mac_and_the_job_host_show_the_hosts_refusals() {
        let host = host();
        let mut model = DevicesModel::new();
        model.submit_code(&host, " 123456 ");
        assert_eq!(model.pair_note, Some((false, "Pairing is not available on this host.".into())));
        model.pair_mac(&host, "ironpet://pair?u=x");
        assert_eq!(model.pair_note, Some((false, "Syncing with another Mac is not available on this host.".into())));
        model.load_job_hosts(&host);
        assert_eq!(model.job_hosts, Some(Err("The background jobs host is not available on this host.".into())));
    }

    #[test]
    fn a_host_without_pairing_or_revoke_says_so_and_the_list_stays() {
        let host = host();
        let mut model = DevicesModel::new();
        model.load(&host);
        assert!(!model.make_pairing(&host));
        assert_eq!(model.pairing_error.as_deref(), Some("Pairing is not available on this host."));
        assert!(model.loopback.is_none());
        assert!(!model.revoke(&host, "d2"));
        assert_eq!(model.message(), Some("Devices cannot be revoked on this host."));
        assert!(model.has_others() && model.is_own("d1") && !model.is_own("d2"));
        assert_eq!(model.rows(NOW).len(), 3);
    }

    fn host_with_two_pcs() -> FakePages {
        let host = host();
        host.devices.borrow_mut().push(device("d4", "LAPTOP", "windows", false, false));
        host
    }

    #[test]
    fn on_the_servers_computer_another_desktop_device_has_a_full_control_switch_and_a_phone_has_none() {
        let host = host_with_two_pcs();
        host.same_machine.set(true);
        let mut model = DevicesModel::new();
        model.load(&host);
        let switches: Vec<(String, bool)> = model.rows(NOW).into_iter().map(|r| (r.title, r.full_control_switch)).collect();
        assert_eq!(
            switches,
            [("This PC".to_string(), false), ("Ana's iPhone".into(), false), ("LAPTOP".into(), true), ("Work iPhone".into(), false)]
        );
    }

    #[test]
    fn an_app_on_another_computer_sees_no_full_control_switch() {
        let host = host_with_two_pcs();
        host.same_machine.set(false);
        let mut model = DevicesModel::new();
        model.load(&host);
        assert!(model.rows(NOW).iter().all(|r| !r.full_control_switch));
        assert_eq!(model.begin_full_control("d4", true), None);
    }

    #[test]
    fn the_full_control_switch_moves_at_once_and_a_refusal_puts_it_back_with_the_servers_message() {
        let host = host_with_two_pcs();
        host.same_machine.set(true);
        let mut model = DevicesModel::new();
        model.load(&host);
        let previous = model.begin_full_control("d4", true).unwrap();
        assert!(!previous);
        assert!(model.rows(NOW).iter().find(|r| r.id == "d4").unwrap().full_control);
        model.finish_full_control("d4", previous, host.set_device_full_control("d4", true));
        assert!(host.devices.borrow().iter().find(|d| d.id == "d4").unwrap().full_control);
        assert_eq!(host.calls.borrow().last().map(String::as_str), Some("set_device_full_control d4 true"));

        let previous = model.begin_full_control("d4", false).unwrap();
        model.finish_full_control("d4", previous, Err("This can only be done on the computer that runs ironpet.".into()));
        assert!(model.rows(NOW).iter().find(|r| r.id == "d4").unwrap().full_control);
        assert_eq!(model.message(), Some("This can only be done on the computer that runs ironpet."));
    }

    #[test]
    fn a_desktop_row_has_no_screen_text_switch_and_a_phone_row_has_one() {
        let host = host_with_two_pcs();
        host.same_machine.set(true);
        let mut model = DevicesModel::new();
        model.load(&host);
        let switches: Vec<(String, bool)> = model.rows(NOW).into_iter().map(|r| (r.title, r.screen_switch)).collect();
        assert_eq!(
            switches,
            [("This PC".to_string(), false), ("Ana's iPhone".into(), true), ("LAPTOP".into(), false), ("Work iPhone".into(), true)]
        );
    }

    #[test]
    fn this_device_and_phones_cannot_be_given_full_control() {
        let host = host_with_two_pcs();
        host.same_machine.set(true);
        let mut model = DevicesModel::new();
        model.load(&host);
        assert_eq!(model.begin_full_control("d1", true), None);
        assert_eq!(model.begin_full_control("d2", true), None);
    }
}
