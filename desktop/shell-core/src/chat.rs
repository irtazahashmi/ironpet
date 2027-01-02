//! The chat window's state. It holds no I/O: the shell calls `begin_send`, runs the request, and reports back, and it feeds every
//! snapshot the host sends into `apply_snapshot`.

use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::background_work::BackgroundWork;
use crate::models::{Approval, ChatItem, Form, ChatSnapshot, RuntimeOffer, SendResult};

/// A message the person typed that the host has not yet shown back as a chat item.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Pending {
    pub client_id: String,
    pub text: String,
    /// The error of the last attempt, when it failed. A failed message can be sent again with `retry`.
    pub error: Option<String>,
    /// The uploads that go with it, by the id the host gave them, and the names to show.
    pub upload_ids: Vec<String>,
    pub files: Vec<String>,
    /// The message it answers, when the person quoted one.
    pub reply: Option<ReplyTo>,
    /// Said aloud in a spoken conversation, so the host answers briefly and reads the reply.
    pub spoken: bool,
}

impl Pending {
    /// What the transcript shows for it: the text, or the names of the files when there is no text.
    pub fn shown_text(&self) -> String {
        if self.text.is_empty() {
            self.files.join(", ")
        } else {
            self.text.clone()
        }
    }
}

/// What the shell must send.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Outgoing {
    pub client_id: String,
    pub text: String,
    /// The ids `POST /v1/uploads` answered for the files that go with the message.
    pub upload_ids: Vec<String>,
    /// The message this one answers, with the selected text when the person quoted only a part.
    pub reply: Option<ReplyTo>,
    /// Said aloud in a spoken conversation. The host marks the turn as spoken: its model, a brief reply, and the reply is read aloud.
    pub spoken: bool,
}

/// The host's `reply` of a sent message: the quoted message's id and, for a part of it, the selected text. The host takes the sender
/// and the whole text from its own copy of the message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReplyTo {
    pub item_id: String,
    pub selection_text: Option<String>,
}

impl ReplyTo {
    /// `{item_id, selection_text?}`, without `selection_text` when the whole message is quoted.
    pub fn json(&self) -> serde_json::Value {
        let mut object = serde_json::json!({ "item_id": self.item_id });
        if let Some(text) = self.selection_text.as_ref().filter(|t| !t.trim().is_empty()) {
            object["selection_text"] = serde_json::json!(text);
        }
        object
    }
}

/// A file the host holds for the next message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Attached {
    pub upload_id: String,
    pub name: String,
}

impl Outgoing {
    /// The body of `POST /v1/chat/current/messages`. `upload_ids` is left out when there are none, as the phone does.
    pub fn body(&self) -> serde_json::Value {
        let mut body = serde_json::json!({ "text": self.text, "client_id": self.client_id });
        if !self.upload_ids.is_empty() {
            body["upload_ids"] = serde_json::json!(self.upload_ids);
        }
        if let Some(reply) = &self.reply {
            body["reply"] = reply.json();
        }
        if self.spoken {
            body["spoken"] = serde_json::json!(true);
        }
        body
    }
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
    forms: Vec<Form>,
    agent_name: Option<String>,
    thread_id: Option<String>,
    cursor: Option<(i64, String)>,
    background: BackgroundWork,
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

    /// The questions of the agent that wait for an answer.
    pub fn forms(&self) -> &[Form] {
        &self.forms
    }

    /// How many questions of the agent wait for an answer.
    pub fn forms_waiting(&self) -> usize {
        self.forms.len()
    }

    /// The agents, shells, monitors, workflows and jobs that run for this chat.
    pub fn background(&self) -> &BackgroundWork {
        &self.background
    }

    /// The list opened: the failures in it count as seen.
    pub fn mark_background_seen(&mut self) {
        self.background.mark_seen();
    }

    /// The name of the agent the chat uses, for the header.
    pub fn agent_name(&self) -> Option<&str> {
        self.agent_name.as_deref()
    }

