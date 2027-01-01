//! Turns what the host announces into OS notifications. This file decides what a notification says and which window a click opens.
//! Showing it is the app's job, because that needs the toast API of the operating system.

use std::collections::VecDeque;

use crate::models::{Automation, Bubble, BubbleAction};

/// A window the shell can open, from the tray, the hotkey or a notification click.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Target {
    Chat,
    Tasks,
    Automations,
    /// The Notifications screen, with the entry a bubble announced open.
    Notifications,
    /// Settings, Integrations, where a Telegram pairing request waits for Allow or Deny.
    Integrations,
    /// Settings, Desktop agent, where the failure card of the desktop agent sends the person.
    DesktopAgent,
    /// Settings, on the page that was open last. The pet's right-click menu opens it.
    Settings,
    /// The Agents list. The pet's right-click menu opens it while ironpet tracks coding agents.
    Agents,
    /// The Screen page, with what capture stored. The pet menu's Show captures opens it.
    Screen,
    /// Settings, Screen. The pet menu's Screen settings opens it.
    ScreenSettings,
    /// Settings, Meetings, where the pet menu's start of a meeting transcript goes on: consent, a refusal or the choose card.
    Meetings,
}

impl Target {
    /// The Settings tab this target opens, for the targets that open one.
    pub fn settings_tab(self) -> Option<crate::setup::SettingsTab> {
        match self {
            Self::Integrations => Some(crate::setup::SettingsTab::Integrations),
            Self::DesktopAgent => Some(crate::setup::SettingsTab::DesktopAgent),
            Self::Settings => Some(crate::setup::SettingsTab::General),
            Self::ScreenSettings => Some(crate::setup::SettingsTab::Screen),
            Self::Meetings => Some(crate::setup::SettingsTab::Meetings),
            _ => None,
        }
    }
}

/// A click on a toast: the window it opens, the notification to open in it, and the pet whose chat it opens.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Click {
    pub target: Target,
    pub notification: Option<String>,
    pub agent: Option<String>,
    /// Set when the click was on a button of the notification: the press to send, instead of opening a window.
    pub press: Option<Press>,
}

/// What a button of a notification asks the host to do.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Press {
    /// `POST /v1/bubbles/:id/actions/:action`.
    Bubble { bubble: String, action: String },
    /// `POST /v1/automations/:id/approve`.
    Approve(String),
    /// `POST /v1/automations/:id/reject`.
    Reject(String),
}

/// How a button looks, from the `style` of a bubble action (`models.rs`): the Mac's `.borderedProminent`, `.bordered` in red text, `.bordered`.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum ButtonStyle {
    Primary,
    Destructive,
    #[default]
    Normal,
}

impl ButtonStyle {
    /// `primary` and `destructive`; anything else, or no style, is a normal button.
    pub fn parse(style: Option<&str>) -> Self {
        match style {
            Some("primary") => Self::Primary,
            Some("destructive") => Self::Destructive,
            _ => Self::Normal,
        }
    }
}

/// A button on a notification: its label, the press it sends and its style.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NotifyButton {
    pub label: String,
    pub press: Press,
    pub style: ButtonStyle,
}

/// The argument of the click on the body of a notification, in the notification spec of Linux.
pub const DEFAULT_ACTION: &str = "default";

/// What the system's notification service reported about a notification it showed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Response {
    /// The body was clicked.
    Default,
    /// A button was pressed. Holds the id it was given (`NotificationRequest::button_argument`), or `DEFAULT_ACTION`.
    Action(String),
    /// The notification went away with no click.
    Closed,
}

impl NotificationRequest {
    /// The same notification with no buttons. When it had buttons, the body ends with `ANSWER_IN_APP`, so the person knows where to
    /// answer. A request with no buttons is returned as it is.
    pub fn without_buttons(&self) -> NotificationRequest {
        if self.buttons.is_empty() {
            return self.clone();
        }
        let mut body = self.body.clone();
        if !body.is_empty() {
            body.push('\n');
        }
        body.push_str(ANSWER_IN_APP);
        NotificationRequest { body, buttons: Vec::new(), ..self.clone() }
    }

    /// The buttons as `(id, label)` pairs, in order. The id is what `click_for` reads back.
    pub fn actions(&self) -> Vec<(String, String)> {
        self.buttons.iter().enumerate().map(|(i, b)| (Self::button_argument(i), b.label.clone())).collect()
    }

