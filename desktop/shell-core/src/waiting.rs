//! What waits for the person on the server's own computer: the bubbles with buttons (a phone's pairing request, a chat tool approval,
//! a desktop-control approval) and the automations that wait for Approve. The app draws them as a banner in the main window, as a
//! group in the Notifications screen, as a count on the pet and as a count in the tray menu. The Mac's `BubblePanel` is the reference
//! for the text, the order of the buttons and which bubble comes first.

use crate::client::{Client, ClientError};
use crate::models::{Automation, Bubble};
use crate::notify::{bubble_button, bubble_text, NotifyButton, Press};

/// What kind of thing waits.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Bubble,
    Approval,
}

/// One thing that waits, with the buttons that answer it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Item {
    pub id: String,
    pub kind: Kind,
    pub title: String,
    pub text: String,
    pub buttons: Vec<NotifyButton>,
}

/// The first line of the banner and what it says about the rest.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Banner {
    pub item: Item,
    /// How many other things wait.
    pub more: usize,
}

impl Banner {
    /// "N more" when other things wait, for the link that opens the Notifications screen.
    pub fn more_label(&self) -> Option<String> {
        (self.more > 0).then(|| format!("{} more", self.more))
    }
}

/// Everything that waits: the bubbles newest first, then the automations.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Waiting {
    pub items: Vec<Item>,
}

impl Waiting {
    /// `bubbles` is the host's list, oldest first. A bubble with no buttons is information, not a question, and is left out: the
    /// host lists buttons only for the app on its own computer, so a server on another computer gives an empty `Waiting` for its
    /// Mac-only bubbles. An automation counts only when this app is on the server's computer, the only place that may approve it.
    pub fn from_lists(bubbles: &[Bubble], automations: &[Automation], same_machine: bool) -> Self {
        let mut items: Vec<Item> = bubbles
            .iter()
            .rev()
            .filter(|b| !b.actions.is_empty())
            .map(|b| Item {
                id: b.id.clone(),
                kind: Kind::Bubble,
                title: b.title.trim().to_string(),
                text: bubble_text(b),
                buttons: b.actions.iter().map(|a| bubble_button(&b.id, a)).collect(),
            })
            .collect();
        if same_machine {
            // The host also raises a bubble with Approve and Reject for a waiting automation. It is the same question, so one entry.
            let asked: Vec<&str> = items.iter().map(|i| i.id.as_str()).collect();
            let pending: Vec<Item> = automations
                .iter()
                .filter(|a| a.approval.as_deref() == Some("pending"))
                .filter(|a| !asked.contains(&format!("automation-approval:{}", a.id).as_str()))
                .map(approval_item)
                .collect();
            items.extend(pending);
        }
        Self { items }
    }

    pub fn count(&self) -> usize {
        self.items.len()
    }

    pub fn is_empty(&self) -> bool {
        self.items.is_empty()
    }

    /// The newest bubble with buttons, and how many other things wait. Nothing when no bubble waits: an approval is in the
    /// Notifications screen's group, and its count is on the pet and the tray.
    pub fn banner(&self) -> Option<Banner> {
        let item = self.items.iter().find(|i| i.kind == Kind::Bubble)?.clone();
        Some(Banner { more: self.items.len() - 1, item })
    }
}

fn approval_item(automation: &Automation) -> Item {
    let name = automation.name.trim();
    let name = if name.is_empty() { "An automation" } else { name };
    Item {
        id: automation.id.clone(),
        kind: Kind::Approval,
        title: format!("{name} needs approval"),
        text: if automation.trigger.is_empty() { String::new() } else { automation.trigger.clone() },
        buttons: vec![
            NotifyButton { label: "Approve".into(), press: Press::Approve(automation.id.clone()) },
            NotifyButton { label: "Reject".into(), press: Press::Reject(automation.id.clone()) },
        ],
    }
}

/// True for an event after which the list may differ, so the app reads it again.
pub fn event_refreshes(kind: &str) -> bool {
    matches!(kind, "bubble.shown" | "bubble.dismissed" | "automation.needsApproval" | "automations.changed")
}

/// The tray entry's text: "Waiting for you (N)", or "Waiting for you" when nothing waits.
pub fn tray_label(count: usize) -> String {
    if count == 0 { "Waiting for you".to_string() } else { format!("Waiting for you ({count})") }
}