    /// The saved session the chat is, which a click on a widget names. None until the host says.
    pub fn thread_id(&self) -> Option<&str> {
        self.thread_id.as_deref()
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
        self.begin_send_with(text, client_id, Vec::new())
    }

    /// As `begin_send`, with files the host already holds. A message may be only files.
    pub fn begin_send_with(
        &mut self,
        text: &str,
        client_id: String,
        files: Vec<Attached>,
    ) -> Option<Outgoing> {
        self.begin_reply(text, client_id, files, None)
    }

    /// As `begin_send_with`, for a message that quotes another one.
    pub fn begin_reply(
        &mut self,
        text: &str,
        client_id: String,
        files: Vec<Attached>,
        reply: Option<ReplyTo>,
    ) -> Option<Outgoing> {
        self.begin_message(text, client_id, files, reply, false)
    }

    /// As `begin_reply`, for a message the person said aloud in a spoken conversation.
    pub fn begin_spoken(
        &mut self,
        text: &str,
        client_id: String,
        files: Vec<Attached>,
        reply: Option<ReplyTo>,
    ) -> Option<Outgoing> {
        self.begin_message(text, client_id, files, reply, true)
    }

    fn begin_message(
        &mut self,
        text: &str,
        client_id: String,
        files: Vec<Attached>,
        reply: Option<ReplyTo>,
        spoken: bool,
    ) -> Option<Outgoing> {
        let text = text.trim();
        // Only a message still on its way blocks the composer. A sent one the host has not echoed yet (it may have changed the
        // text) must not lock the composer for good.
        if (text.is_empty() && files.is_empty())
            || self
                .pending
                .iter()
                .any(|p| p.error.is_none() && !p.client_id.starts_with("sent:"))
        {
            return None;
        }
        // A failed or already sent message is dropped when a new one starts, so the transcript shows one attempt at a time.
        self.pending.clear();
        let upload_ids: Vec<String> = files.iter().map(|f| f.upload_id.clone()).collect();
        self.pending.push(Pending {
            client_id: client_id.clone(),
            text: text.to_string(),
            error: None,
            upload_ids: upload_ids.clone(),
            files: files.into_iter().map(|f| f.name).collect(),
            reply: reply.clone(),
            spoken,
        });
        Some(Outgoing {
            client_id,
            text: text.to_string(),
            upload_ids,
            reply,
            spoken,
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
            upload_ids: p.upload_ids.clone(),
            reply: p.reply.clone(),
            spoken: p.spoken,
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
        self.forms = snapshot.forms;
        // The host sends the whole list on a delta read too, and leaves it out when nothing runs.
        self.background.apply(snapshot.background);
        if let Some(agent) = snapshot.agent {
            self.agent_name = Some(agent.name);
        }
        if snapshot.thread_id.is_some() {
            self.thread_id = snapshot.thread_id;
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
                    .any(|i| i.kind == "user" && matches_pending(i.text.as_deref(), p))
        });
    }

    /// Forgets the cursor, so the next read is a full one. The shell does this when the event socket reports a resync.
    pub fn reset_cursor(&mut self) {
        self.cursor = None;
    }
}

/// The host's copy of a pending message: its text, or for a message of files only an empty text or the file names.
fn matches_pending(item_text: Option<&str>, pending: &Pending) -> bool {
    if pending.text.is_empty() {
        let text = item_text.unwrap_or("").trim();
        return text.is_empty() || text == pending.shown_text();
    }
    item_text == Some(pending.text.as_str())
}

/// The most one upload may carry: the host's limit for `POST /v1/uploads`.
pub const MAX_UPLOAD_BYTES: u64 = 20 * 1024 * 1024;

/// Why a file cannot go with a message, or `Ok` when it can.
pub fn check_file(name: &str, size: u64) -> Result<(), String> {
    if size == 0 {
        return Err(format!("{} is empty.", shorten_name(name, 32)));
    }
    if size > MAX_UPLOAD_BYTES {
        return Err(format!(
            "{} is larger than {}.",
            shorten_name(name, 32),
            format_size(MAX_UPLOAD_BYTES)
        ));
    }
    Ok(())
}

/// Reads a picked file for an upload, checking its size first so a huge file is never loaded into memory.
pub fn read_upload_file(path: &std::path::Path) -> Result<Vec<u8>, String> {
    let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let size = std::fs::metadata(path).map_err(|e| format!("Cannot read {name}: {e}"))?.len();
    check_file(&name, size)?;
    std::fs::read(path).map_err(|e| format!("Cannot read {name}: {e}"))
}

/// `512 B`, `240 KB`, `1.2 MB`.
pub fn format_size(bytes: u64) -> String {
    const KB: u64 = 1024;
    const MB: u64 = KB * 1024;
    if bytes < KB {
        format!("{bytes} B")
    } else if bytes < MB {
        format!("{} KB", (bytes + KB / 2) / KB)
    } else {
        let tenths = (bytes * 10 + MB / 2) / MB;
        if tenths.is_multiple_of(10) {
            format!("{} MB", tenths / 10)
        } else {
            format!("{}.{} MB", tenths / 10, tenths % 10)
        }
    }
}

/// A name of at most `max` characters, with the end kept so the extension shows: `a-very-long-na....pdf`.
pub fn shorten_name(name: &str, max: usize) -> String {
    let chars: Vec<char> = name.chars().collect();
    if chars.len() <= max || max < 8 {
        return name.to_string();
    }
    let extension: String = match name.rfind('.') {
        Some(dot) if name.len() - dot <= 6 && dot > 0 => name[dot..].to_string(),
        _ => String::new(),
    };
    let tail = extension.chars().count();
    let head: String = chars.iter().take(max - tail - 3).collect();
    format!("{head}...{extension}")
}

/// The value of the `X-File-Name` header: the name with everything but letters, digits, `.`, `-` and `_` as `%XX`, so any name is ASCII.
pub fn upload_header_name(name: &str) -> String {
    let mut out = String::new();
    for byte in name.bytes() {
        match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'.' | b'-' | b'_' => out.push(byte as char),
            _ => out.push_str(&format!("%{byte:02X}")),
        }
    }
    out
}

