//! The chat window's state. It holds no I/O: the shell calls `begin_send`, runs the request, and reports back, and it feeds every
//! snapshot the host sends into `apply_snapshot`.

use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::models::{Approval, ChatItem, ChatSnapshot, RuntimeOffer, SendResult};

/// A message the person typed that the host has not yet shown back as a chat item.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Pending {
    pub client_id: String,
    pub text: String,
    /// The error of the last attempt, when it failed. A failed message can be sent again with `retry`.
    pub error: Option<String>,
}

/// What the shell must send.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Outgoing {
    pub client_id: String,
    pub text: String,
}

#[derive(Debug, Default)]
pub struct ChatModel {
    items: Vec<ChatItem>,
    pending: Vec<Pending>,
    running: bool,
    activity: Option<String>,
    notice: Option<String>,
    runtime: Option<RuntimeOffer>,
    approvals: Vec<Approval>,
    agent_name: Option<String>,
    cursor: Option<(i64, String)>,
}

impl ChatModel {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn items(&self) -> &[ChatItem] {
        &self.items
    }

    pub fn pending(&self) -> &[Pending] {
        &self.pending
    }

    /// True while the agent works on a turn.
    pub fn running(&self) -> bool {
        self.running
    }

    pub fn activity(&self) -> Option<&str> {
        self.activity.as_deref()
    }

    /// The Bun download the chat waits for.
    pub fn runtime(&self) -> Option<&RuntimeOffer> {
        self.runtime.as_ref()
    }

    /// Something only the host can do, such as signing in the agent.
    pub fn notice(&self) -> Option<&str> {
        self.notice.as_deref()
    }

    /// Tool calls that wait for Allow or Deny.
    pub fn approvals(&self) -> &[Approval] {
        &self.approvals
    }

    /// The name of the agent the chat uses, for the header.
    pub fn agent_name(&self) -> Option<&str> {
        self.agent_name.as_deref()
    }

    /// `after` and `epoch` for the next read, so the host sends only what changed.
    pub fn cursor(&self) -> Option<(i64, &str)> {
        self.cursor
            .as_ref()
            .map(|(seq, epoch)| (*seq, epoch.as_str()))
    }

    /// The error to show above the composer: the first failed message's.
    pub fn error(&self) -> Option<&str> {
        self.pending.iter().find_map(|p| p.error.as_deref())
    }

    /// Takes the composer text. An empty text, or one sent while an earlier one is still on its way, returns `None`.
    pub fn begin_send(&mut self, text: &str, client_id: String) -> Option<Outgoing> {
        let text = text.trim();
        // Only a message still on its way blocks the composer. A sent one the host has not echoed yet (it may have changed the
        // text) must not lock the composer for good.
        if text.is_empty()
            || self
                .pending
                .iter()
                .any(|p| p.error.is_none() && !p.client_id.starts_with("sent:"))
        {
            return None;
        }
        // A failed or already sent message is dropped when a new one starts, so the transcript shows one attempt at a time.
        self.pending.clear();
        self.pending.push(Pending {
            client_id: client_id.clone(),
            text: text.to_string(),
            error: None,
        });
        Some(Outgoing {
            client_id,
            text: text.to_string(),
        })
    }

    /// Sends a failed message again with the same client id, so the host creates one message even if the first try arrived.
    pub fn retry(&mut self, client_id: &str) -> Option<Outgoing> {
        let p = self
            .pending
            .iter_mut()
            .find(|p| p.client_id == client_id && p.error.is_some())?;
        p.error = None;
        Some(Outgoing {
            client_id: p.client_id.clone(),
            text: p.text.clone(),
        })
    }

    /// The host answered the send. The message shows up as a chat item in the next snapshot.
    pub fn send_finished(&mut self, client_id: &str, result: Result<SendResult, String>) {
        match result {
            Ok(r) if r.outcome == "ignored" => {
                if let Some(p) = self.pending.iter_mut().find(|p| p.client_id == client_id) {
                    p.error = Some("The host ignored the message.".to_string());
                }
            }
            Ok(r) => {
                // If the snapshot with the item arrived first the pending entry is already gone.
                if let Some(id) = r.item_id {
                    if self.items.iter().any(|i| i.id == id) {
                        self.pending.retain(|p| p.client_id != client_id);
                        return;
                    }
                }
                // Keep the entry until the item arrives, so the text stays visible meanwhile.
                self.mark_sent(client_id);
            }
            Err(message) => {
                if let Some(p) = self.pending.iter_mut().find(|p| p.client_id == client_id) {
                    p.error = Some(message);
                }
            }
        }
    }

