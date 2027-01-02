//! What waits for the person on the server's own computer: the bubbles with buttons (a phone's pairing request, a chat tool approval,
//! a desktop-control approval) and the automations that wait for Approve. The app draws the newest bubble as a card beside the pet, the rest as a
//! group in the Notifications screen, as a count on the pet and as a count in the tray menu. The Mac's `BubblePanel` is the reference
//! for the text, the order of the buttons and which bubble comes first.

use crate::client::{Client, ClientError};
use crate::models::{Automation, Bubble};
use crate::notify::{bubble_button, ButtonStyle, NotifyButton, Press};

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
    /// Who made it, or what it is about. One line.
    pub subtitle: String,
    /// What it runs or says. Up to `BODY_LINES` lines until the person asks for the details.
    pub body: String,
    pub buttons: Vec<NotifyButton>,
}

/// The Mac's `BubbleView.standard`: the title is at most 2 lines, the subtitle 1 and the body 4. "Show details" gives the whole body.
pub const TITLE_LINES: usize = 2;
pub const SUBTITLE_LINES: usize = 1;
pub const BODY_LINES: usize = 4;
/// What a card shows when a bubble has no title.
pub const UNTITLED: &str = "Needs your answer";

impl Item {
    /// The title of the card. A bubble with no title (an automation that printed one word) still shows a title, so the word never
    /// stands alone as the card's text.
    pub fn card_title(&self) -> &str {
        if self.title.trim().is_empty() { UNTITLED } else { self.title.trim() }
    }

    /// How many lines `body` takes at `chars_per_line` characters, counting its own line breaks.
    pub fn body_lines(&self, chars_per_line: usize) -> usize {
        let per = chars_per_line.max(1);
        self.body.lines().map(|line| line.chars().count().div_ceil(per).max(1)).sum()
    }

    /// The body as the collapsed card shows it: its first `BODY_LINES` lines. A line that wraps is clamped by the card as well.
    pub fn body_preview(&self) -> String {
        self.body.lines().take(BODY_LINES).collect::<Vec<_>>().join("\n")
    }

    /// Whether "Show details" has more to show than the card does.
    pub fn has_more_body(&self, chars_per_line: usize) -> bool {
        self.body_lines(chars_per_line) > BODY_LINES
    }
}

/// The compact card for the newest bubble with buttons, and what it says about the rest.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Card {
    pub item: Item,
    /// How many other things wait.
    pub more: usize,
}

impl Card {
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
                subtitle: b.subtitle.as_deref().map(str::trim).unwrap_or_default().to_string(),
                body: bubble_body(b),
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

    /// The card beside the pet: the newest bubble with buttons, and how many other things wait. Nothing when the pet is hidden, because
    /// the card sits beside it; the item is still in the Notifications group and in the sidebar's count. Nothing when no bubble
    /// waits: an approval is in the group, and its count is on the pet and the tray.
    pub fn card(&self, pet_shown: bool) -> Option<Card> {
        if !pet_shown {
            return None;
        }
        let item = self.items.iter().find(|i| i.kind == Kind::Bubble)?.clone();
        Some(Card { more: self.items.len() - 1, item })
    }
}

/// The body of a bubble: its body text and its lines, without the subtitle, which the card shows on its own line.
fn bubble_body(bubble: &Bubble) -> String {
    let mut parts: Vec<&str> = Vec::new();
    for text in bubble.body.as_deref().into_iter().chain(bubble.lines.iter().map(String::as_str)) {
        let text = text.trim();
        if !text.is_empty() {
            parts.push(text);
        }
    }
    parts.join("\n")
}

/// "Created by an agent (claude)" for `agent:claude`, "Created by a phone" for `remote:phone`, nothing for the person's own.
fn created_by_line(created_by: &str) -> String {
    match created_by.split_once(':') {
        Some(("agent", name)) => format!("Created by an agent ({name})"),
        Some(("remote", _)) => "Created by a phone".to_string(),
        _ if created_by.is_empty() || created_by == "user" => String::new(),
        _ => format!("Created by {created_by}"),
    }
}