/// Where a file the person attached is.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FileState {
    Uploading,
    /// The host holds it under this id.
    Ready(String),
    Failed(String),
}

/// A chip above the composer.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Chip {
    pub key: u64,
    pub name: String,
    pub size: u64,
    pub state: FileState,
}

impl Chip {
    /// The text on the chip: the name and the size, or what is happening to it.
    pub fn label(&self) -> String {
        let name = shorten_name(&self.name, 28);
        match &self.state {
            FileState::Uploading => format!("{name} \u{b7} uploading"),
            FileState::Ready(_) => format!("{name} \u{b7} {}", format_size(self.size)),
            FileState::Failed(_) => format!("{name} \u{b7} failed"),
        }
    }
}

/// The files attached to the message being written.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Attachments {
    chips: Vec<Chip>,
    next: u64,
}

impl Attachments {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn chips(&self) -> &[Chip] {
        &self.chips
    }

    pub fn is_empty(&self) -> bool {
        self.chips.is_empty()
    }

    /// Adds a chip for a file that starts to upload and returns its key, or says why the file cannot go.
    pub fn begin(&mut self, name: &str, size: u64) -> Result<u64, String> {
        check_file(name, size)?;
        self.next += 1;
        self.chips.push(Chip {
            key: self.next,
            name: name.to_string(),
            size,
            state: FileState::Uploading,
        });
        Ok(self.next)
    }

    /// The host answered the upload. A chip the person removed meanwhile stays gone.
    pub fn finished(&mut self, key: u64, result: Result<String, String>) {
        if let Some(chip) = self.chips.iter_mut().find(|c| c.key == key) {
            chip.state = match result {
                Ok(id) => FileState::Ready(id),
                Err(message) => FileState::Failed(message),
            };
        }
    }

    pub fn remove(&mut self, key: u64) {
        self.chips.retain(|c| c.key != key);
    }

