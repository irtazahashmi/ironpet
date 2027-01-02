//! Reply drafts on Windows. The shortcut reads the focused message box and the window around it with UI Automation, the server writes the
//! draft (`POST /v1/reply-draft/compose`: the privacy checks again, the prompt, the agent), and this writes it into the box. Nothing is
//! sent: no Enter and no send key is ever pressed.
//!
//! The flow is the Mac's `ReplyDraftController.run()` on two traits, so a test drives it with a made-up window and a made-up server:
//! - `ReplyTarget` is the computer: the front app, the focused field, the text of the window, and the ways to write.
//! - `ComposeHost` is the server: compose, cancel and report what was done.
//! - `Display` is the overlay: a border on the field while the agent works, and a line when nothing was written.
//!
//! The order is the Mac's. A password field, a denied app, the server's Never capture list and a private window are refused before any
//! text of the window is read. The address of a page is checked after the read and before the text leaves the computer. After the agent
//! answers, the field is read again, and when its text, its selection, its focus or the front window changed, nothing is written.

use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Mutex;

use serde_json::{json, Value};

use crate::client::{Client, ClientError};
use crate::reply_draft::Rect;
use crate::screen_history::privacy::{Privacy, Skip, BROWSERS};

// The Mac's lines (`ReplyDraftSkip` and `ReplyDraftController.write`), word for word, so the same thing reads the same on both.
pub const SECURE_FIELD: &str = "A password field has focus, so ironpet did not read this window.";
pub const NO_FIELD: &str = "No text field has focus, so there is nowhere to write.";
pub const NO_WINDOW: &str = "There is no window to read.";
pub const NO_CONVERSATION: &str = "ironpet found no text to answer in this window.";
pub const WINDOW_CHANGED: &str = "The window changed while ironpet was writing, so nothing was written.";
pub const FOCUS_LOST: &str = "The field is no longer in focus, so nothing was written.";
pub const FIELD_CHANGED: &str = "The field changed while ironpet was writing, so nothing was written.";
/// Windows pastes with Ctrl+V.
pub const COPIED: &str = "Copied. Paste it with Ctrl+V; ironpet could not type it here.";
pub const NOT_WRITTEN: &str = "ironpet could not write the draft into this field or copy it.";
pub const OLD_SERVER: &str = "Reply drafts need a newer ironpet on the server.";

/// The front window, as far as the checks and the write-back need it.
#[derive(Debug, Clone, PartialEq)]
pub struct App {
    /// The program's name without `.exe`, such as `slack` or `OUTLOOK`. It is what the privacy lists and the server match, in any case.
    pub id: String,
    pub name: String,
    /// The window's handle, to tell that the user is still in the same window.
    pub window: u64,
    pub title: Option<String>,
}

/// The focused text field of the front window.
#[derive(Debug, Clone, PartialEq)]
pub struct Field {
    /// The element, to tell that the focus is still on it.
    pub element: u64,
    pub text: String,
    /// The selected text. Empty when nothing is selected.
    pub selection: String,
    /// The field's frame in points from the top left of the primary screen, when it has one.
    pub frame: Option<Rect>,
    /// The Mac's role name: `TextArea` or `TextField`.
    pub role: String,
    pub label: Option<String>,
    pub placeholder: Option<String>,
    pub help: Option<String>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Focus {
    /// No window in front, or nothing in it takes text.
    None,
    /// A password field. Nothing around it is read.
    Secure,
    Field(Field),
}

/// The text of the front window, ready to send.
#[derive(Debug, Clone, PartialEq)]
pub struct WindowText {
    pub tree: Value,
    /// The page address of a browser window.
    pub url: Option<String>,
    /// Lines read from a picture of the window, when the tree held too little text. The server redacts them and leaves out the field's own text.
    pub picture: Option<Vec<String>>,
}

/// The tree holds less text than this, outside the input fields, and the window is read from a picture too. The server's own limit
/// (`ReplyDraft.minimumConversationCharacters`).
pub const THIN_CHARACTERS: usize = 300;
/// Most lines of a picture that are sent.
pub const MAX_PICTURE_LINES: usize = 400;

/// Whether any element of the tree is a password field. A window with one is never read from a picture.
pub fn has_secure_field(tree: &Value) -> bool {
    tree.get("role").and_then(Value::as_str) == Some("SecureTextField")
        || tree.get("children").and_then(Value::as_array).is_some_and(|c| c.iter().any(has_secure_field))
}

/// Whether the tree holds too little message text to answer: the characters of its titles and values, without the input fields, are
/// fewer than `THIN_CHARACTERS`.
pub fn is_thin(tree: &Value) -> bool {
    fn count(node: &Value) -> usize {
        let role = node.get("role").and_then(Value::as_str).unwrap_or("");
        if matches!(role, "TextArea" | "TextField" | "ComboBox" | "SecureTextField") {
            return 0;
        }
        let own = ["title", "value"].iter().filter_map(|k| node.get(*k).and_then(Value::as_str)).map(|t| t.trim().chars().count()).sum::<usize>();
        own + node.get("children").and_then(Value::as_array).map_or(0, |c| c.iter().map(count).sum())
    }
    count(tree) < THIN_CHARACTERS
}

/// The computer. The Windows glue implements it with UI Automation on its own thread, and a test with a made-up window.
pub trait ReplyTarget {
    /// The window in front, or none when it is ironpet's own, or the computer is locked.
    fn front_app(&self) -> Option<App>;
    /// The focused field of the window in front.
    fn focus(&self) -> Focus;
    /// The window's text. Called only after the checks that need no text have passed.
    fn read_window(&self, app: &App) -> Option<WindowText>;
    /// The lines of one picture of the window, read to text and dropped. Called only when the window's tree holds too little text
    /// (`is_thin`), after every check that needs no text and the address check. A target answers none for a browser (its page is in the
    /// tree, not the picture), a private window, a window with a secure field, or when the picture or the reader fails.
    fn read_picture(&self, _app: &App) -> Option<Vec<String>> {
        None
    }
    /// Sets the whole value of the field (the Value pattern).
    fn write_whole(&self, field: &Field, text: &str) -> bool;
    /// Types `text` over the selection of the field.
    fn write_selection(&self, field: &Field, text: &str) -> bool;
    /// Pastes `text` with Ctrl+V and puts the clipboard back. `select_all` first selects the whole field.
    fn paste(&self, text: &str, select_all: bool) -> bool;
    /// Puts `text` on the clipboard and leaves it there.
    fn copy(&self, text: &str) -> bool;
}

/// What the server answered to `POST /v1/reply-draft/compose`.
#[derive(Debug, Clone, PartialEq)]
pub enum Answer {
    Draft { text: String, mode: Mode },
    NoReply(String),
    Message(String),
    Cancelled,
}

/// The Mac's `ReplyDraft.Mode`, which the server decides from the field's text and selection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Mode {
    /// An empty field: the answer to the conversation.
    Reply,
    /// Text and no selection: the text is an instruction, and the answer replaces the whole field.
    Instruction,
    /// A selection: the answer replaces only the selection.
    Rewrite,
}