    /// The click for what the system reported, or none when the notification only closed.
    pub fn click_for_response(&self, response: &Response) -> Option<Click> {
        match response {
            Response::Default => Some(self.click()),
            Response::Action(id) => Some(self.click_for(Some(id))),
            Response::Closed => None,
        }
    }

    pub fn click(&self) -> Click {
        Click {
            target: self.target,
            notification: self.notification.clone(),
            agent: self.agent.clone(),
            press: None,
        }
    }

    /// The click for what the toast reported: the argument of a button it carries, or none for a click on the toast itself. An argument
    /// that is not the index of a button of this request opens the window, as a click on the body does.
    pub fn click_for(&self, argument: Option<&str>) -> Click {
        argument
            .and_then(|a| a.strip_prefix("button:"))
            .and_then(|i| i.parse::<usize>().ok())
            .and_then(|i| self.button_click(i))
            .unwrap_or_else(|| self.click())
    }

    /// The argument a toast gives button `index`, which `click_for` reads back.
    pub fn button_argument(index: usize) -> String {
        format!("button:{index}")
    }

    /// The click on button `index`: the same window and pet, and the press of that button.
    pub fn button_click(&self, index: usize) -> Option<Click> {
        let button = self.buttons.get(index)?;
        Some(Click { press: Some(button.press.clone()), ..self.click() })
    }
}

/// What to show, and what a click on it opens.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NotificationRequest {
    pub title: String,
    pub body: String,
    pub target: Target,
    /// The stored notification to open with `Target::Notifications`.
    pub notification: Option<String>,
    /// The pet whose chat a click opens, with `Target::Chat`. None is the first pet.
    pub agent: Option<String>,
    /// The buttons of the notification. Only the app on the server's own computer gets any, because only it may press them.
    pub buttons: Vec<NotifyButton>,
}

/// The id prefix of the bubble that asks to allow a Telegram user (`TelegramBridge.pairingBubbleID`).
const TELEGRAM_BUBBLE: &str = "telegram:";

/// The longest body the shell sends. A toast shows a few lines and cuts the rest.
const MAX_BODY: usize = 240;

/// What an event of the bus asks the shell to look up before it can notify.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Announcement {
    /// `bubble.shown`: the pet shows a bubble. The id names the bubble, and the text comes from `GET /v1/bubbles`.
    Bubble(String),
    /// `automation.needsApproval`: the id names an automation that waits for Approve on the host.
    NeedsApproval(String),
}

pub fn announcement_for_event(kind: &str, id: Option<&str>) -> Option<Announcement> {
    let id = id.filter(|id| !id.is_empty())?.to_string();
    match kind {
        "bubble.shown" => Some(Announcement::Bubble(id)),
        "automation.needsApproval" => Some(Announcement::NeedsApproval(id)),
        _ => None,
    }
}

/// The chat the window shows now: the pet that owns it (`None` is the first pet) and the ids of the approval cards in it.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct OpenChat {
    pub agent: Option<String>,
    pub approval_ids: Vec<String>,
}

impl OpenChat {
    /// The chat of pet `agent` with these approval cards waiting in it.
    pub fn of(agent: Option<String>, approvals: &[crate::models::Approval]) -> Self {
        Self { agent, approval_ids: approvals.iter().map(|a| a.id.clone()).collect() }
    }
}

/// The id prefix of the bubble that asks about a tool call (`BubbleBuilders.approvalID`).
const APPROVAL_BUBBLE: &str = "approval:";

/// Whether a bubble becomes a system notification while `open` is the chat on screen. A "chat" bubble of that pet and the approval bubble
/// of a card in that chat repeat what the person is looking at, so they get none. Everything else does, also another pet's bubble and any
/// bubble when no chat is open (window closed, minimized, or on another section). The ids compare without case, because the host writes
/// a card's id and its bubble's id with the same UUID formatting but a client must not rely on it.
pub fn open_chat_shows(bubble: &Bubble, open: Option<&OpenChat>) -> bool {
    let Some(open) = open else {
        return true;
    };
    if bubble.id == "chat" {
        return bubble.agent_id != open.agent;
    }
    match bubble.id.strip_prefix(APPROVAL_BUBBLE) {
        Some(card) => !open.approval_ids.iter().any(|id| id.eq_ignore_ascii_case(card)),
        None => true,
    }
}