    pub fn uploading(&self) -> bool {
        self.chips.iter().any(|c| c.state == FileState::Uploading)
    }

    /// The line under the chips while something is wrong: the first failure, with the file's name.
    pub fn error(&self) -> Option<String> {
        self.chips.iter().find_map(|c| match &c.state {
            FileState::Failed(m) => Some(format!("{}: {m}", shorten_name(&c.name, 28))),
            _ => None,
        })
    }

    /// Whether the message may be sent now: nothing uploads and nothing failed. The person removes a failed chip first.
    pub fn can_send(&self) -> Result<(), String> {
        if self.uploading() {
            return Err("Wait for the files to finish uploading.".into());
        }
        if let Some(e) = self.error() {
            return Err(format!("{e}. Remove the file to send the rest."));
        }
        Ok(())
    }

    /// The files the host holds, and the chips emptied. Call it when the message is sent.
    pub fn take(&mut self) -> Vec<Attached> {
        let files = self
            .chips
            .iter()
            .filter_map(|c| match &c.state {
                FileState::Ready(id) => Some(Attached {
                    upload_id: id.clone(),
                    name: c.name.clone(),
                }),
                _ => None,
            })
            .collect();
        self.chips.clear();
        files
    }

    /// The same files again, without emptying the chips. A refused send keeps them.
    pub fn ready(&self) -> Vec<Attached> {
        self.clone().take()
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
            thread_id: None,
            title: String::new(),
            state: if running { "running" } else { "idle" }.into(),
            running,
            activity: None,
            notice: None,
            runtime: None,
            agent: None,
            approvals: vec![],
            forms: vec![],
            background: vec![],
            items,
            epoch: Some("e1".into()),
            seq: Some(seq),
            delta,
            reset: false,
        }
    }

    fn background_snapshot(delta: bool, body: serde_json::Value) -> ChatSnapshot {
        let mut snapshot = snap(vec![], false, delta, 1);
        snapshot.background = serde_json::from_value::<ChatSnapshot>(serde_json::json!({ "background": body })).unwrap().background;
        snapshot
    }

    #[test]
    fn a_full_or_delta_read_replaces_the_background_list_and_one_without_it_empties_it() {
        use crate::background_work::Capsule;
        let mut m = ChatModel::new();
        let two = serde_json::json!([{"id":"a","state":"running"},{"id":"b","state":"waiting"}]);
        m.apply_snapshot(background_snapshot(false, two.clone()));
        assert_eq!(m.background().items().len(), 2);
        assert_eq!(m.background().capsule(), Capsule::Waiting(1));
        m.apply_snapshot(background_snapshot(true, serde_json::json!([{"id":"c","state":"running"}])));
        assert_eq!(m.background().items().len(), 1);
        assert_eq!(m.background().capsule(), Capsule::Running(1));
        // The host leaves `background` out when nothing runs, on a delta read as on a full one.
        m.apply_snapshot(background_snapshot(false, two));
        m.apply_snapshot(snap(vec![], false, true, 2));
        assert!(m.background().items().is_empty());
        assert_eq!(m.background().capsule(), Capsule::Idle);
    }

    #[test]
    fn the_chat_keeps_which_failures_the_person_saw() {
        use crate::background_work::Capsule;
        let mut m = ChatModel::new();
        m.apply_snapshot(background_snapshot(false, serde_json::json!([{"id":"f","state":"failed"},{"id":"r","state":"running"}])));
        assert_eq!(m.background().capsule(), Capsule::Failed(1));
        m.mark_background_seen();
        assert_eq!(m.background().capsule(), Capsule::Running(1));
        m.apply_snapshot(background_snapshot(true, serde_json::json!([{"id":"f","state":"failed"},{"id":"r","state":"running"}])));
        assert_eq!(m.background().capsule(), Capsule::Running(1), "the same failure stays seen across reads");
    }

    #[test]
    fn send_shows_the_text_until_the_host_echoes_it() {
        let mut m = ChatModel::new();
        let out = m.begin_send("  hello ", "c1".into()).unwrap();
        assert_eq!(
            out,
            Outgoing {
                client_id: "c1".into(),
                text: "hello".into(),
                upload_ids: vec![],
                reply: None,
                spoken: false,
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

    #[test]
    fn a_message_of_files_only_is_sent_and_its_body_has_upload_ids() {
        let mut m = ChatModel::new();
        let files = vec![
            Attached { upload_id: "u1".into(), name: "a.pdf".into() },
            Attached { upload_id: "u2".into(), name: "b.png".into() },
        ];
        assert_eq!(m.begin_send("  ", "c0".into()), None, "no text and no files is empty");
        let out = m.begin_send_with("  ", "c1".into(), files).unwrap();
        assert_eq!(out.text, "");
        assert_eq!(
            out.body(),
            serde_json::json!({"text": "", "client_id": "c1", "upload_ids": ["u1", "u2"]})
        );
        assert_eq!(m.pending()[0].shown_text(), "a.pdf, b.png");
        let plain = Outgoing { client_id: "c2".into(), text: "hi".into(), upload_ids: vec![], reply: None, spoken: false };
        assert_eq!(plain.body(), serde_json::json!({"text": "hi", "client_id": "c2"}));
        let spoken = Outgoing { spoken: true, ..plain.clone() };
        assert_eq!(spoken.body(), serde_json::json!({"text": "hi", "client_id": "c2", "spoken": true}));
        let whole = Outgoing { reply: Some(ReplyTo { item_id: "m1".into(), selection_text: None }), ..plain.clone() };
        assert_eq!(whole.body()["reply"], serde_json::json!({"item_id": "m1"}));
        let part = Outgoing { reply: Some(ReplyTo { item_id: "m1".into(), selection_text: Some("the part".into()) }), ..plain.clone() };
        assert_eq!(part.body()["reply"], serde_json::json!({"item_id": "m1", "selection_text": "the part"}));
        // A selection of blanks quotes the whole message, as the host trims it.
        let blank = Outgoing { reply: Some(ReplyTo { item_id: "m1".into(), selection_text: Some("  ".into()) }), ..plain.clone() };
        assert_eq!(blank.body()["reply"], serde_json::json!({"item_id": "m1"}));
        let mut chat = ChatModel::new();
        let sent = chat.begin_reply("why", "c3".into(), vec![], Some(ReplyTo { item_id: "m2".into(), selection_text: None })).unwrap();
        assert_eq!(sent.body()["reply"]["item_id"], "m2");
        assert_eq!(chat.pending()[0].reply, sent.reply);
    }

    #[test]
    fn a_retry_sends_the_same_upload_ids() {
        let mut m = ChatModel::new();
        let files = vec![Attached { upload_id: "u1".into(), name: "a.pdf".into() }];
        m.begin_send_with("see this", "c1".into(), files).unwrap();
        m.send_finished("c1", Err("cannot reach the host".into()));
        assert_eq!(m.retry("c1").unwrap().upload_ids, ["u1"]);
    }

    #[test]
    fn a_files_only_message_is_dropped_when_the_host_echoes_it() {
        let mut m = ChatModel::new();
        let files = vec![Attached { upload_id: "u1".into(), name: "a.pdf".into() }];
        m.begin_send_with("", "c1".into(), files).unwrap();
        m.send_finished("c1", Ok(SendResult { outcome: "started".into(), item_id: None }));
        assert_eq!(m.pending().len(), 1);
        m.apply_snapshot(snap(vec![item("u1", "user", 1, "")], true, false, 2));
        assert!(m.pending().is_empty());
    }

    #[test]
    fn files_over_20_mib_and_empty_files_are_refused() {
        assert!(check_file("a.bin", MAX_UPLOAD_BYTES).is_ok());
        assert_eq!(
            check_file("big.mov", MAX_UPLOAD_BYTES + 1).unwrap_err(),
            "big.mov is larger than 20 MB."
        );
        assert_eq!(check_file("e.txt", 0).unwrap_err(), "e.txt is empty.");
    }

    #[test]
    fn read_upload_file_refuses_an_empty_file_before_reading_it() {
        let path = std::env::temp_dir().join(format!("ironpet-empty-{}.txt", std::process::id()));
        std::fs::write(&path, b"").unwrap();
        let err = read_upload_file(&path).unwrap_err();
        std::fs::remove_file(&path).unwrap();
        assert!(err.ends_with("is empty."), "{err}");
        assert!(read_upload_file(std::path::Path::new("/nonexistent/x.bin")).unwrap_err().starts_with("Cannot read x.bin"));
    }

    #[test]
    fn sizes_read_in_bytes_kilobytes_and_megabytes() {
        assert_eq!(format_size(0), "0 B");
        assert_eq!(format_size(1023), "1023 B");
        assert_eq!(format_size(1024), "1 KB");
        assert_eq!(format_size(245_760), "240 KB");
        assert_eq!(format_size(1_258_291), "1.2 MB");
        assert_eq!(format_size(5 * 1024 * 1024), "5 MB");
    }

    #[test]
    fn a_long_name_keeps_its_extension() {
        assert_eq!(shorten_name("notes.txt", 28), "notes.txt");
        let long = "quarterly-planning-document-final-v3.pdf";
        let short = shorten_name(long, 28);
        assert_eq!(short.chars().count(), 28);
        assert!(short.ends_with("...pdf") || short.ends_with("....pdf"), "{short}");
        assert!(short.starts_with("quarterly-planning"));
        assert_eq!(shorten_name("no-extension-but-very-long-name-here", 20).chars().count(), 20);
    }

    #[test]
    fn the_header_name_is_ascii() {
        assert_eq!(upload_header_name("report 2026.pdf"), "report%202026.pdf");
        assert_eq!(upload_header_name("na\u{ef}ve/x.png"), "na%C3%AFve%2Fx.png");
    }

    #[test]
    fn chips_show_name_and_size_then_the_upload_result() {
        let mut a = Attachments::new();
        let key = a.begin("design-notes.pdf", 245_760).unwrap();
        assert_eq!(a.chips()[0].label(), "design-notes.pdf \u{b7} uploading");
        assert_eq!(a.can_send(), Err("Wait for the files to finish uploading.".into()));
        a.finished(key, Ok("up-1".into()));
        assert_eq!(a.chips()[0].label(), "design-notes.pdf \u{b7} 240 KB");
        assert_eq!(a.can_send(), Ok(()));
        assert_eq!(a.ready(), vec![Attached { upload_id: "up-1".into(), name: "design-notes.pdf".into() }]);
        assert_eq!(a.take().len(), 1);
        assert!(a.is_empty());
    }

    #[test]
    fn a_failed_upload_blocks_sending_until_the_chip_is_removed() {
        let mut a = Attachments::new();
        let bad = a.begin("a.pdf", 10).unwrap();
        let good = a.begin("b.pdf", 10).unwrap();
        a.finished(bad, Err("the host answered 413: too large".into()));
        a.finished(good, Ok("up-2".into()));
        assert_eq!(a.chips()[0].label(), "a.pdf \u{b7} failed");
        assert_eq!(a.error().unwrap(), "a.pdf: the host answered 413: too large");
        assert!(a.can_send().is_err());
        a.remove(bad);
        assert_eq!(a.can_send(), Ok(()));
        assert_eq!(a.take()[0].upload_id, "up-2");
    }

    #[test]
    fn an_upload_that_finishes_after_its_chip_was_removed_is_ignored() {
        let mut a = Attachments::new();
        let key = a.begin("a.pdf", 10).unwrap();
        a.remove(key);
        a.finished(key, Ok("up-1".into()));
        assert!(a.is_empty());
        assert!(a.begin("big", MAX_UPLOAD_BYTES + 1).is_err());
        assert!(a.is_empty(), "a refused file gets no chip");
    }
}
