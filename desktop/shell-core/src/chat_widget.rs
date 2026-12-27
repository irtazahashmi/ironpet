//! The widget an assistant message can carry: a view the Mac made with a script, saved on the message. The desktop draws the tree
//! with the node renderer of the dashboards and never runs the script. A click goes to the host with the handler id and the revision
//! the person saw, and the host answers the widget as it is now. `docs/protocol.md` ("Chat widgets") has the wire shapes, and the
//! Mac's `ChatWidgetCard` is the reference. No GUI code, so a test can drive it.

use serde::{Deserialize, Deserializer};
use serde_json::{json, Value};

use crate::client::{Client, ClientError};
use crate::dashboards::{ControlState, Effect, Node, Outgoing, SendQueue, MAX_VALUE_LENGTH};

/// The `widget` of an assistant item: the view, an optional title for the card, and the revision the host counts up on each click
/// that changed it.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
pub struct ChatWidget {
    pub tree: Node,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub revision: i64,
}

/// `widget` of an item. A value that does not decode becomes `None`, so the message keeps its text and the chat read never fails.
pub fn lenient<'de, D>(deserializer: D) -> Result<Option<ChatWidget>, D::Error>
where
    D: Deserializer<'de>,
{
    let value = Option::<Value>::deserialize(deserializer)?;
    Ok(value.and_then(|v| serde_json::from_value(v).ok()))
}

/// What a click on a widget answered: the widget as it is now, what the client does itself, and why the click did nothing.
#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct ChatWidgetClick {
    pub widget: ChatWidget,
    #[serde(default, deserialize_with = "effects")]
    pub effects: Vec<Effect>,
    #[serde(default)]
    pub problem: Option<String>,
}

/// An effect that does not decode is dropped.
fn effects<'de, D>(deserializer: D) -> Result<Vec<Effect>, D::Error>
where
    D: Deserializer<'de>,
{
    let value = Option::<Value>::deserialize(deserializer)?;
    let Some(Value::Array(list)) = value else { return Ok(Vec::new()) };
    Ok(list.into_iter().filter_map(|e| serde_json::from_value(e).ok()).collect())
}

/// `POST /v1/chat/threads/:id/items/:item/widget/click`: the handler, the text or `true`/`false` of a control, and the revision drawn.
pub fn click_body(handler: &str, value: Option<&str>, revision: i64) -> Value {
    let mut body = json!({ "handler": handler, "revision": revision });
    if let Some(value) = value {
        body["value"] = json!(value.chars().take(MAX_VALUE_LENGTH).collect::<String>());
    }
    body
}

impl Client {
    /// `POST /v1/chat/threads/:thread/items/:item/widget/click`. `agent` is the pet whose chat holds the thread.
    pub fn chat_widget_click(
        &self,
        thread: &str,
        item: &str,
        handler: &str,
        value: Option<&str>,
        revision: i64,
        agent: Option<&str>,
    ) -> Result<ChatWidgetClick, ClientError> {
        let path = format!(
            "/v1/chat/threads/{}/items/{}/widget/click",
            crate::client::path_segment(thread),
            crate::client::path_segment(item)
        );
        let path = match agent {
            Some(id) => format!("{path}?agentId={}", crate::client::path_segment(id)),
            None => path,
        };
        self.post(&path, click_body(handler, value, revision))
    }
}

/// The address of an `open` effect, when it is one the desktop opens: http or https. Anything else is dropped.
pub fn link_to_open(effect: &Effect) -> Option<&str> {
    let url = effect.value.as_deref()?;
    let lower = url.to_ascii_lowercase();
    let ok = ["http://", "https://"].iter().any(|scheme| lower.starts_with(scheme) && lower.len() > scheme.len());
    (effect.kind == "open" && ok).then_some(url)
}

/// The agent's tools that show a widget. The host names them with the `mcp__ironpet__` prefix, and a client of another agent may not.
pub fn is_widget_tool(name: &str) -> bool {
    let bare = name.strip_prefix("mcp__ironpet__").unwrap_or(name);
    matches!(bare, "chat_widget_show" | "chat_widget_guide")
}

/// One widget on screen: the saved tree, what the person set on its controls and the clicks that wait to go to the host.
#[derive(Debug, Clone)]
pub struct WidgetModel {
    widget: ChatWidget,
    pub controls: ControlState,
    pub queue: SendQueue,
    /// Why the last click did nothing, in the host's words.
    pub problem: Option<String>,
}

impl WidgetModel {
    pub fn new(widget: ChatWidget) -> Self {
        let mut controls = ControlState::default();
        controls.apply(&widget.tree);
        Self { widget, controls, queue: SendQueue::default(), problem: None }
    }

    pub fn widget(&self) -> &ChatWidget {
        &self.widget
    }