/// The line a notification with buttons ends in where the system's notification shows none, so the person knows where to answer.
pub const ANSWER_IN_APP: &str = "Answer in IronPet";

/// The text of a bubble: its subtitle, body and lines, one per line, empty parts dropped. Not cut to a toast.
pub fn bubble_text(bubble: &Bubble) -> String {
    let mut parts: Vec<&str> = Vec::new();
    for text in [bubble.subtitle.as_deref(), bubble.body.as_deref()]
        .into_iter()
        .flatten()
        .chain(bubble.lines.iter().map(String::as_str))
    {
        let text = text.trim();
        if !text.is_empty() {
            parts.push(text);
        }
    }
    parts.join("\n")
}

/// A bubble becomes a notification that opens the chat. Its actions are buttons on every system. A system whose notification service
/// shows no buttons (a Linux service without "actions") drops them with `NotificationRequest::without_buttons`, which says where to answer.
pub fn request_for_bubble(bubble: &Bubble) -> NotificationRequest {
    request_for_bubble_on(bubble, true)
}

/// `request_for_bubble` with the buttons chosen by the caller. `request_for_bubble` passes `true` on every system, and `false` is the same request
/// with the answer-in-the-app hint, which `NotificationRequest::without_buttons` produces for a service that shows no buttons.
pub fn request_for_bubble_on(bubble: &Bubble, toast_buttons: bool) -> NotificationRequest {
    let target = if bubble.id.starts_with(TELEGRAM_BUBBLE) {
        Target::Integrations
    } else if bubble.notification_id.is_some() {
        Target::Notifications
    } else {
        Target::Chat
    };
    let mut body = shorten(&bubble_text(bubble));
    if !toast_buttons && !bubble.actions.is_empty() {
        if !body.is_empty() {
            body.push('\n');
        }
        body.push_str(ANSWER_IN_APP);
    }
    NotificationRequest {
        title: non_empty_or(bubble.title.trim(), "ironpet"),
        body,
        // A bubble that announces a stored notification opens it, as a click on the Mac's bubble does. Any other opens the chat.
        target,
        notification: bubble.notification_id.clone(),
        agent: bubble.agent_id.clone().filter(|_| target == Target::Chat),
        // The host lists actions only for the app on its own computer, so a list that is not empty is the permission to press them.
        buttons: if toast_buttons { bubble.actions.iter().map(|a| bubble_button(&bubble.id, a)).collect() } else { Vec::new() },
    }
}

pub(crate) fn bubble_button(bubble: &str, action: &BubbleAction) -> NotifyButton {
    NotifyButton {
        label: action.title.clone(),
        press: Press::Bubble { bubble: bubble.to_string(), action: action.id.clone() },
        style: ButtonStyle::parse(action.style.as_deref()),
    }
}

/// An automation that needs approval becomes a notification that opens the automations screen. `on_server_computer` is true when this
/// app runs on the server's own computer or the server says it has full control: the notification then has Approve and Reject, and says nothing about going to the host.
pub fn request_for_approval(automation: &Automation, on_server_computer: bool) -> NotificationRequest {
    let name = non_empty_or(automation.name.trim(), "An automation");
    let (body, buttons) = if on_server_computer {
        (
            format!("{name} waits for you to approve it."),
            vec![
                NotifyButton { label: "Approve".into(), press: Press::Approve(automation.id.clone()), style: ButtonStyle::Primary },
                NotifyButton { label: "Reject".into(), press: Press::Reject(automation.id.clone()), style: ButtonStyle::Destructive },
            ],
        )
    } else {
        (format!("{name} waits for you to approve it on the host."), Vec::new())
    };
    NotificationRequest {
        title: "Automation needs approval".into(),
        body: shorten(&body),
        target: Target::Automations,
        notification: None,
        agent: None,
        buttons,
    }
}

/// Escapes the three characters that start markup in a notification body.
pub fn escape_markup(text: &str) -> String {
    text.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;")
}

/// The body for a notification daemon. Many daemons render `<b>`, `<a href>` and `<img>` in the body, and an agent's text must not get a
/// link or image that way. The spec says a daemon that does not list "body-markup" shows the body as plain text, so the body is escaped
/// when the daemon lists it, or when the list is unknown (`None`).
pub fn body_for_daemon(body: &str, capabilities: Option<&[String]>) -> String {
    match capabilities {
        Some(caps) if !caps.iter().any(|c| c == "body-markup") => body.to_string(),
        _ => escape_markup(body),
    }
}