    fn mark_sent(&mut self, client_id: &str) {
        // A sent message is no longer "on its way" for `begin_send`, but it has no error either. Use an empty marker: `sent`
        // entries are dropped as soon as a user item with the same text arrives.
        if let Some(p) = self.pending.iter_mut().find(|p| p.client_id == client_id) {
            p.client_id = format!("sent:{}", p.client_id);
        }
    }

    /// Merges a read of `GET /v1/chat/current`. A delta changes the items it names, any other read replaces them.
    pub fn apply_snapshot(&mut self, snapshot: ChatSnapshot) {
        if snapshot.delta && !snapshot.reset {
            for item in snapshot.items {
                match self.items.iter_mut().find(|i| i.id == item.id) {
                    Some(existing) => *existing = item,
                    None => self.items.push(item),
                }
            }
        } else {
            self.items = snapshot.items;
        }
        // The host's own order is finer than arrival order. Items without one keep their place after those with one.
        self.items.sort_by_key(|i| i.order.unwrap_or(i64::MAX));
        self.running = snapshot.running;
        self.activity = snapshot.activity;
        self.notice = snapshot.notice;
        self.runtime = snapshot.runtime;
        self.approvals = snapshot.approvals;
        if let Some(agent) = snapshot.agent {
            self.agent_name = Some(agent.name);
        }
        if let (Some(seq), Some(epoch)) = (snapshot.seq, snapshot.epoch) {
            self.cursor = Some((seq, epoch));
        }
        // A user item that matches a pending text is the host's copy of it.
        let items = &self.items;
        self.pending.retain(|p| {
            p.error.is_some()
                || !p.client_id.starts_with("sent:")
                || !items
                    .iter()
                    .rev()
                    .any(|i| i.kind == "user" && i.text.as_deref() == Some(p.text.as_str()))
        });
    }

    /// Forgets the cursor, so the next read is a full one. The shell does this when the event socket reports a resync.
    pub fn reset_cursor(&mut self) {
        self.cursor = None;
    }
}

static COUNTER: AtomicU64 = AtomicU64::new(0);