impl Mode {
    pub fn parse(text: &str) -> Option<Mode> {
        match text {
            "reply" => Some(Mode::Reply),
            "instruction" => Some(Mode::Instruction),
            "rewrite" => Some(Mode::Rewrite),
            _ => None,
        }
    }

    pub fn replaces_selection(self) -> bool {
        self == Mode::Rewrite
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum HostError {
    /// The server has no compose route: an older ironpet.
    Old,
    /// The server said no, and why: the Mac's line for a denied app, or the server's refusal text.
    Refused(String),
    Failed(String),
}

/// The server.
pub trait ComposeHost {
    /// Asks whether the server has the compose route, with a body it refuses. Reads no window.
    fn available(&self) -> Result<(), HostError>;
    fn compose(&self, body: &Value) -> Result<Answer, HostError>;
    fn cancel(&self, id: &str);
    /// What was done with the draft: `written`, `copied` or `skipped`, and why.
    fn result(&self, id: &str, state: &str, detail: Option<&str>);
}

/// The overlay. The app shows a border or a line and takes it away again.
pub trait Display {
    fn working(&self, anchor: Option<Rect>);
    fn message(&self, text: &str, anchor: Option<Rect>);
    fn clear(&self);
}

/// Stops a draft that is on its way. The second press of the shortcut and the cancel key do it.
#[derive(Default)]
pub struct CancelToken {
    cancelled: AtomicBool,
    id: Mutex<Option<String>>,
}

impl CancelToken {
    pub fn is_cancelled(&self) -> bool {
        self.cancelled.load(Ordering::SeqCst)
    }

    fn set_id(&self, id: &str) {
        *self.id.lock().unwrap_or_else(|e| e.into_inner()) = Some(id.to_string());
    }

    /// Cancels: the flow writes nothing from now on, and the server stops the agent when it is working.
    pub fn cancel(&self, host: &dyn ComposeHost) {
        self.cancelled.store(true, Ordering::SeqCst);
        let id = self.id.lock().unwrap_or_else(|e| e.into_inner()).clone();
        if let Some(id) = id {
            host.cancel(&id);
        }
    }
}

/// One draft at a time. The shortcut starts one, and presses again while it runs cancel it.
#[derive(Default)]
pub struct Runner {
    active: Mutex<Option<std::sync::Arc<CancelToken>>>,
}

pub enum Press {
    /// Nothing ran: start a draft with this token and call `finish` when it ends.
    Start(std::sync::Arc<CancelToken>),
    /// A draft runs: cancel it.
    Cancel(std::sync::Arc<CancelToken>),
}

impl Runner {
    pub fn press(&self) -> Press {
        let mut active = self.active.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(token) = active.as_ref() {
            return Press::Cancel(token.clone());
        }
        let token = std::sync::Arc::new(CancelToken::default());
        *active = Some(token.clone());
        Press::Start(token)
    }

    pub fn finish(&self, token: &std::sync::Arc<CancelToken>) {
        let mut active = self.active.lock().unwrap_or_else(|e| e.into_inner());
        if active.as_ref().is_some_and(|t| std::sync::Arc::ptr_eq(t, token)) {
            *active = None;
        }
    }
}

/// How a draft ended.
#[derive(Debug, Clone, PartialEq)]
pub enum Finish {
    /// The draft is in the field.
    Written,
    /// The field would not take it, and it is on the clipboard.
    Copied,
    NoReply,
    /// The line that says why nothing was written.
    Message(String),
    Cancelled,
}

/// The line for a refusal, as the Mac's `ReplyDraftSkip.message` words it.
pub fn skip_line(skip: &Skip) -> String {
    match skip {
        Skip::Paused => "Screen capture is paused, so ironpet did not read this window.".into(),
        Skip::Locked => "The screen is locked, so ironpet did not read this window.".into(),
        Skip::PrivateWindow => "This is a private browser window, so ironpet did not read it.".into(),
        Skip::DeniedApp(app) => format!("{app} is on the deny list, so ironpet did not read it."),
        Skip::DeniedHost(host) => format!("{host} is on the deny list, so ironpet did not read it."),
        Skip::NoWindow => NO_WINDOW.into(),
        _ => "ironpet may not read this window.".into(),
    }
}

fn is_browser(id: &str) -> bool {
    BROWSERS.contains(&id.to_lowercase().as_str())
}

/// The checks that need the window's text: the Mac's `ReplyDraft.checkAfterReading`. A browser fails closed on a missing or non-web
/// address. Another app (an Electron editor, for one) often has an internal `file://` or `about:` page, so only a denied web host
/// blocks it.
pub fn check_after_reading(privacy: &Privacy, app: &App, url: Option<&str>) -> Option<Skip> {
    if is_browser(&app.id) {
        return privacy.check_window(&app.id, &app.name, app.title.as_deref(), url);
    }
    if let Some(skip) = privacy.check_app(&app.id, &app.name) {
        return Some(skip);
    }
    if Privacy::is_private_window(&app.id, app.title.as_deref()) {
        return Some(Skip::PrivateWindow);
    }
    let raw = url.filter(|u| !u.is_empty())?;
    let parsed = url::Url::parse(raw).ok()?;
    if !matches!(parsed.scheme(), "http" | "https") {
        return None;
    }
    match crate::screen_history::privacy::check_url(&app.id, raw) {
        Some(skip @ Skip::DeniedHost(_)) => Some(skip),
        _ => None,
    }
}

static NEXT: AtomicU64 = AtomicU64::new(1);

/// An id for one draft, unique to this run of the app. The server keeps it apart per computer.
pub fn new_id() -> String {
    let at = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis()).unwrap_or(0);
    format!("{at:x}-{:x}", NEXT.fetch_add(1, Ordering::SeqCst))
}

/// Everything one draft needs.
pub struct Flow<'a> {
    pub target: &'a dyn ReplyTarget,
    pub host: &'a dyn ComposeHost,
    pub display: &'a dyn Display,
    pub privacy: &'a Privacy,
    pub cancel: &'a CancelToken,
}