fn non_empty_or(text: &str, fallback: &str) -> String {
    if text.is_empty() { fallback } else { text }.to_string()
}

fn shorten(text: &str) -> String {
    if text.chars().count() <= MAX_BODY {
        return text.to_string();
    }
    let cut: String = text.chars().take(MAX_BODY - 1).collect();
    format!("{}…", cut.trim_end())
}

/// The ids already announced, so a bubble that the host lists again or an event that arrives twice shows one notification.
#[derive(Debug, Default)]
pub struct Announced {
    ids: VecDeque<String>,
}

const REMEMBERED: usize = 200;

impl Announced {
    pub fn new() -> Self {
        Self::default()
    }

    /// True the first time an id is seen. The oldest ids are forgotten after 200.
    pub fn first_time(&mut self, kind: &str, id: &str) -> bool {
        let key = format!("{kind}:{id}");
        if self.ids.contains(&key) {
            return false;
        }
        if self.ids.len() == REMEMBERED {
            self.ids.pop_front();
        }
        self.ids.push_back(key);
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn bubble() -> Bubble {
        Bubble {
            id: "b1".into(),
            title: "Build finished".into(),
            subtitle: Some("ironpet".into()),
            body: Some("All 412 tests passed.".into()),
            lines: vec!["main".into(), "  ".into(), "2 min ago".into()],
            notification_id: None,
            agent_id: None,
            actions: Vec::new(),
        }
    }

    fn action(id: &str, title: &str) -> BubbleAction {
        BubbleAction { id: id.into(), title: title.into(), style: None }
    }

    fn waiting() -> Automation {
        Automation {
            id: "a5".into(),
            name: "Watch the release PR".into(),
            enabled: true,
            trigger: "every 10 minutes".into(),
            next_run: None,
            last_run: None,
            approval: Some("pending".into()),
            action: "shell".into(),
            created_by: "remote:phone".into(),
            device: None,
            device_name: None,
        }
    }

    const CARD: &str = "6F1B2C3D-0A4E-4B7C-9D21-8E5F7A6B1C90";

    fn chat_of(agent: Option<&str>) -> OpenChat {
        OpenChat { agent: agent.map(Into::into), approval_ids: vec![CARD.into()] }
    }

    fn named(id: &str, agent: Option<&str>) -> Bubble {
        Bubble { id: id.into(), agent_id: agent.map(Into::into), ..bubble() }
    }

    #[test]
    fn an_open_chat_lists_the_ids_of_its_cards() {
        let cards = [crate::models::Approval { id: CARD.into(), title: "Run this command?".into(), detail: "ls".into() }];
        assert_eq!(OpenChat::of(Some("bunny".into()), &cards), OpenChat { agent: Some("bunny".into()), approval_ids: vec![CARD.into()] });
    }

    #[test]
    fn a_card_id_as_the_host_writes_it_matches_the_bubble_id() {
        // The host encodes a card's `UUID` as `uuidString` (upper case) in the chat body and in the bubble id "approval:<uuid>".
        let card: crate::models::Approval =
            serde_json::from_str(&format!(r#"{{"id":"{CARD}","title":"Run this command?","detail":"ls"}}"#)).unwrap();
        let open = OpenChat::of(None, &[card]);
        assert!(!open_chat_shows(&named(&format!("approval:{CARD}"), None), Some(&open)));
    }

    #[test]
    fn nothing_is_held_without_an_open_chat() {
        for id in ["chat", "say", &format!("approval:{CARD}"), "automation:water"] {
            assert!(open_chat_shows(&named(id, None), None), "{id}");
        }
    }

    #[test]
    fn the_open_chats_own_bubble_gets_no_notification() {
        assert!(!open_chat_shows(&named("chat", None), Some(&chat_of(None))));
        assert!(!open_chat_shows(&named("chat", Some("bunny")), Some(&chat_of(Some("bunny")))));
    }

    #[test]
    fn another_pets_chat_bubble_still_notifies() {
        assert!(open_chat_shows(&named("chat", Some("bunny")), Some(&chat_of(None))));
        assert!(open_chat_shows(&named("chat", None), Some(&chat_of(Some("bunny")))));
    }

    #[test]
    fn an_approval_in_the_open_chat_is_held_and_any_other_is_not() {
        let open = chat_of(None);
        assert!(!open_chat_shows(&named(&format!("approval:{CARD}"), None), Some(&open)));
        assert!(!open_chat_shows(&named(&format!("approval:{}", CARD.to_lowercase()), None), Some(&open)));
        // A background permission is also "approval:" but is no card of this chat.
        assert!(open_chat_shows(&named("approval:0A0A0A0A-0000-4000-8000-000000000000", None), Some(&open)));
        assert!(open_chat_shows(&named(&format!("approval:{CARD}"), None), Some(&OpenChat { agent: None, approval_ids: vec![] })));
    }

    #[test]
    fn any_other_bubble_notifies_while_a_chat_is_open() {
        let open = chat_of(None);
        for id in ["say", "automation:water", "remote-pairing:p1", "telegram:7", "alert:disk", "digest"] {
            assert!(open_chat_shows(&named(id, None), Some(&open)), "{id}");
        }
    }

    #[test]
    fn a_bubble_with_actions_becomes_buttons_that_press_it() {
        let pairing = Bubble { id: "remote-pairing:p1".into(), actions: vec![action("x1", "Allow"), action("x2", "Deny")], ..bubble() };
        let request = request_for_bubble_on(&pairing, true);
        assert_eq!(request.buttons.iter().map(|b| b.label.as_str()).collect::<Vec<_>>(), ["Allow", "Deny"]);
        let click = request.button_click(1).unwrap();
        assert_eq!(click.press, Some(Press::Bubble { bubble: "remote-pairing:p1".into(), action: "x2".into() }));
        assert_eq!(request.button_click(2), None);
        assert_eq!(request.click().press, None, "a click on the body presses nothing");
    }

    #[test]
    fn a_toast_argument_picks_the_button_or_falls_back_to_the_window() {
        let request = request_for_bubble_on(&Bubble { id: "remote-pairing:p1".into(), actions: vec![action("x1", "Allow"), action("x2", "Deny")], ..bubble() }, true);
        let allow = request.click_for(Some(&NotificationRequest::button_argument(0)));
        assert_eq!(allow.press, Some(Press::Bubble { bubble: "remote-pairing:p1".into(), action: "x1".into() }));
        for argument in [None, Some("button:9"), Some("junk"), Some("")] {
            assert_eq!(request.click_for(argument).press, None, "{argument:?}");
        }
    }

    #[test]
    fn without_toast_buttons_a_bubble_with_actions_says_where_to_answer() {
        let pairing = Bubble { id: "remote-pairing:p1".into(), actions: vec![action("x1", "Allow"), action("x2", "Deny")], ..bubble() };
        let request = request_for_bubble_on(&pairing, false);
        assert!(request.buttons.is_empty());
        assert!(request.body.ends_with("\nAnswer in IronPet"), "{}", request.body);
        // The hint survives a long body.
        let long = Bubble { body: Some("x".repeat(1000)), ..pairing.clone() };
        assert!(request_for_bubble_on(&long, false).body.ends_with("…\nAnswer in IronPet"));
        // A bubble with no actions has nothing to answer, and one with no text still says it.
        assert_eq!(request_for_bubble_on(&bubble(), false).body, request_for_bubble_on(&bubble(), true).body);
        let bare = Bubble { subtitle: None, body: None, lines: vec![], ..pairing };
        assert_eq!(request_for_bubble_on(&bare, false).body, "Answer in IronPet");
    }

    #[test]
    fn with_toast_buttons_the_text_is_unchanged() {
        let pairing = Bubble { id: "remote-pairing:p1".into(), actions: vec![action("x1", "Allow")], ..bubble() };
        assert!(!request_for_bubble_on(&pairing, true).body.contains("Answer in IronPet"));
    }

    #[test]
    fn a_bubble_with_actions_has_buttons_on_every_system() {
        let pairing = Bubble { id: "remote-pairing:p1".into(), actions: vec![action("x1", "Allow"), action("x2", "Deny")], ..bubble() };
        let request = request_for_bubble(&pairing);
        assert_eq!(request.buttons.len(), 2);
        assert!(!request.body.contains("Answer in IronPet"));
    }

    #[test]
    fn without_buttons_drops_them_and_says_where_to_answer() {
        let request = request_for_approval(&waiting(), true);
        let plain = request.without_buttons();
        assert!(plain.buttons.is_empty());
        assert_eq!(plain.body, format!("{}\nAnswer in IronPet", request.body));
        assert_eq!((plain.title.as_str(), plain.target), (request.title.as_str(), request.target));
        let bare = NotificationRequest { body: String::new(), ..request.clone() };
        assert_eq!(bare.without_buttons().body, "Answer in IronPet");
        let elsewhere = request_for_approval(&waiting(), false);
        assert_eq!(elsewhere.without_buttons(), elsewhere, "no buttons, nothing to say");
    }

    #[test]
    fn actions_list_the_buttons_with_the_ids_click_for_reads() {
        let request = request_for_approval(&waiting(), true);
        assert_eq!(request.actions(), [("button:0".to_string(), "Approve".to_string()), ("button:1".to_string(), "Reject".to_string())]);
        assert!(request_for_approval(&waiting(), false).actions().is_empty());
    }

    #[test]
    fn a_response_becomes_the_click_of_the_body_or_of_a_button() {
        let request = request_for_approval(&waiting(), true);
        assert_eq!(request.click_for_response(&Response::Default), Some(request.click()));
        assert_eq!(request.click_for_response(&Response::Action("button:1".into())).and_then(|c| c.press), Some(Press::Reject("a5".into())));
        assert_eq!(request.click_for_response(&Response::Action(DEFAULT_ACTION.into())), Some(request.click()));
        assert_eq!(request.click_for_response(&Response::Action("junk".into())), Some(request.click()));
        assert_eq!(request.click_for_response(&Response::Closed), None);
        let chat = request_for_bubble(&Bubble { agent_id: Some("bunny".into()), ..bubble() });
        let click = chat.click_for_response(&Response::Default).unwrap();
        assert_eq!((click.target, click.agent.as_deref(), click.press), (Target::Chat, Some("bunny"), None));
    }

    #[test]
    fn markup_in_a_body_is_escaped() {
        assert_eq!(escape_markup("<a href=\"x\">a & b</a>"), "&lt;a href=\"x\"&gt;a &amp; b&lt;/a&gt;");
    }

    #[test]
    fn the_body_is_escaped_when_the_daemon_reads_markup_or_is_unknown_and_not_otherwise() {
        let markup = vec!["actions".to_string(), "body-markup".to_string()];
        let plain = vec!["actions".to_string()];
        assert_eq!(body_for_daemon("<b>x</b>", Some(&markup)), "&lt;b&gt;x&lt;/b&gt;");
        assert_eq!(body_for_daemon("<b>x</b>", None), "&lt;b&gt;x&lt;/b&gt;");
        assert_eq!(body_for_daemon("<b>x</b>", Some(&plain)), "<b>x</b>");
    }

    #[test]
    fn a_bubble_the_host_lists_without_actions_has_no_buttons() {
        assert!(request_for_bubble(&Bubble { id: "remote-pairing:p1".into(), ..bubble() }).buttons.is_empty());
    }

    #[test]
    fn an_approval_has_approve_and_reject_on_the_server_computer_or_when_the_server_says_full_control() {
        let here = request_for_approval(&waiting(), true);
        assert_eq!(here.buttons.iter().map(|b| b.press.clone()).collect::<Vec<_>>(), [Press::Approve("a5".into()), Press::Reject("a5".into())]);
        assert!(!here.body.contains("on the host"));
        let elsewhere = request_for_approval(&waiting(), false);
        assert!(elsewhere.buttons.is_empty());
        assert!(elsewhere.body.contains("on the host"));
    }

    #[test]
    fn a_chat_bubble_of_a_pet_carries_its_id_into_the_request_and_the_click() {
        let request = request_for_bubble(&Bubble { agent_id: Some("bunny".into()), ..bubble() });
        assert_eq!(request.agent.as_deref(), Some("bunny"));
        let click = request.click();
        assert_eq!((click.target, click.agent.as_deref()), (Target::Chat, Some("bunny")));
        assert_eq!(request_for_bubble(&bubble()).agent, None);
    }

    #[test]
    fn a_bubble_that_does_not_open_the_chat_carries_no_pet() {
        let telegram = Bubble { id: "telegram:1".into(), agent_id: Some("bunny".into()), ..bubble() };
        assert_eq!(request_for_bubble(&telegram).agent, None);
        let stored = Bubble { notification_id: Some("n".into()), agent_id: Some("bunny".into()), ..bubble() };
        let request = request_for_bubble(&stored);
        assert_eq!((request.target, request.agent), (Target::Notifications, None));
    }

    #[test]
    fn a_bubble_parses_with_and_without_an_agent_id() {
        let with: Bubble = serde_json::from_str(r#"{"id":"chat","title":"t","agent_id":"bunny"}"#).unwrap();
        assert_eq!(with.agent_id.as_deref(), Some("bunny"));
        let without: Bubble = serde_json::from_str(r#"{"id":"chat","title":"t"}"#).unwrap();
        assert_eq!(without.agent_id, None);
    }

    #[test]
    fn a_telegram_pairing_bubble_opens_the_integrations_settings() {
        let request = request_for_bubble(&Bubble { id: "telegram:77".into(), title: "Telegram user Ann (@ann, id 77) wants to connect".into(), ..bubble() });
        assert_eq!(request.target, Target::Integrations);
        assert_eq!(request.notification, None);
        assert_eq!(request_for_bubble(&bubble()).target, Target::Chat);
    }

    #[test]
    fn only_two_events_announce_something() {
        assert_eq!(
            announcement_for_event("bubble.shown", Some("b1")),
            Some(Announcement::Bubble("b1".into()))
        );
        assert_eq!(
            announcement_for_event("automation.needsApproval", Some("a1")),
            Some(Announcement::NeedsApproval("a1".into()))
        );
        for kind in [
            "bubble.dismissed",
            "chat.item",
            "notifications.changed",
            "automations.changed",
        ] {
            assert_eq!(announcement_for_event(kind, Some("x")), None, "{kind}");
        }
        assert_eq!(announcement_for_event("bubble.shown", None), None);
        assert_eq!(announcement_for_event("bubble.shown", Some("")), None);
    }

    #[test]
    fn a_bubble_becomes_a_notification_that_opens_the_chat() {
        let request = request_for_bubble(&bubble());
        assert_eq!(request.title, "Build finished");
        assert_eq!(
            request.body,
            "ironpet\nAll 412 tests passed.\nmain\n2 min ago"
        );
        assert_eq!(request.target, Target::Chat);
    }

    #[test]
    fn a_bubble_that_announces_a_notification_opens_it() {
        let request = request_for_bubble(&Bubble { notification_id: Some("n-1".into()), ..bubble() });
        assert_eq!((request.target, request.notification.as_deref()), (Target::Notifications, Some("n-1")));
        assert_eq!(request_for_bubble(&bubble()).notification, None);
        let parsed: Bubble = serde_json::from_str(r#"{"id":"b","title":"t","notification_id":"n-2"}"#).unwrap();
        assert_eq!(parsed.notification_id.as_deref(), Some("n-2"));
    }

    #[test]
    fn a_bubble_without_a_title_or_text_still_notifies() {
        let request = request_for_bubble(&Bubble {
            id: "b".into(),
            title: " ".into(),
            subtitle: None,
            body: None,
            lines: vec![],
            notification_id: None,
            agent_id: None,
            actions: Vec::new(),
        });
        assert_eq!(request.title, "ironpet");
        assert_eq!(request.body, "");
    }

    #[test]
    fn a_long_body_is_cut_to_a_toast() {
        let mut long = bubble();
        long.body = Some("x".repeat(1000));
        let body = request_for_bubble(&long).body;
        assert_eq!(body.chars().count(), 240);
        assert!(body.ends_with('…'));
    }

    #[test]
    fn an_approval_opens_the_automations_screen() {
        let request = request_for_approval(&Automation {
            id: "a1".into(),
            name: "Watch PRs".into(),
            enabled: true,
            trigger: String::new(),
            next_run: None,
            last_run: None,
            approval: Some("pending".into()),
            action: String::new(),
            created_by: String::new(),
            device: None,
            device_name: None,
        }, false);
        assert_eq!(request.title, "Automation needs approval");
        assert_eq!(
            request.body,
            "Watch PRs waits for you to approve it on the host."
        );
        assert_eq!(request.target, Target::Automations);
    }

    #[test]
    fn an_id_notifies_once() {
        let mut announced = Announced::new();
        assert!(announced.first_time("bubble", "b1"));
        assert!(!announced.first_time("bubble", "b1"));
        assert!(
            announced.first_time("approval", "b1"),
            "the kind is part of the key"
        );
        for n in 0..REMEMBERED {
            announced.first_time("bubble", &format!("n{n}"));
        }
        assert!(
            announced.first_time("bubble", "b1"),
            "the oldest id is forgotten after 200 others"
        );
    }
}