    /// The widget of a snapshot. It replaces the one shown when its revision is newer, so a snapshot read before an answer never
    /// puts an older tree back.
    pub fn sync(&mut self, incoming: &ChatWidget) {
        if incoming.revision > self.widget.revision {
            self.set(incoming.clone());
            self.problem = None;
        }
    }

    fn set(&mut self, widget: ChatWidget) {
        self.controls.apply(&widget.tree);
        self.widget = widget;
    }

    /// Queues what the person did.
    pub fn send(&mut self, event: Outgoing) {
        self.queue.push(event);
    }

    /// The next event to send with the revision on screen now. None while a send runs or nothing waits.
    pub fn take_next(&mut self) -> Option<(Outgoing, i64)> {
        let event = self.queue.take_next()?;
        Some((event, self.widget.revision))
    }

    /// The answer to the send `take_next` handed out. Returns the links to open.
    pub fn apply_click(&mut self, result: Result<ChatWidgetClick, String>) -> Vec<String> {
        self.queue.finished();
        match result {
            Ok(answer) => {
                // An answer older than the widget shown changes nothing.
                if answer.widget.revision >= self.widget.revision {
                    self.set(answer.widget);
                }
                self.problem = answer.problem;
                answer.effects.iter().filter_map(link_to_open).map(str::to_string).collect()
            }
            Err(e) => {
                self.problem = Some(e);
                Vec::new()
            }
        }
    }