impl Flow<'_> {
    /// One press, start to finish. Runs on a thread of its own: it waits for the server, which waits for the agent.
    pub fn run(&self) -> Finish {
        let finish = self.draft();
        match &finish {
            // A line is already up, and the app takes it down after a few seconds.
            Finish::Message(_) | Finish::NoReply | Finish::Copied => {}
            Finish::Written | Finish::Cancelled => self.display.clear(),
        }
        finish
    }

    fn stop(&self, text: &str, anchor: Option<Rect>) -> Finish {
        self.display.message(text, anchor);
        Finish::Message(text.to_string())
    }

    fn draft(&self) -> Finish {
        let Some(app) = self.target.front_app() else { return self.stop(NO_WINDOW, None) };
        let field = match self.target.focus() {
            Focus::Secure => return self.stop(SECURE_FIELD, None),
            Focus::None => return self.stop(NO_FIELD, None),
            Focus::Field(field) => field,
        };
        // Nothing of the window is read yet. The app and the title decide, as the Mac decides before it touches Accessibility.
        if let Some(skip) = self.privacy.check_app(&app.id, &app.name) {
            return self.stop(&skip_line(&skip), None);
        }
        if Privacy::is_private_window(&app.id, app.title.as_deref()) {
            return self.stop(&skip_line(&Skip::PrivateWindow), None);
        }
        // An older server has no compose route. Finding that out comes before the window is read, so nothing is read for nothing.
        match self.host.available() {
            Ok(()) => {}
            Err(HostError::Old) => return self.stop(OLD_SERVER, None),
            Err(HostError::Refused(line) | HostError::Failed(line)) => return self.stop(&line, None),
        }
        let anchor = field.frame;
        let (start_text, start_selection) = (field.text.clone(), field.selection.clone());
        self.display.working(anchor);
        let Some(window) = self.target.read_window(&app) else { return self.stop(NO_WINDOW, anchor) };
        if self.cancel.is_cancelled() {
            return Finish::Cancelled;
        }
        // The address is checked here, before the text leaves the computer. A browser window with no address fails closed.
        if let Some(skip) = check_after_reading(self.privacy, &app, window.url.as_deref()) {
            return self.stop(&skip_line(&skip), anchor);
        }
        // The tree gave only chrome, and the window passed every check above, so a picture of it may be read, as the Mac reads a screenshot.
        let mut window = window;
        if window.picture.is_none() && is_thin(&window.tree) && !has_secure_field(&window.tree) {
            window.picture = self.target.read_picture(&app).map(|mut lines| {
                lines.truncate(MAX_PICTURE_LINES);
                lines
            });
            if self.cancel.is_cancelled() {
                return Finish::Cancelled;
            }
        }
        let id = new_id();
        self.cancel.set_id(&id);
        if self.cancel.is_cancelled() {
            return Finish::Cancelled;
        }
        let body = request_body(&id, &app, &field, &window);
        let answer = match self.host.compose(&body) {
            Ok(answer) => answer,
            Err(HostError::Old) => return self.stop(OLD_SERVER, anchor),
            Err(HostError::Refused(line) | HostError::Failed(line)) => {
                if self.cancel.is_cancelled() {
                    return Finish::Cancelled;
                }
                return self.stop(&line, anchor);
            }
        };
        // Cancelled while the agent worked: nothing is written, even though an answer came.
        if self.cancel.is_cancelled() {
            return Finish::Cancelled;
        }
        let (text, mode) = match answer {
            Answer::Cancelled => return Finish::Cancelled,
            Answer::NoReply(line) => {
                self.display.message(&line, anchor);
                return Finish::NoReply;
            }
            Answer::Message(line) => return self.stop(&line, anchor),
            Answer::Draft { text, mode } => (text, mode),
        };
        // The field is written only when the user is still in the same field with the same text and selection.
        if let Some(why) = self.changed(&app, &field, &start_text, &start_selection) {
            self.host.result(&id, "skipped", Some(why));
            return self.stop(why, anchor);
        }
        if self.cancel.is_cancelled() {
            return Finish::Cancelled;
        }
        let written = if mode.replaces_selection() {
            self.target.write_selection(&field, &text) || self.target.paste(&text, false)
        } else {
            self.target.write_whole(&field, &text) || self.target.paste(&text, true)
        };
        if written {
            self.host.result(&id, "written", None);
            return Finish::Written;
        }
        if self.target.copy(&text) {
            self.host.result(&id, "copied", Some("Copied to the clipboard. The field would not take it."));
            self.display.message(COPIED, anchor);
            return Finish::Copied;
        }
        self.host.result(&id, "skipped", Some("The field would not take the draft and the clipboard failed."));
        self.stop(NOT_WRITTEN, anchor)
    }

    /// Why the field cannot be written now, or none when the user is still where they were.
    fn changed(&self, app: &App, field: &Field, text: &str, selection: &str) -> Option<&'static str> {
        match self.target.front_app() {
            Some(now) if now.window == app.window => {}
            _ => return Some(WINDOW_CHANGED),
        }
        match self.target.focus() {
            Focus::Field(now) if now.element == field.element => {
                if now.text != text || now.selection != selection {
                    return Some(FIELD_CHANGED);
                }
                None
            }
            _ => Some(FOCUS_LOST),
        }
    }
}

/// The body of `POST /v1/reply-draft/compose`.
pub fn request_body(id: &str, app: &App, field: &Field, window: &WindowText) -> Value {
    let mut fields = serde_json::Map::new();
    fields.insert("role".into(), field.role.clone().into());
    for (key, value) in [("label", &field.label), ("placeholder", &field.placeholder), ("help", &field.help)] {
        if let Some(value) = value.as_deref().filter(|v| !v.is_empty()) {
            fields.insert(key.into(), value.into());
        }
    }
    if !field.text.is_empty() {
        fields.insert("text".into(), field.text.clone().into());
    }
    if !field.selection.is_empty() {
        fields.insert("selection".into(), field.selection.clone().into());
    }
    let mut body = json!({"id": id, "app_id": app.id, "app_name": app.name, "field": Value::Object(fields), "tree": window.tree});
    if let Some(title) = app.title.as_deref().filter(|t| !t.is_empty()) {
        body["title"] = title.into();
    }
    if let Some(url) = window.url.as_deref().filter(|u| !u.is_empty()) {
        body["url"] = url.into();
    }
    if let Some(lines) = &window.picture {
        body["picture_lines"] = lines.clone().into();
    }
    body
}