fn approval_item(automation: &Automation) -> Item {
    let name = automation.name.trim();
    let name = if name.is_empty() { "An automation" } else { name };
    Item {
        id: automation.id.clone(),
        kind: Kind::Approval,
        title: format!("{name} needs approval"),
        subtitle: created_by_line(&automation.created_by),
        body: automation.trigger.trim().to_string(),
        buttons: vec![
            NotifyButton { label: "Approve".into(), press: Press::Approve(automation.id.clone()), style: ButtonStyle::Primary },
            NotifyButton { label: "Reject".into(), press: Press::Reject(automation.id.clone()), style: ButtonStyle::Destructive },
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
    /// Whether this app may answer what waits: it runs on the server's own computer or the server says it has full control.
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
            device: None,
            device_name: None,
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
    fn a_pairing_request_is_the_card_with_allow_and_deny() {
        let fake = Fake::new(vec![pairing()], vec![], true);
        let waiting = read(&fake).unwrap();
        let card = waiting.card(true).unwrap();
        assert_eq!(card.item.title, "Allow Ann's phone to connect to Desk?");
        assert_eq!(card.item.subtitle, "Check the name on the phone.");
        assert_eq!(card.item.body, "");
        assert_eq!(card.item.buttons.iter().map(|b| b.label.as_str()).collect::<Vec<_>>(), ["Allow", "Deny"]);
        assert_eq!(card.more_label(), None);
    }

    #[test]
    fn the_card_carries_each_buttons_style_and_the_line_limits_are_the_macs() {
        let mut ask = bubble("a", "Allow ls?", vec![action("allow", "Allow"), action("deny", "Deny"), action("later", "Later")]);
        ask.actions[0].style = Some("primary".into());
        ask.actions[1].style = Some("destructive".into());
        let card = Waiting::from_lists(&[ask], &[], true).card(true).unwrap();
        let styles: Vec<_> = card.item.buttons.iter().map(|b| b.style).collect();
        assert_eq!(styles, [ButtonStyle::Primary, ButtonStyle::Destructive, ButtonStyle::Normal]);
        assert_eq!((TITLE_LINES, SUBTITLE_LINES, BODY_LINES), (2, 1, 4));
    }

    #[test]
    fn show_details_is_offered_only_for_a_body_longer_than_four_lines() {
        let mut item = Waiting::from_lists(&[pairing()], &[], true).items.remove(0);
        item.body = "one\ntwo\nthree\nfour".into();
        assert!(!item.has_more_body(40));
        item.body = "one\ntwo\nthree\nfour\nfive".into();
        assert!(item.has_more_body(40));
        assert_eq!(item.body_preview(), "one\ntwo\nthree\nfour", "the card shows four lines");
        item.body = "x".repeat(40 * 4 + 1);
        assert_eq!(item.body_lines(40), 5, "a long line wraps");
        assert!(item.has_more_body(40));
    }

    #[test]
    fn a_one_word_body_never_stands_alone_as_the_cards_text() {
        // An automation that printed "ok": the bubble's title is the automation's name, the word is the body.
        let named = Bubble { body: Some("ok".into()), ..bubble("automation:a1", "Job a1 needs approval", vec![action("button:0", "Approve")]) };
        let card = Waiting::from_lists(&[named], &[], true).card(true).unwrap();
        assert_eq!((card.item.card_title(), card.item.body.as_str()), ("Job a1 needs approval", "ok"));
        // A bubble with no title shows the fallback title and the word under it.
        let bare = Bubble { body: Some("ok".into()), ..bubble("automation:a2", "  ", vec![action("button:0", "Approve")]) };
        let card = Waiting::from_lists(&[bare], &[], true).card(true).unwrap();
        assert_eq!((card.item.card_title(), card.item.body.as_str()), (UNTITLED, "ok"));
    }

    #[test]
    fn a_hidden_pet_has_no_card_but_the_item_still_waits() {
        let waiting = Waiting::from_lists(&[pairing()], &[], true);
        assert_eq!(waiting.card(false), None);
        assert_eq!(waiting.count(), 1, "it is still in the Notifications group and the sidebar's count");
    }

    #[test]
    fn a_press_calls_the_action_once_reads_again_and_the_card_goes() {
        let fake = Fake::new(vec![pairing()], vec![], true);
        let waiting = read(&fake).unwrap();
        let allow = waiting.card(true).unwrap().item.buttons[0].press.clone();
        let reads_before = *fake.reads.borrow();
        let (sent, after) = press_and_read(&fake, &allow);
        assert!(sent.is_ok());
        assert_eq!(*fake.pressed.borrow(), vec![Press::Bubble { bubble: "remote-pairing:p1".into(), action: "allow".into() }]);
        assert_eq!(*fake.reads.borrow(), reads_before + 1, "the list is read again after the press");
        let after = after.unwrap();
        assert_eq!(after.card(true), None);
        assert_eq!(after.count(), 0);
    }

    #[test]
    fn the_newest_bubble_with_buttons_is_the_card_and_the_rest_count_as_more() {
        let older = bubble("a", "Allow ls?", vec![action("allow", "Allow"), action("deny", "Deny")]);
        let info = bubble("i", "Build finished", vec![]);
        let newest = bubble("c", "Allow desktop control?", vec![action("allow", "Allow"), action("deny", "Deny")]);
        let waiting = Waiting::from_lists(&[older, info, newest], &[automation("a1", Some("pending"))], true);
        let card = waiting.card(true).unwrap();
        assert_eq!(card.item.id, "c");
        assert_eq!(card.more, 2, "the older bubble and the automation");
        assert_eq!(card.more_label().as_deref(), Some("2 more"));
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
        assert_eq!(waiting.card(true), None, "an approval is in the group, not beside the pet");
        assert_eq!(item.subtitle, "Created by a phone");
        assert_eq!(item.body, "every 10 minutes");
        assert_eq!(item.buttons.iter().map(|b| b.style).collect::<Vec<_>>(), [ButtonStyle::Primary, ButtonStyle::Destructive]);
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
        assert_eq!(waiting.card(true), None);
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
        // With buttons: the card and the group. Ids and button ids are the ones `BubbleBuilders` gives.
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