    /// Remembers what the person set on a control at once.
    pub fn set_control(&mut self, path: &str, value: &str) {
        self.controls.set(path, value);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::ChatItem;

    fn tree() -> Value {
        json!({ "type": "column", "children": [{ "type": "text", "text": "Hi" }, { "type": "textfield", "value": "a", "action": "typed" }] })
    }

    fn widget(revision: i64) -> ChatWidget {
        serde_json::from_value(json!({ "tree": tree(), "title": "Weather", "revision": revision })).unwrap()
    }

    #[test]
    fn an_item_with_a_widget_decodes_it() {
        let item: ChatItem =
            serde_json::from_value(json!({ "id": "a", "kind": "assistant", "text": "Rain", "widget": { "tree": tree(), "title": "Weather", "revision": 2 } }))
                .unwrap();
        let widget = item.widget.expect("a widget");
        assert_eq!(widget.title.as_deref(), Some("Weather"));
        assert_eq!(widget.revision, 2);
        assert_eq!(widget.tree.children.len(), 2);
    }

    #[test]
    fn an_item_without_a_widget_has_none() {
        let item: ChatItem = serde_json::from_value(json!({ "id": "a", "kind": "assistant", "text": "Rain" })).unwrap();
        assert!(item.widget.is_none());
    }

    #[test]
    fn a_widget_that_does_not_decode_leaves_the_text_to_show() {
        for bad in [json!("x"), json!({ "title": "no tree", "revision": 1 }), json!({ "tree": 5, "revision": 1 }), json!({ "tree": tree(), "revision": "one" })] {
            let item: ChatItem = serde_json::from_value(json!({ "id": "a", "kind": "assistant", "text": "Rain", "widget": bad })).unwrap();
            assert!(item.widget.is_none(), "{bad}");
            assert_eq!(item.text.as_deref(), Some("Rain"));
        }
    }

    #[test]
    fn a_widget_without_a_revision_starts_at_zero() {
        let item: ChatItem = serde_json::from_value(json!({ "id": "a", "kind": "assistant", "widget": { "tree": tree() } })).unwrap();
        assert_eq!(item.widget.map(|w| w.revision), Some(0));
    }

    #[test]
    fn the_click_body_has_the_handler_the_revision_and_a_value_only_when_there_is_one() {
        assert_eq!(click_body("go", None, 3), json!({ "handler": "go", "revision": 3 }));
        assert_eq!(click_body("typed", Some("abc"), 0), json!({ "handler": "typed", "value": "abc", "revision": 0 }));
        let long = "x".repeat(MAX_VALUE_LENGTH + 5);
        assert_eq!(click_body("typed", Some(&long), 1)["value"].as_str().map(|v| v.chars().count()), Some(MAX_VALUE_LENGTH));
    }

    #[test]
    fn the_click_body_goes_to_the_thread_item_route() {
        let fake = crate::client::fake::serve(vec![(
            200,
            r#"{"widget":{"tree":{"type":"text","text":"x"},"revision":4},"effects":[{"kind":"open","value":"https://example.com"}],"problem":"slow"}"#,
        )]);
        let client = Client::new(&fake.url, Some("token".into()));
        let answer = client.chat_widget_click("t1", "i1", "go", Some("v"), 3, Some("pet-2")).unwrap();
        let seen = fake.seen.lock().unwrap();
        assert!(seen[0].line.starts_with("POST /v1/chat/threads/t1/items/i1/widget/click?agentId=pet-2 "), "{}", seen[0].line);
        let body: Value = serde_json::from_str(&seen[0].body).unwrap();
        assert_eq!(body, json!({ "handler": "go", "value": "v", "revision": 3 }));
        assert_eq!(answer.widget.revision, 4);
        assert_eq!(answer.problem.as_deref(), Some("slow"));
        assert_eq!(answer.effects.len(), 1);
    }

    #[test]
    fn only_an_http_or_https_link_opens() {
        let effect = |kind: &str, value: &str| Effect { kind: kind.into(), value: Some(value.into()) };
        assert_eq!(link_to_open(&effect("open", "https://example.com/a")), Some("https://example.com/a"));
        assert_eq!(link_to_open(&effect("open", "HTTP://example.com")), Some("HTTP://example.com"));
        assert_eq!(link_to_open(&effect("open", "file:///etc/passwd")), None);
        assert_eq!(link_to_open(&effect("open", "javascript:alert(1)")), None);
        assert_eq!(link_to_open(&effect("open", "https://")), None);
        assert_eq!(link_to_open(&effect("chat", "https://example.com")), None);
    }

    #[test]
    fn the_widget_tools_are_found_with_and_without_the_prefix() {
        assert!(is_widget_tool("chat_widget_show"));
        assert!(is_widget_tool("mcp__ironpet__chat_widget_show"));
        assert!(is_widget_tool("mcp__ironpet__chat_widget_guide"));
        assert!(!is_widget_tool("Bash"));
        assert!(!is_widget_tool("mcp__ironpet__other"));
    }

    #[test]
    fn an_answer_replaces_the_widget_and_shows_its_problem() {
        let mut model = WidgetModel::new(widget(1));
        model.send(Outgoing::click("go"));
        let (event, revision) = model.take_next().unwrap();
        assert_eq!((event.handler.as_str(), revision), ("go", 1));
        let answer = ChatWidgetClick {
            widget: ChatWidget { revision: 2, title: Some("Now".into()), ..widget(2) },
            effects: vec![Effect { kind: "open".into(), value: Some("https://example.com".into()) }, Effect { kind: "open".into(), value: Some("file:///x".into()) }],
            problem: Some("the widget changed; try again".into()),
        };
        let links = model.apply_click(Ok(answer));
        assert_eq!(links, vec!["https://example.com".to_string()]);
        assert_eq!(model.widget().revision, 2);
        assert_eq!(model.widget().title.as_deref(), Some("Now"));
        assert_eq!(model.problem.as_deref(), Some("the widget changed; try again"));
        assert!(!model.queue.busy());
    }

    #[test]
    fn a_failed_click_keeps_the_widget_and_says_why() {
        let mut model = WidgetModel::new(widget(1));
        model.send(Outgoing::click("go"));
        model.take_next().unwrap();
        assert!(model.apply_click(Err("no connection".into())).is_empty());
        assert_eq!(model.widget().revision, 1);
        assert_eq!(model.problem.as_deref(), Some("no connection"));
    }

    #[test]
    fn a_snapshot_with_an_older_or_equal_revision_does_not_replace_the_widget() {
        let mut model = WidgetModel::new(widget(3));
        model.problem = Some("x".into());
        model.sync(&widget(2));
        model.sync(&widget(3));
        assert_eq!(model.widget().revision, 3);
        assert_eq!(model.problem.as_deref(), Some("x"));
        model.sync(&widget(4));
        assert_eq!(model.widget().revision, 4);
        assert_eq!(model.problem, None);
    }

    #[test]
    fn fast_typing_sends_every_character_in_order_and_each_click_names_the_revision_drawn() {
        let mut model = WidgetModel::new(widget(5));
        model.send(Outgoing::change("typed", "a"));
        let (first, revision) = model.take_next().unwrap();
        // The two later changes of one handler that wait behind the send collapse into the newest.
        model.send(Outgoing::change("typed", "ab"));
        model.send(Outgoing::change("typed", "abc"));
        assert_eq!((first.value.as_deref(), revision), (Some("a"), 5));
        assert!(model.take_next().is_none(), "one send at a time");
        model.apply_click(Ok(ChatWidgetClick { widget: widget(6), effects: vec![], problem: None }));
        let (second, revision) = model.take_next().unwrap();
        assert_eq!((second.value.as_deref(), revision), (Some("abc"), 6));
    }

    #[test]
    fn a_control_the_person_set_survives_until_the_widget_sends_a_new_value() {
        let mut model = WidgetModel::new(widget(1));
        model.set_control("0.1", "typed");
        let node = model.widget().tree.children[1].clone();
        assert_eq!(model.controls.value("0.1", &node), "typed");
    }
}