/// The calls the model needs, so a test can answer them without a server.
pub trait WaitingApi {
    fn bubbles(&self) -> Result<Vec<Bubble>, ClientError>;
    fn automations(&self) -> Result<Vec<Automation>, ClientError>;
    /// Whether this app may answer what waits: it runs on the server's own computer or holds Full control.
    fn same_machine(&self) -> bool;
    fn press(&self, press: &Press) -> Result<(), ClientError>;
}

impl WaitingApi for Client {
    fn bubbles(&self) -> Result<Vec<Bubble>, ClientError> {
        Client::bubbles(self)
    }
    fn automations(&self) -> Result<Vec<Automation>, ClientError> {
        Client::automations(self)
    }
    fn same_machine(&self) -> bool {
        self.device_me().map(|me| me.may_act()).unwrap_or(false)
    }
    fn press(&self, press: &Press) -> Result<(), ClientError> {
        match press {
            Press::Bubble { bubble, action } => self.press_bubble(bubble, action),
            Press::Approve(id) => self.approve_automation(id),
            Press::Reject(id) => self.reject_automation(id),
        }
    }
}

/// Reads what waits. A failed read of the bubbles is an error, so the caller keeps what it had. A failed read of the automations
/// leaves them out: the bubbles are the part that cannot wait. Whether this app is on the server's computer is asked only when an
/// automation waits, so a read is two requests.
pub fn read(api: &dyn WaitingApi) -> Result<Waiting, ClientError> {
    let bubbles = api.bubbles()?;
    let automations = api.automations().unwrap_or_default();
    let pending = automations.iter().any(|a| a.approval.as_deref() == Some("pending"));
    let same_machine = pending && api.same_machine();
    Ok(Waiting::from_lists(&bubbles, &automations, same_machine))
}