/// Reads the server's answer to a compose request.
pub fn parse_answer(value: &Value) -> Result<Answer, HostError> {
    let text = |key: &str| value.get(key).and_then(Value::as_str).map(str::to_string);
    match value.get("outcome").and_then(Value::as_str) {
        Some("draft") => {
            let draft = text("text").filter(|t| !t.is_empty()).ok_or_else(|| HostError::Failed("the server sent an empty draft".into()))?;
            let mode = text("mode").and_then(|m| Mode::parse(&m)).ok_or_else(|| HostError::Failed("the server sent a draft with no mode".into()))?;
            Ok(Answer::Draft { text: draft, mode })
        }
        Some("no_reply") => Ok(Answer::NoReply(text("message").unwrap_or_else(|| "Nothing to fill in here".into()))),
        Some("message") => Ok(Answer::Message(text("message").unwrap_or_else(|| NO_CONVERSATION.into()))),
        Some("cancelled") => Ok(Answer::Cancelled),
        other => Err(HostError::Failed(format!("the server sent an answer ironpet does not know ({})", other.unwrap_or("none")))),
    }
}

/// A failed call as the line to show.
pub fn host_error(error: &ClientError) -> HostError {
    match error {
        ClientError::Api { status: 404, .. } => HostError::Old,
        ClientError::Api { status: 429, .. } | ClientError::Transport(_) | ClientError::Decode(_) => HostError::Failed(error.to_string()),
        ClientError::Api { message, .. } => HostError::Refused(message.clone()),
    }
}

impl ComposeHost for Client {
    fn available(&self) -> Result<(), HostError> {
        // A server that has the route refuses the empty body with 400. An older one has no such route and says 404.
        match self.reply_compose(&json!({})) {
            Ok(_) | Err(ClientError::Api { status: 400, .. }) => Ok(()),
            Err(error) => Err(host_error(&error)),
        }
    }

    fn compose(&self, body: &Value) -> Result<Answer, HostError> {
        let value = self.reply_compose(body).map_err(|e| host_error(&e))?;
        parse_answer(&value)
    }

    fn cancel(&self, id: &str) {
        let _ = self.reply_compose_cancel(id);
    }

    fn result(&self, id: &str, state: &str, detail: Option<&str>) {
        let _ = self.reply_compose_result(id, state, detail);
    }
}