/// A fresh id for a message, in the shape of a UUID version 4 made from the clock, the process id and a counter. The host only
/// needs it to be unique per message.
pub fn new_client_id() -> String {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let n = COUNTER.fetch_add(1, Ordering::Relaxed) as u128;
    let mixed = nanos ^ (n << 96) ^ ((std::process::id() as u128) << 64);
    let h = format!(
        "{:032x}",
        mixed.wrapping_mul(0x9E37_79B9_7F4A_7C15_F39C_C060_5CED_C835)
    );
    format!(
        "{}-{}-4{}-a{}-{}",
        &h[0..8],
        &h[8..12],
        &h[13..16],
        &h[17..20],
        &h[20..32]
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn item(id: &str, kind: &str, order: i64, text: &str) -> ChatItem {
        ChatItem {
            id: id.into(),
            kind: kind.into(),
            order: Some(order),
            text: Some(text.into()),
            ..Default::default()
        }
    }

    fn snap(items: Vec<ChatItem>, running: bool, delta: bool, seq: i64) -> ChatSnapshot {
        ChatSnapshot {
            title: String::new(),
            state: if running { "running" } else { "idle" }.into(),
            running,
            activity: None,
            notice: None,
            runtime: None,
            agent: None,
            approvals: vec![],
            items,
            epoch: Some("e1".into()),
            seq: Some(seq),
            delta,
            reset: false,
        }
    }

    #[test]
    fn send_shows_the_text_until_the_host_echoes_it() {
        let mut m = ChatModel::new();
        let out = m.begin_send("  hello ", "c1".into()).unwrap();
        assert_eq!(
            out,
            Outgoing {
                client_id: "c1".into(),
                text: "hello".into()
            }
        );
        assert_eq!(m.pending().len(), 1);
        m.send_finished(
            "c1",
            Ok(SendResult {
                outcome: "started".into(),
                item_id: None,
            }),
        );
        assert_eq!(m.pending().len(), 1);
        assert_eq!(m.error(), None);
        m.apply_snapshot(snap(vec![item("u1", "user", 1, "hello")], true, false, 5));
        assert!(m.pending().is_empty());
        assert!(m.running());
    }

    #[test]
    fn empty_text_and_a_second_send_in_flight_are_refused() {
        let mut m = ChatModel::new();
        assert_eq!(m.begin_send("   ", "c0".into()), None);
        assert!(m.begin_send("a", "c1".into()).is_some());
        assert_eq!(m.begin_send("b", "c2".into()), None);
    }

    #[test]
    fn a_sent_message_the_host_never_echoed_does_not_block_the_next_one() {
        let mut m = ChatModel::new();
        m.begin_send("hello", "c1".into()).unwrap();
        m.send_finished(
            "c1",
            Ok(SendResult {
                outcome: "started".into(),
                item_id: None,
            }),
        );
        m.apply_snapshot(snap(
            vec![item("u1", "user", 1, "hello (edited by the host)")],
            true,
            false,
            5,
        ));
        assert_eq!(m.pending().len(), 1);
        assert!(m.begin_send("next", "c2".into()).is_some());
        assert_eq!(m.pending().len(), 1);
        assert_eq!(m.pending()[0].text, "next");
    }

    #[test]
    fn reply_streams_in_as_deltas_that_replace_the_same_item() {
        let mut m = ChatModel::new();
        m.apply_snapshot(snap(vec![item("u1", "user", 1, "hi")], true, false, 1));
        m.apply_snapshot(snap(vec![item("a1", "assistant", 2, "Hel")], true, true, 2));
        m.apply_snapshot(snap(
            vec![item("a1", "assistant", 2, "Hello there")],
            true,
            true,
            3,
        ));
        assert_eq!(m.items().len(), 2);
        assert_eq!(m.items()[1].text.as_deref(), Some("Hello there"));
        assert!(m.running());
        assert_eq!(m.cursor(), Some((3, "e1")));
        m.apply_snapshot(snap(
            vec![item("a1", "assistant", 2, "Hello there!")],
            false,
            true,
            4,
        ));
        assert!(!m.running());
    }

    #[test]
    fn a_non_delta_read_replaces_everything() {
        let mut m = ChatModel::new();
        m.apply_snapshot(snap(
            vec![item("a", "user", 1, "x"), item("b", "assistant", 2, "y")],
            false,
            false,
            1,
        ));
        m.apply_snapshot(snap(vec![item("c", "user", 1, "z")], false, false, 2));
        assert_eq!(m.items().len(), 1);
        assert_eq!(m.items()[0].id, "c");
    }

    #[test]
    fn a_failed_send_keeps_the_text_shows_the_error_and_retries_with_the_same_id() {
        let mut m = ChatModel::new();
        m.begin_send("hello", "c1".into()).unwrap();
        m.send_finished("c1", Err("cannot reach the host".into()));
        assert_eq!(m.error(), Some("cannot reach the host"));
        assert_eq!(m.pending()[0].text, "hello");
        let again = m.retry("c1").unwrap();
        assert_eq!(again.client_id, "c1");
        assert_eq!(m.error(), None);
    }

    #[test]
    fn a_new_message_replaces_a_failed_one() {
        let mut m = ChatModel::new();
        m.begin_send("one", "c1".into()).unwrap();
        m.send_finished("c1", Err("boom".into()));
        m.begin_send("two", "c2".into()).unwrap();
        assert_eq!(m.pending().len(), 1);
        assert_eq!(m.pending()[0].text, "two");
    }

    #[test]
    fn ignored_outcome_is_an_error() {
        let mut m = ChatModel::new();
        m.begin_send("x", "c1".into()).unwrap();
        m.send_finished(
            "c1",
            Ok(SendResult {
                outcome: "ignored".into(),
                item_id: None,
            }),
        );
        assert!(m.error().is_some());
    }

    #[test]
    fn client_ids_are_unique_and_uuid_shaped() {
        let a = new_client_id();
        let b = new_client_id();
        assert_ne!(a, b);
        assert_eq!(a.len(), 36);
        assert_eq!(a.matches('-').count(), 4);
    }

    #[test]
    fn a_snapshot_carries_the_waiting_approvals_and_the_agent_name() {
        let mut model = ChatModel::new();
        let mut first = snap(vec![], false, false, 1);
        first.approvals = vec![Approval { id: "ap1".into(), title: "Run this command?".into(), detail: "ls".into() }];
        first.agent = Some(crate::models::AgentChoice { id: "cursor".into(), name: "Ghost".into() });
        model.apply_snapshot(first);
        assert_eq!(model.approvals()[0].id, "ap1");
        assert_eq!(model.agent_name(), Some("Ghost"));
        // Answering clears the card, and a snapshot without an agent keeps the name.
        model.apply_snapshot(snap(vec![], false, false, 2));
        assert!(model.approvals().is_empty());
        assert_eq!(model.agent_name(), Some("Ghost"));
    }
}