/// Sends a press and reads the list again, whether or not the press worked: a bubble that went away meanwhile answers 404 and is no
/// longer listed.
pub fn press_and_read(api: &dyn WaitingApi, press: &Press) -> (Result<(), ClientError>, Result<Waiting, ClientError>) {
    let sent = api.press(press);
    (sent, read(api))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::BubbleAction;
    use std::cell::RefCell;

    fn action(id: &str, title: &str) -> BubbleAction {
        BubbleAction { id: id.into(), title: title.into(), style: None }
    }

    fn bubble(id: &str, title: &str, actions: Vec<BubbleAction>) -> Bubble {
        Bubble { id: id.into(), title: title.into(), subtitle: None, body: None, lines: vec![], notification_id: None, agent_id: None, actions }
    }

    fn pairing() -> Bubble {
        Bubble {
            subtitle: Some("Check the name on the phone.".into()),
            ..bubble("remote-pairing:p1", "Allow Ann's phone to connect to Desk?", vec![action("allow", "Allow"), action("deny", "Deny")])
        }
    }

    fn automation(id: &str, approval: Option<&str>) -> Automation {
        Automation {
            id: id.into(),
            name: format!("Job {id}"),
            enabled: true,
            trigger: "every 10 minutes".into(),
            next_run: None,
            last_run: None,
            approval: approval.map(String::from),
            action: "shell".into(),
            created_by: "remote:phone".into(),
        }
    }

    struct Fake {
        bubbles: RefCell<Vec<Bubble>>,
        automations: Vec<Automation>,
        same: bool,
        pressed: RefCell<Vec<Press>>,
        reads: RefCell<usize>,
    }

    impl Fake {
        fn new(bubbles: Vec<Bubble>, automations: Vec<Automation>, same: bool) -> Self {
            Self { bubbles: RefCell::new(bubbles), automations, same, pressed: RefCell::default(), reads: RefCell::default() }
        }
    }

    impl WaitingApi for Fake {
        fn bubbles(&self) -> Result<Vec<Bubble>, ClientError> {
            *self.reads.borrow_mut() += 1;
            Ok(self.bubbles.borrow().clone())
        }
        fn automations(&self) -> Result<Vec<Automation>, ClientError> {
            Ok(self.automations.clone())
        }
        fn same_machine(&self) -> bool {
            self.same
        }
        fn press(&self, press: &Press) -> Result<(), ClientError> {
            self.pressed.borrow_mut().push(press.clone());
            // Pressing a bubble closes it, as on the Mac.
            if let Press::Bubble { bubble, .. } = press {
                self.bubbles.borrow_mut().retain(|b| &b.id != bubble);
            }
            Ok(())
        }
    }

    #[test]
    fn a_pairing_request_is_the_banner_with_allow_and_deny() {
        let fake = Fake::new(vec![pairing()], vec![], true);
        let waiting = read(&fake).unwrap();
        let banner = waiting.banner().unwrap();
        assert_eq!(banner.item.title, "Allow Ann's phone to connect to Desk?");
        assert_eq!(banner.item.text, "Check the name on the phone.");
        assert_eq!(banner.item.buttons.iter().map(|b| b.label.as_str()).collect::<Vec<_>>(), ["Allow", "Deny"]);
        assert_eq!(banner.more_label(), None);
    }

    #[test]
    fn a_press_calls_the_action_once_reads_again_and_the_banner_goes() {
        let fake = Fake::new(vec![pairing()], vec![], true);
        let waiting = read(&fake).unwrap();
        let allow = waiting.banner().unwrap().item.buttons[0].press.clone();
        let reads_before = *fake.reads.borrow();
        let (sent, after) = press_and_read(&fake, &allow);
        assert!(sent.is_ok());
        assert_eq!(*fake.pressed.borrow(), vec![Press::Bubble { bubble: "remote-pairing:p1".into(), action: "allow".into() }]);
        assert_eq!(*fake.reads.borrow(), reads_before + 1, "the list is read again after the press");
        let after = after.unwrap();
        assert_eq!(after.banner(), None);
        assert_eq!(after.count(), 0);
    }

    #[test]
    fn the_newest_bubble_with_buttons_is_the_banner_and_the_rest_count_as_more() {
        let older = bubble("a", "Allow ls?", vec![action("allow", "Allow"), action("deny", "Deny")]);
        let info = bubble("i", "Build finished", vec![]);
        let newest = bubble("c", "Allow desktop control?", vec![action("allow", "Allow"), action("deny", "Deny")]);
        let waiting = Waiting::from_lists(&[older, info, newest], &[automation("a1", Some("pending"))], true);
        let banner = waiting.banner().unwrap();
        assert_eq!(banner.item.id, "c");
        assert_eq!(banner.more, 2, "the older bubble and the automation");
        assert_eq!(banner.more_label().as_deref(), Some("2 more"));
        assert_eq!(waiting.items.iter().map(|i| i.id.as_str()).collect::<Vec<_>>(), ["c", "a", "a1"]);
    }

    #[test]
    fn chat_and_desktop_control_approvals_are_in_the_group_and_deny_declines() {
        let chat = bubble("approval:t1", "Allow Bash?", vec![action("allow", "Allow"), action("deny", "Deny")]);
        let desktop = bubble("desktop-approval:d1", "Allow clicking Save?", vec![action("allow", "Allow"), action("deny", "Deny")]);
        let fake = Fake::new(vec![chat, desktop], vec![], true);
        let waiting = read(&fake).unwrap();
        assert_eq!(waiting.count(), 2);
        let deny = waiting.items.iter().find(|i| i.id == "approval:t1").unwrap().buttons[1].press.clone();
        let (sent, after) = press_and_read(&fake, &deny);
        assert!(sent.is_ok());
        assert_eq!(*fake.pressed.borrow(), vec![Press::Bubble { bubble: "approval:t1".into(), action: "deny".into() }]);
        let after = after.unwrap();
        assert_eq!(after.count(), 1, "the count on the pet and in the tray goes down");
        assert_eq!(tray_label(after.count()), "Waiting for you (1)");
    }

    #[test]
    fn an_automation_waiting_for_approval_has_approve_and_reject() {
        let fake = Fake::new(vec![], vec![automation("a1", Some("pending")), automation("a2", None), automation("a3", Some("approved"))], true);
        let waiting = read(&fake).unwrap();
        assert_eq!(waiting.count(), 1);
        let item = &waiting.items[0];
        assert_eq!((item.kind, item.title.as_str()), (Kind::Approval, "Job a1 needs approval"));
        assert_eq!(item.buttons.iter().map(|b| b.press.clone()).collect::<Vec<_>>(), [Press::Approve("a1".into()), Press::Reject("a1".into())]);
        assert_eq!(waiting.banner(), None, "an approval is in the group, not the banner");
        let (sent, _) = press_and_read(&fake, &item.buttons[0].press);
        assert!(sent.is_ok());
        assert_eq!(*fake.pressed.borrow(), vec![Press::Approve("a1".into())]);
    }

    #[test]
    fn an_automation_with_its_own_bubble_is_listed_once() {
        let bubble = bubble("automation-approval:a1", "Allow \"Job a1\"?", vec![action("button:0", "Approve"), action("button:1", "Reject")]);
        let waiting = Waiting::from_lists(&[bubble], &[automation("a1", Some("pending")), automation("a2", Some("pending"))], true);
        assert_eq!(waiting.items.iter().map(|i| i.id.as_str()).collect::<Vec<_>>(), ["automation-approval:a1", "a2"]);
    }

    #[test]
    fn a_server_on_another_computer_lists_no_buttons_so_nothing_waits() {
        // The server lists a Mac-only bubble with no actions to this app, and an approval is not this app's to give.
        let fake = Fake::new(vec![bubble("remote-pairing:p1", "Allow Ann's phone?", vec![])], vec![automation("a1", Some("pending"))], false);
        let waiting = read(&fake).unwrap();
        assert_eq!(waiting, Waiting::default());
        assert_eq!(waiting.banner(), None);
        assert_eq!(waiting.count(), 0);
    }

    #[test]
    fn only_the_events_that_change_the_list_read_it_again() {
        for kind in ["bubble.shown", "bubble.dismissed", "automation.needsApproval"] {
            assert!(event_refreshes(kind), "{kind}");
        }
        assert!(!event_refreshes("chat.item"));
        assert!(!event_refreshes("pet.changed"));
    }

    #[test]
    fn the_tray_label_shows_the_count_when_something_waits() {
        assert_eq!(tray_label(0), "Waiting for you");
        assert_eq!(tray_label(3), "Waiting for you (3)");
    }

    #[test]
    fn every_kind_of_bubble_the_host_raises_shows_where_it_belongs() {
        // With buttons: the banner and the group. Ids and button ids are the ones `BubbleBuilders` gives.
        let chat = bubble("approval:6F1D", "Ghost wants to: run ls", vec![action("allow", "Allow"), action("deny", "Deny")]);
        let desktop = bubble("desktop-approval:7A2B", "press Return in Notes", vec![action("button:0", "Approve"), action("button:1", "Reject")]);
        let automation = bubble("automation:a1", "Watch the PR needs approval", vec![action("button:0", "Approve"), action("button:1", "Reject")]);
        let permission = bubble("approval:9C3D", "Job \"Fix\" wants to: run ls", vec![action("option:allow-once", "Allow"), action("option:reject-once", "Deny")]);
        // Without buttons: the Notifications list only, through the notification the host stores.
        let alert = bubble("signal:s1", "CI", vec![]);
        let session = bubble("session:x", "ironpet: Needs you", vec![]);
        let finished = bubble("chat", "Ghost finished your task", vec![]);
        let blocked = bubble("remote:blocked", "Remote API: blocked requests", vec![]);
        let waiting = Waiting::from_lists(&[chat, desktop, automation, permission, alert, session, finished, blocked], &[], true);
        assert_eq!(waiting.items.iter().map(|i| i.id.as_str()).collect::<Vec<_>>(), ["approval:9C3D", "automation:a1", "desktop-approval:7A2B", "approval:6F1D"]);
        let labels = |id: &str| waiting.items.iter().find(|i| i.id == id).unwrap().buttons.iter().map(|b| b.label.clone()).collect::<Vec<_>>();
        assert_eq!(labels("desktop-approval:7A2B"), ["Approve", "Reject"]);
        assert_eq!(labels("approval:9C3D"), ["Allow", "Deny"]);
        let press = &waiting.items.iter().find(|i| i.id == "approval:9C3D").unwrap().buttons[1].press;
        assert_eq!(*press, Press::Bubble { bubble: "approval:9C3D".into(), action: "option:reject-once".into() });
    }
}