/// The points a field's frame has on a screen whose scale is `scale` (physical pixels per point): what the overlay uses.
pub fn points(left: f64, top: f64, width: f64, height: f64, scale: f64) -> Rect {
    let scale = if scale > 0.0 { scale } else { 1.0 };
    Rect { x: (left / scale) as f32, y: (top / scale) as f32, width: (width / scale) as f32, height: (height / scale) as f32 }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;

    /// A made-up window: a chat with two messages and an empty message box, or whatever the test changes.
    struct FakeTarget {
        app: RefCell<Option<App>>,
        focus: RefCell<Focus>,
        window: Option<WindowText>,
        calls: RefCell<Vec<String>>,
        whole_ok: bool,
        selection_ok: bool,
        paste_ok: bool,
        copy_ok: bool,
        clipboard: RefCell<Option<String>>,
        /// What the fake picture reader finds. None: the picture or the reader fails.
        picture: Option<Vec<String>>,
        picture_calls: std::cell::Cell<usize>,
    }

    fn chat() -> App {
        App { id: "slack".into(), name: "Slack".into(), window: 7, title: Some("Ana - Slack".into()) }
    }

    fn message_box(text: &str, selection: &str) -> Field {
        Field {
            element: 42,
            text: text.into(),
            selection: selection.into(),
            frame: Some(Rect { x: 100.0, y: 700.0, width: 600.0, height: 60.0 }),
            role: "TextArea".into(),
            label: Some("Message to Ana".into()),
            placeholder: None,
            help: None,
        }
    }

    fn window_text() -> WindowText {
        WindowText {
            tree: json!({"role": "Window", "children": [
                {"role": "StaticText", "title": "Ana"},
                {"role": "StaticText", "title": "Can you send the slides tomorrow?"},
                {"role": "TextArea", "focused": true, "children": []},
            ]}),
            url: None,
            picture: None,
        }
    }

    /// A window whose tree holds only chrome and the empty message box.
    fn thin_window() -> WindowText {
        WindowText {
            tree: json!({"role": "Window", "children": [
                {"role": "StaticText", "title": "Slack"},
                {"role": "TextArea", "focused": true, "children": []},
            ]}),
            url: None,
            picture: None,
        }
    }

    impl FakeTarget {
        fn new(app: App, focus: Focus) -> Self {
            Self {
                app: RefCell::new(Some(app)),
                focus: RefCell::new(focus),
                window: Some(window_text()),
                calls: RefCell::new(Vec::new()),
                whole_ok: true,
                selection_ok: true,
                paste_ok: true,
                copy_ok: true,
                clipboard: RefCell::new(None),
                picture: Some(vec!["Ana".into(), "Can you send the slides tomorrow?".into()]),
                picture_calls: std::cell::Cell::new(0),
            }
        }

        fn pictures(&self) -> usize {
            self.picture_calls.get()
        }

        fn calls(&self) -> Vec<String> {
            self.calls.borrow().clone()
        }

        fn reads(&self) -> usize {
            self.calls.borrow().iter().filter(|c| c.as_str() == "read_window").count()
        }
    }

    impl ReplyTarget for FakeTarget {
        fn front_app(&self) -> Option<App> {
            self.calls.borrow_mut().push("front_app".into());
            self.app.borrow().clone()
        }
        fn focus(&self) -> Focus {
            self.calls.borrow_mut().push("focus".into());
            self.focus.borrow().clone()
        }
        fn read_window(&self, _: &App) -> Option<WindowText> {
            self.calls.borrow_mut().push("read_window".into());
            self.window.clone()
        }
        fn read_picture(&self, _: &App) -> Option<Vec<String>> {
            self.picture_calls.set(self.picture_calls.get() + 1);
            self.picture.clone()
        }
        fn write_whole(&self, _: &Field, text: &str) -> bool {
            self.calls.borrow_mut().push(format!("write_whole {text}"));
            self.whole_ok
        }
        fn write_selection(&self, _: &Field, text: &str) -> bool {
            self.calls.borrow_mut().push(format!("write_selection {text}"));
            self.selection_ok
        }
        fn paste(&self, text: &str, select_all: bool) -> bool {
            self.calls.borrow_mut().push(format!("paste {text} all={select_all}"));
            self.paste_ok
        }
        fn copy(&self, text: &str) -> bool {
            self.calls.borrow_mut().push(format!("copy {text}"));
            if self.copy_ok {
                *self.clipboard.borrow_mut() = Some(text.to_string());
            }
            self.copy_ok
        }
    }

    struct FakeHost {
        old: bool,
        compose_result: RefCell<Option<Result<Answer, HostError>>>,
        sent: RefCell<Vec<Value>>,
        cancelled: RefCell<Vec<String>>,
        results: RefCell<Vec<(String, String, Option<String>)>>,
        probes: RefCell<usize>,
        /// Runs inside `compose`, as the user pressing Esc or typing while the agent works.
        during: RefCell<Option<Box<dyn Fn(&FakeHost)>>>,
    }

    impl FakeHost {
        fn answering(answer: Answer) -> Self {
            Self {
                old: false,
                compose_result: RefCell::new(Some(Ok(answer))),
                sent: RefCell::new(Vec::new()),
                cancelled: RefCell::new(Vec::new()),
                results: RefCell::new(Vec::new()),
                probes: RefCell::new(0),
                during: RefCell::new(None),
            }
        }

        fn draft(text: &str, mode: Mode) -> Self {
            Self::answering(Answer::Draft { text: text.into(), mode })
        }
    }

    impl ComposeHost for FakeHost {
        fn available(&self) -> Result<(), HostError> {
            *self.probes.borrow_mut() += 1;
            if self.old { Err(HostError::Old) } else { Ok(()) }
        }
        fn compose(&self, body: &Value) -> Result<Answer, HostError> {
            self.sent.borrow_mut().push(body.clone());
            if let Some(during) = self.during.borrow().as_ref() {
                during(self);
            }
            self.compose_result.borrow_mut().take().expect("one compose per test")
        }
        fn cancel(&self, id: &str) {
            self.cancelled.borrow_mut().push(id.to_string());
        }
        fn result(&self, id: &str, state: &str, detail: Option<&str>) {
            self.results.borrow_mut().push((id.into(), state.into(), detail.map(str::to_string)));
        }
    }

    #[derive(Default)]
    struct FakeDisplay {
        events: RefCell<Vec<String>>,
    }

    impl Display for FakeDisplay {
        fn working(&self, anchor: Option<Rect>) {
            self.events.borrow_mut().push(format!("working {}", anchor.is_some()));
        }
        fn message(&self, text: &str, _: Option<Rect>) {
            self.events.borrow_mut().push(format!("message {text}"));
        }
        fn clear(&self) {
            self.events.borrow_mut().push("clear".into());
        }
    }

    fn run(target: &FakeTarget, host: &FakeHost, privacy: &Privacy) -> (Finish, FakeDisplay) {
        let display = FakeDisplay::default();
        let token = CancelToken::default();
        let finish = Flow { target, host, display: &display, privacy, cancel: &token }.run();
        (finish, display)
    }

    fn empty_box() -> Focus {
        Focus::Field(message_box("", ""))
    }

    // S10
    #[test]
    fn a_window_with_thin_text_is_read_from_a_picture_under_the_same_checks() {
        let mut target = FakeTarget::new(chat(), empty_box());
        target.window = Some(thin_window());
        let host = FakeHost::draft("Yes, tomorrow.", Mode::Reply);
        let (finish, _) = run(&target, &host, &Privacy::default());
        assert_eq!(finish, Finish::Written);
        assert_eq!(target.pictures(), 1);
        let sent = host.sent.borrow();
        assert_eq!(sent[0]["picture_lines"], json!(["Ana", "Can you send the slides tomorrow?"]));

        // A window with enough text is never photographed.
        let full = FakeTarget::new(chat(), empty_box());
        let mut long = window_text();
        long.tree["children"][1]["title"] = "Can you send the slides tomorrow? ".repeat(12).into();
        let mut full = full;
        full.window = Some(long);
        let host = FakeHost::draft("Yes.", Mode::Reply);
        run(&full, &host, &Privacy::default());
        assert_eq!(full.pictures(), 0);
        assert!(host.sent.borrow()[0].get("picture_lines").is_none());
    }

    #[test]
    fn no_picture_is_read_for_a_private_window_a_denied_app_a_secure_field_or_a_denied_address() {
        let private = App { id: "msedge".into(), name: "Edge".into(), title: Some("Shopping - InPrivate".into()), ..chat() };
        let mut cases: Vec<(&str, FakeTarget)> = vec![
            ("private window", FakeTarget::new(private, empty_box())),
            ("denied app", FakeTarget::new(App { id: "keepassxc".into(), name: "KeePassXC".into(), ..chat() }, empty_box())),
            ("secure field", FakeTarget::new(chat(), Focus::Secure)),
        ];
        let mut bank = FakeTarget::new(App { id: "msedge".into(), name: "Edge".into(), ..chat() }, empty_box());
        let mut window = thin_window();
        window.url = Some("https://my.bitwarden.com/vault".into());
        bank.window = Some(window);
        cases.push(("denied address", bank));
        for (name, target) in cases {
            let mut target = target;
            if target.window.as_ref().is_none_or(|w| w.url.is_none()) {
                target.window = Some(thin_window());
            }
            let host = FakeHost::draft("Yes.", Mode::Reply);
            let (finish, _) = run(&target, &host, &Privacy::default());
            assert!(matches!(finish, Finish::Message(_)), "{name}: nothing is written");
            assert_eq!(target.pictures(), 0, "{name}: no picture is taken");
        }
    }

    #[test]
    fn a_window_with_a_password_field_anywhere_is_not_read_from_a_picture() {
        let mut target = FakeTarget::new(chat(), empty_box());
        let mut window = thin_window();
        window.tree["children"].as_array_mut().unwrap().push(json!({"role": "SecureTextField"}));
        target.window = Some(window);
        let host = FakeHost::draft("Yes.", Mode::Reply);
        run(&target, &host, &Privacy::default());
        assert_eq!(target.pictures(), 0);
    }

    #[test]
    fn a_failed_picture_leaves_the_tree_text_and_sends_no_picture_lines() {
        let mut target = FakeTarget::new(chat(), empty_box());
        target.window = Some(thin_window());
        target.picture = None;
        let host = FakeHost::draft("Yes.", Mode::Reply);
        run(&target, &host, &Privacy::default());
        assert_eq!(target.pictures(), 1);
        assert!(host.sent.borrow()[0].get("picture_lines").is_none());
    }

    // S1
    #[test]
    fn a_chat_window_gets_its_draft_in_the_box_and_nothing_is_sent() {
        let target = FakeTarget::new(chat(), empty_box());
        let host = FakeHost::draft("Yes, I will send them tomorrow.", Mode::Reply);
        let (finish, display) = run(&target, &host, &Privacy::default());
        assert_eq!(finish, Finish::Written);
        // The server got the conversation with the app, the title and the field.
        let sent = host.sent.borrow();
        assert_eq!(sent.len(), 1);
        assert_eq!(sent[0]["app_id"], "slack");
        assert_eq!(sent[0]["app_name"], "Slack");
        assert_eq!(sent[0]["title"], "Ana - Slack");
        assert_eq!(sent[0]["field"]["role"], "TextArea");
        assert_eq!(sent[0]["field"]["label"], "Message to Ana");
        assert!(sent[0]["field"].get("text").is_none(), "an empty box sends no text");
        assert!(sent[0]["tree"].to_string().contains("Can you send the slides tomorrow?"));
        // The field got the draft, whole, and no other key or call went to the app.
        assert_eq!(
            target.calls(),
            ["front_app", "focus", "read_window", "front_app", "focus", "write_whole Yes, I will send them tomorrow."],
            "no paste, no Enter, no send key"
        );
        assert_eq!(host.results.borrow().iter().map(|r| r.1.as_str()).collect::<Vec<_>>(), ["written"]);
        assert_eq!(host.results.borrow()[0].0, sent[0]["id"].as_str().unwrap());
        assert_eq!(*display.events.borrow(), ["working true", "clear"]);
    }

    // S2
    #[test]
    fn an_instruction_replaces_the_whole_field_and_a_rewrite_only_the_selection() {
        let privacy = Privacy::default();
        let instruction = FakeTarget::new(chat(), Focus::Field(message_box("say yes, tomorrow at ten", "")));
        let host = FakeHost::draft("Yes, tomorrow at ten works.", Mode::Instruction);
        assert_eq!(run(&instruction, &host, &privacy).0, Finish::Written);
        assert_eq!(host.sent.borrow()[0]["field"]["text"], "say yes, tomorrow at ten");
        assert!(instruction.calls().contains(&"write_whole Yes, tomorrow at ten works.".to_string()));

        let rewrite = FakeTarget::new(chat(), Focus::Field(message_box("Hello there world", "there")));
        let host = FakeHost::draft("friend", Mode::Rewrite);
        assert_eq!(run(&rewrite, &host, &privacy).0, Finish::Written);
        assert_eq!(host.sent.borrow()[0]["field"]["selection"], "there");
        assert!(rewrite.calls().contains(&"write_selection friend".to_string()));
        assert!(!rewrite.calls().iter().any(|c| c.starts_with("write_whole")), "a rewrite never replaces the whole field");
    }

    #[test]
    fn a_field_that_refuses_the_value_gets_the_draft_by_paste_and_a_rewrite_pastes_over_the_selection() {
        let mut target = FakeTarget::new(chat(), empty_box());
        target.whole_ok = false;
        let host = FakeHost::draft("Sure.", Mode::Reply);
        assert_eq!(run(&target, &host, &Privacy::default()).0, Finish::Written);
        assert!(target.calls().contains(&"paste Sure. all=true".to_string()), "{:?}", target.calls());
        let mut rewrite = FakeTarget::new(chat(), Focus::Field(message_box("Hello there", "there")));
        rewrite.selection_ok = false;
        let host = FakeHost::draft("friend", Mode::Rewrite);
        assert_eq!(run(&rewrite, &host, &Privacy::default()).0, Finish::Written);
        assert!(rewrite.calls().contains(&"paste friend all=false".to_string()));
    }

    #[derive(Clone, Copy, Debug)]
    enum Change {
        Text,
        Selection,
        Window,
        Focus,
        NoWindow,
    }

    fn changed_while_working(change: Change) -> (Finish, std::rc::Rc<FakeTarget>, FakeHost) {
        let target = FakeTarget::new(chat(), Focus::Field(message_box("say yes", "")));
        let host = FakeHost::draft("Yes.", Mode::Instruction);
        let target = std::rc::Rc::new(target);
        // The change happens while the server works, as the user typing or clicking elsewhere.
        let hook = {
            let target = target.clone();
            move |_: &FakeHost| match change {
                Change::Text => *target.focus.borrow_mut() = Focus::Field(message_box("say yes, and ask about lunch", "")),
                Change::Selection => *target.focus.borrow_mut() = Focus::Field(message_box("say yes", "say")),
                Change::Window => *target.app.borrow_mut() = Some(App { window: 8, ..chat() }),
                Change::Focus => *target.focus.borrow_mut() = Focus::Field(Field { element: 43, ..message_box("say yes", "") }),
                Change::NoWindow => *target.app.borrow_mut() = None,
            }
        };
        *host.during.borrow_mut() = Some(Box::new(hook));
        let display = FakeDisplay::default();
        let token = CancelToken::default();
        let finish = Flow { target: &*target, host: &host, display: &display, privacy: &Privacy::default(), cancel: &token }.run();
        (finish, target, host)
    }

    #[test]
    fn nothing_is_written_when_the_field_the_window_or_the_focus_changed_and_the_line_says_why() {
        for (change, line) in [
            (Change::Text, FIELD_CHANGED),
            (Change::Selection, FIELD_CHANGED),
            (Change::Window, WINDOW_CHANGED),
            (Change::NoWindow, WINDOW_CHANGED),
            (Change::Focus, FOCUS_LOST),
        ] {
            let (finish, target, host) = changed_while_working(change);
            assert_eq!(finish, Finish::Message(line.to_string()), "{change:?}");
            assert!(!target.calls().iter().any(|c| c.starts_with("write") || c.starts_with("paste") || c.starts_with("copy")), "{change:?}: {:?}", target.calls());
            assert_eq!(host.results.borrow()[0].1, "skipped", "{change:?}");
            assert_eq!(host.results.borrow()[0].2.as_deref(), Some(line), "{change:?}");
        }
        // The Mac's three texts, word for word.
        assert_eq!(WINDOW_CHANGED, "The window changed while ironpet was writing, so nothing was written.");
        assert_eq!(FOCUS_LOST, "The field is no longer in focus, so nothing was written.");
        assert_eq!(FIELD_CHANGED, "The field changed while ironpet was writing, so nothing was written.");
    }

    // S3
    #[test]
    fn a_cancel_while_the_agent_works_tells_the_server_and_writes_nothing_even_when_the_answer_comes() {
        let target = FakeTarget::new(chat(), empty_box());
        let host = FakeHost::draft("This arrives too late.", Mode::Reply);
        let display = FakeDisplay::default();
        let token = std::sync::Arc::new(CancelToken::default());
        // Esc is pressed while the server works: the token cancels and the server is told.
        let hook = {
            let token = token.clone();
            move |host: &FakeHost| token.cancel(host)
        };
        *host.during.borrow_mut() = Some(Box::new(hook));
        let finish = Flow { target: &target, host: &host, display: &display, privacy: &Privacy::default(), cancel: &token }.run();
        assert_eq!(finish, Finish::Cancelled);
        let id = host.sent.borrow()[0]["id"].as_str().unwrap().to_string();
        assert_eq!(*host.cancelled.borrow(), [id], "the cancel call names the draft");
        assert!(!target.calls().iter().any(|c| c.starts_with("write") || c.starts_with("paste") || c.starts_with("copy")), "{:?}", target.calls());
        assert!(host.results.borrow().is_empty(), "a cancelled draft is not reported as written or skipped");
        assert_eq!(display.events.borrow().last().map(String::as_str), Some("clear"), "the border goes away");
    }

    #[test]
    fn a_server_that_says_cancelled_ends_the_draft_quietly() {
        let target = FakeTarget::new(chat(), empty_box());
        let host = FakeHost::answering(Answer::Cancelled);
        let (finish, display) = run(&target, &host, &Privacy::default());
        assert_eq!(finish, Finish::Cancelled);
        assert_eq!(display.events.borrow().last().map(String::as_str), Some("clear"));
    }

    #[test]
    fn the_second_press_cancels_the_draft_that_runs_and_the_next_one_starts_fresh() {
        let runner = Runner::default();
        let first = match runner.press() {
            Press::Start(token) => token,
            Press::Cancel(_) => panic!("nothing ran"),
        };
        match runner.press() {
            Press::Cancel(token) => assert!(std::sync::Arc::ptr_eq(&token, &first)),
            Press::Start(_) => panic!("a draft runs"),
        }
        runner.finish(&first);
        assert!(matches!(runner.press(), Press::Start(_)));
    }

    // S5
    #[test]
    fn a_denied_app_the_never_capture_list_and_a_private_window_are_refused_before_any_text_is_read() {
        let privacy = Privacy::new(&["Vault Notes".to_string()]);
        for (id, name, title, line) in [
            ("1Password", "1Password", "Vault", "1Password is on the deny list, so ironpet did not read it."),
            ("KeePassXC", "KeePassXC", "Database", "KeePassXC is on the deny list, so ironpet did not read it."),
            ("VaultNotes", "Vault Notes", "Notes", "VaultNotes is on the deny list, so ironpet did not read it."),
            ("msedge", "msedge", "InPrivate - Microsoft Edge", "This is a private browser window, so ironpet did not read it."),
            ("firefox", "firefox", "News - Mozilla Firefox Private Browsing", "This is a private browser window, so ironpet did not read it."),
            ("chrome", "chrome", "Shop - Google Chrome (Incognito)", "This is a private browser window, so ironpet did not read it."),
        ] {
            let app = App { id: id.into(), name: name.into(), window: 1, title: Some(title.into()) };
            let target = FakeTarget::new(app, empty_box());
            let host = FakeHost::draft("never", Mode::Reply);
            let (finish, display) = run(&target, &host, &privacy);
            assert_eq!(finish, Finish::Message(line.to_string()), "{id}");
            assert_eq!(target.reads(), 0, "{id}: the window is not read");
            assert!(host.sent.borrow().is_empty(), "{id}: nothing is sent");
            assert_eq!(*host.probes.borrow(), 0, "{id}: the server is not even asked");
            assert_eq!(*display.events.borrow(), [format!("message {line}")], "{id}");
        }
    }

    #[test]
    fn a_password_field_is_refused_and_so_is_a_window_with_no_field() {
        let target = FakeTarget::new(chat(), Focus::Secure);
        let host = FakeHost::draft("never", Mode::Reply);
        let (finish, _) = run(&target, &host, &Privacy::default());
        assert_eq!(finish, Finish::Message(SECURE_FIELD.into()));
        assert_eq!(target.reads(), 0);
        assert!(host.sent.borrow().is_empty());
        let none = FakeTarget::new(chat(), Focus::None);
        assert_eq!(run(&none, &host, &Privacy::default()).0, Finish::Message(NO_FIELD.into()));
        let mut nowhere = FakeTarget::new(chat(), empty_box());
        *nowhere.app.get_mut() = None;
        assert_eq!(run(&nowhere, &host, &Privacy::default()).0, Finish::Message(NO_WINDOW.into()));
        assert_eq!(nowhere.reads(), 0);
    }

    #[test]
    fn the_address_is_checked_after_the_read_and_before_the_text_leaves_the_computer() {
        let browser = App { id: "chrome".into(), name: "chrome".into(), window: 3, title: Some("Vault - Google Chrome".into()) };
        let mut target = FakeTarget::new(browser.clone(), empty_box());
        target.window = Some(WindowText { url: Some("https://my.bitwarden.com/vault".into()), ..window_text() });
        let host = FakeHost::draft("never", Mode::Reply);
        let (finish, _) = run(&target, &host, &Privacy::default());
        assert_eq!(finish, Finish::Message("my.bitwarden.com is on the deny list, so ironpet did not read it.".into()));
        assert_eq!(target.reads(), 1, "the address is only known once the window is read");
        assert!(host.sent.borrow().is_empty(), "the text did not leave");
        // A browser window with no address fails closed.
        let mut missing = FakeTarget::new(browser, empty_box());
        missing.window = Some(WindowText { url: None, ..window_text() });
        let host = FakeHost::draft("never", Mode::Reply);
        assert_eq!(run(&missing, &host, &Privacy::default()).0, Finish::Message("ironpet may not read this window.".into()));
        assert!(host.sent.borrow().is_empty());
        // A page address of an ordinary web page passes, and so does an editor with an internal page.
        let mut page = FakeTarget::new(App { id: "msedge".into(), name: "msedge".into(), window: 4, title: Some("Mail - Microsoft Edge".into()) }, empty_box());
        page.window = Some(WindowText { url: Some("https://mail.example.test/inbox".into()), ..window_text() });
        let host = FakeHost::draft("Ok.", Mode::Reply);
        assert_eq!(run(&page, &host, &Privacy::default()).0, Finish::Written);
        let mut editor = FakeTarget::new(App { id: "Code".into(), name: "Code".into(), window: 5, title: Some("notes.md".into()) }, empty_box());
        editor.window = Some(WindowText { url: Some("file:///C:/notes.md".into()), ..window_text() });
        let host = FakeHost::draft("Ok.", Mode::Reply);
        assert_eq!(run(&editor, &host, &Privacy::default()).0, Finish::Written, "an internal page is no reason to refuse a non-browser");
    }

    // S6
    #[test]
    fn a_field_that_takes_neither_the_value_nor_the_keys_gets_the_draft_on_the_clipboard() {
        let mut target = FakeTarget::new(chat(), empty_box());
        target.whole_ok = false;
        target.paste_ok = false;
        let host = FakeHost::draft("Sure, see you then.", Mode::Reply);
        let (finish, display) = run(&target, &host, &Privacy::default());
        assert_eq!(finish, Finish::Copied);
        assert_eq!(target.clipboard.borrow().as_deref(), Some("Sure, see you then."));
        assert_eq!(*display.events.borrow(), ["working true".to_string(), format!("message {COPIED}")]);
        assert_eq!(COPIED, "Copied. Paste it with Ctrl+V; ironpet could not type it here.");
        assert_eq!(host.results.borrow()[0].1, "copied");
        // With the clipboard failing too, the line says so and the run is reported as skipped.
        let mut stuck = FakeTarget::new(chat(), empty_box());
        stuck.whole_ok = false;
        stuck.paste_ok = false;
        stuck.copy_ok = false;
        let host = FakeHost::draft("Sure.", Mode::Reply);
        assert_eq!(run(&stuck, &host, &Privacy::default()).0, Finish::Message(NOT_WRITTEN.into()));
        assert_eq!(host.results.borrow()[0].1, "skipped");
    }

    // S9
    #[test]
    fn a_server_without_the_compose_route_gets_the_newer_ironpet_line_and_nothing_is_read() {
        let target = FakeTarget::new(chat(), empty_box());
        let mut host = FakeHost::draft("never", Mode::Reply);
        host.old = true;
        let (finish, display) = run(&target, &host, &Privacy::default());
        assert_eq!(finish, Finish::Message("Reply drafts need a newer ironpet on the server.".into()));
        assert_eq!(target.reads(), 0);
        assert!(host.sent.borrow().is_empty());
        assert_eq!(*display.events.borrow(), ["message Reply drafts need a newer ironpet on the server."]);
        // The route going missing during the call reads the same.
        let target = FakeTarget::new(chat(), empty_box());
        let host = FakeHost { compose_result: RefCell::new(Some(Err(HostError::Old))), ..FakeHost::draft("x", Mode::Reply) };
        assert_eq!(run(&target, &host, &Privacy::default()).0, Finish::Message(OLD_SERVER.into()));
    }

    #[test]
    fn a_404_is_an_old_server_and_the_servers_own_refusal_is_shown_as_it_is() {
        let api = |status: u16, message: &str| ClientError::Api { status, code: String::new(), message: message.into(), retry_after: None };
        assert_eq!(host_error(&api(404, "Not Found")), HostError::Old);
        assert_eq!(host_error(&api(403, "Only a phone or a desktop app paired with Studio Mac can do this.")), HostError::Refused("Only a phone or a desktop app paired with Studio Mac can do this.".into()));
        assert_eq!(host_error(&api(403, "1Password is on the deny list, so ironpet did not read it.")), HostError::Refused("1Password is on the deny list, so ironpet did not read it.".into()));
        assert!(matches!(host_error(&api(429, "slow down")), HostError::Failed(_)));
        assert!(matches!(host_error(&ClientError::Transport("down".into())), HostError::Failed(_)));
    }

    #[test]
    fn the_servers_answers_are_read_into_what_the_flow_does() {
        assert_eq!(parse_answer(&json!({"outcome": "draft", "text": "Hi", "mode": "rewrite"})), Ok(Answer::Draft { text: "Hi".into(), mode: Mode::Rewrite }));
        assert_eq!(parse_answer(&json!({"outcome": "no_reply", "message": "Nothing to fill in here"})), Ok(Answer::NoReply("Nothing to fill in here".into())));
        assert_eq!(parse_answer(&json!({"outcome": "message", "message": "No draft: the agent is not installed"})), Ok(Answer::Message("No draft: the agent is not installed".into())));
        assert_eq!(parse_answer(&json!({"outcome": "cancelled"})), Ok(Answer::Cancelled));
        assert!(parse_answer(&json!({"outcome": "draft", "text": "", "mode": "reply"})).is_err());
        assert!(parse_answer(&json!({"outcome": "draft", "text": "Hi", "mode": "sideways"})).is_err());
        assert!(parse_answer(&json!({"outcome": "weird"})).is_err());
        assert!(parse_answer(&json!({})).is_err());
        for (text, mode) in [("reply", Mode::Reply), ("instruction", Mode::Instruction), ("rewrite", Mode::Rewrite)] {
            assert_eq!(Mode::parse(text), Some(mode));
        }
        assert!(Mode::Rewrite.replaces_selection() && !Mode::Instruction.replaces_selection() && !Mode::Reply.replaces_selection());
    }

    #[test]
    fn the_agents_own_line_and_the_no_reply_answer_show_without_a_write() {
        let target = FakeTarget::new(chat(), empty_box());
        let host = FakeHost::answering(Answer::Message("No draft: the agent is not installed".into()));
        let (finish, _) = run(&target, &host, &Privacy::default());
        assert_eq!(finish, Finish::Message("No draft: the agent is not installed".into()));
        assert!(!target.calls().iter().any(|c| c.starts_with("write")));
        let target = FakeTarget::new(chat(), empty_box());
        let host = FakeHost::answering(Answer::NoReply("Nothing to fill in here".into()));
        assert_eq!(run(&target, &host, &Privacy::default()).0, Finish::NoReply);
    }

    #[test]
    fn the_overlay_frame_is_in_points_from_physical_pixels() {
        let r = points(300.0, 450.0, 900.0, 90.0, 1.5);
        assert_eq!((r.x, r.y, r.width, r.height), (200.0, 300.0, 600.0, 60.0));
        let same = points(10.0, 20.0, 30.0, 40.0, 0.0);
        assert_eq!((same.x, same.width), (10.0, 30.0), "a scale of zero is read as one");
    }

    #[test]
    fn two_drafts_get_two_ids() {
        assert_ne!(new_id(), new_id());
    }
}
