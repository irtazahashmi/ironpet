//! Dashboards: small apps the pet writes at the user's request. The host runs each script and sends the finished view, a tree of
//! nodes, so the desktop draws native components and never runs a script. This module reads the wire shapes of
//! `docs/protocol.md` ("dashboards"), keeps the state of the controls and fields between two views, orders what the person sends
//! back, and words the approval card. The Mac's `DashboardModels.swift` and `DashboardNodeView.swift` are the reference. No GUI
//! code, so a test can drive it.

use std::collections::{HashMap, VecDeque};
use std::io::Read;

use serde::Deserialize;
use serde_json::{json, Value};

use crate::client::{host_message, Client};

/// The longest text a field sends, in characters. The host refuses a longer one.
pub const MAX_VALUE_LENGTH: usize = 10_000;

/// One action of an `item`: a label and the id of the handler it runs.
#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
#[serde(default)]
pub struct ItemAction {
    pub label: String,
    /// `good`, `warn`, `bad` or `info`.
    pub tone: Option<String>,
    pub symbol: Option<String>,
    pub action: Option<String>,
}

/// One element of a view. `kind` is `column`, `row`, `card`, `text`, `stat`, `list`, `item`, `table`, `chart`, `button`, `divider`,
/// `markdown`, `web`, `terminal`, `textfield`, `search`, `sheet`, `image`, `progress`, `toggle`, `picker`, `datepicker`, `stepper` or
/// `slider`, `tabs`, `more` and `range`, and `spacer` inside a row or column. A newer host may send others, which are skipped.
#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
#[serde(default)]
pub struct Node {
    #[serde(rename = "type")]
    pub kind: String,
    /// The content of a `text`, the source of a `markdown`, the title of a `card`, `chart`, `item` or `sheet`, the alt text of an
    /// `image` and the label of a `progress`. The title of `tabs` and the label of a `range`.
    pub text: Option<String>,
    /// `title`, `heading`, `caption` or `code` for a `text`. `menu` or `segmented` for a `picker`. `scroll` for a `row` that scrolls sideways
    /// at the natural width of its children.
    pub style: Option<String>,
    pub label: Option<String>,
    /// The number of a `stat`, the text of a field, the state of a control.
    pub value: Option<String>,
    pub caption: Option<String>,
    /// `good`, `warn`, `bad` or `info`.
    pub tone: Option<String>,
    pub badge: Option<String>,
    pub symbol: Option<String>,
    pub columns: Vec<String>,
    pub rows: Vec<Vec<String>>,
    pub points: Vec<f64>,
    pub labels: Vec<String>,
    /// `line` or `bar`.
    pub chart: Option<String>,
    /// The handler a click runs, or for a field the one that runs on each change.
    pub action: Option<String>,
    pub children: Vec<Node>,
    pub placeholder: Option<String>,
    /// The handler that runs when a field is submitted.
    pub submit: Option<String>,
    pub grow: Option<bool>,
    pub html: Option<String>,
    pub height: Option<f64>,
    pub command: Vec<String>,
    pub approved: Option<bool>,
    pub url: Option<String>,
    pub path: Option<String>,
    /// 0 to 1, or none for the indeterminate form.
    pub fraction: Option<f64>,
    pub actions: Vec<ItemAction>,
    pub options: Vec<String>,
    pub min: Option<f64>,
    pub max: Option<f64>,
    pub step: Option<f64>,
    /// For a `more`: how many children show before the "Show more" button.
    pub lines: Option<i64>,
}

// A view holds no NaN, so equality is total.
impl Eq for Node {}

#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
#[serde(default)]
pub struct Capability {
    /// `run`, `network`, `read`, `write` or `prompt`.
    pub kind: String,
    pub title: String,
    pub detail: String,
    pub is_new: bool,
}

fn decided_by_default() -> bool {
    true
}

/// A dashboard of the list.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
#[serde(default)]
pub struct Dashboard {
    pub id: String,
    pub title: String,
    /// An SF Symbol name, which the desktop does not draw.
    pub icon: String,
    /// `blue`, `indigo`, `purple`, `pink`, `red`, `orange`, `yellow`, `green`, `teal` or `gray`.
    pub color: String,
    pub shows_count: bool,
    pub count: Option<i64>,
    /// `approved`, or `pending` while something it declares waits for the person.
    pub approval: String,
    pub capabilities: Vec<Capability>,
    /// What waits for a decision. Sent back as `tokens` with Approve or Deny.
    pub pending_tokens: Vec<String>,
    /// False until the person was asked once. A host that sends nothing is a Mac that decided, as on the phone.
    #[serde(default = "decided_by_default")]
    pub decided: bool,
    /// The person refused something this dashboard declares. A host older than the field sends nothing.
    pub has_denied: bool,
    /// The node of the Mac that runs the dashboard. None from a host older than the field.
    pub host: Option<String>,
    /// The name of that Mac for the notice. None when the host does not know it.
    pub host_name: Option<String>,
}

impl Dashboard {
    /// Approve and Deny can be offered: something is pending and the host sent the list to decide on.
    pub fn can_decide(&self) -> bool {
        self.approval == "pending" && !self.pending_tokens.is_empty()
    }

    pub fn pending(&self) -> bool {
        self.approval == "pending"
    }
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
pub struct Confirm {
    pub id: String,
    pub text: String,
}

/// What a dashboard looks like now.
#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
#[serde(default)]
pub struct DashboardView {
    pub dashboard: Dashboard,
    pub root: Option<Node>,
    /// Why the script failed. None when `root` is set.
    pub error: Option<String>,
    pub updated: Option<String>,
    /// Set while the script waits for a yes or no.
    pub confirm: Option<Confirm>,
    /// True while the script is in a detail state, so Back sends `/back` instead of leaving.
    pub can_go_back: Option<bool>,
    /// "Runs on <name>, not reachable" while the host that runs the dashboard cannot be reached: `root` is the last view it logged.
    /// The view is read-only then.
    pub notice: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
pub struct Effect {
    /// `open` (a link), `file` (a path on the host) or `chat` (show the chat).
    pub kind: String,
    pub value: Option<String>,
}

/// What a click did. The host already carried out a prompt and a data change.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
#[serde(default)]
pub struct ClickResult {
    pub effects: Vec<Effect>,
    pub error: Option<String>,
}

#[derive(Debug, Deserialize)]
struct DashboardList {
    #[serde(default)]
    dashboards: Vec<Dashboard>,
}

// Request bodies.

/// `POST /v1/dashboards/:id/click`. A text or control value travels next to the handler id, cut to the host's limit.
pub fn click_body(handler: &str, value: Option<&str>) -> Value {
    match value {
        Some(v) => json!({ "handler": handler, "value": v.chars().take(MAX_VALUE_LENGTH).collect::<String>() }),
        None => json!({ "handler": handler }),
    }
}

/// `PATCH /v1/dashboards/:id`: the given fields only. A title is trimmed.
pub fn edit_body(title: Option<&str>, icon: Option<&str>, color: Option<&str>) -> Value {
    let mut body = serde_json::Map::new();
    if let Some(title) = title {
        body.insert("title".into(), json!(title.trim()));
    }
    if let Some(icon) = icon {
        body.insert("icon".into(), json!(icon));
    }
    if let Some(color) = color {
        body.insert("color".into(), json!(color));
    }
    Value::Object(body)
}

/// The longest dashboard name, in characters. The host refuses a longer one.
pub const MAX_TITLE: usize = 60;

/// A dashboard name as it is stored: trimmed, and None when it is empty or over `MAX_TITLE` characters.
pub fn clean_title(text: &str) -> Option<String> {
    let text = text.trim();
    (!text.is_empty() && text.chars().count() <= MAX_TITLE).then(|| text.to_string())
}

/// What the "Edit dashboard" popup changes: only the fields that differ from the dashboard.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Edit {
    pub title: Option<String>,
    pub icon: Option<String>,
    pub color: Option<String>,
}

/// The fields of the "Edit dashboard" popup. Nothing reaches the model or the host until Done, so dropping the form is Cancel.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EditForm {
    original: (String, String, String),
    pub title: String,
    pub icon: String,
    pub color: String,
}

impl EditForm {
    pub fn new(title: &str, icon: &str, color: &str) -> Self {
        Self {
            original: (title.to_string(), icon.to_string(), color.to_string()),
            title: title.to_string(),
            icon: icon.to_string(),
            color: color.to_string(),
        }
    }

    /// Done is on when the name is valid.
    pub fn can_save(&self) -> bool {
        clean_title(&self.title).is_some()
    }

    /// The changed fields, or None when Done has nothing to send: no field differs, or the name is not valid.
    pub fn change(&self) -> Option<Edit> {
        let title = clean_title(&self.title)?;
        let edit = Edit {
            title: (title != self.original.0).then_some(title),
            icon: (self.icon != self.original.1).then(|| self.icon.clone()),
            color: (self.color != self.original.2).then(|| self.color.clone()),
        };
        (edit.title.is_some() || edit.icon.is_some() || edit.color.is_some()).then_some(edit)
    }
}

/// `POST /v1/dashboards/:id/answer`.
pub fn answer_body(confirm: &str, yes: bool) -> Value {
    json!({ "confirm": confirm, "yes": yes })
}

/// `POST /v1/dashboards/:id/approve` and `/deny`: the pending list the person saw. The host refuses a list that is no longer the
/// pending one.
pub fn decision_body(tokens: &[String]) -> Value {
    json!({ "tokens": tokens })
}

impl Client {
    /// `GET /v1/dashboards`.
    pub fn dashboards(&self) -> Result<Vec<Dashboard>, crate::client::ClientError> {
        Ok(self.get::<DashboardList>("/v1/dashboards")?.dashboards)
    }

    /// `GET /v1/dashboards/:id/view`. The host starts the dashboard's script on the first call.
    pub fn dashboard_view(&self, id: &str) -> Result<DashboardView, crate::client::ClientError> {
        self.get(&format!("/v1/dashboards/{}/view", crate::client::path_segment(id)))
    }

    /// `POST /v1/dashboards/:id/click`.
    pub fn dashboard_click(&self, id: &str, handler: &str, value: Option<&str>) -> Result<ClickResult, crate::client::ClientError> {
        self.post(&format!("/v1/dashboards/{}/click", crate::client::path_segment(id)), click_body(handler, value))
    }

    /// `POST /v1/dashboards/:id/back`.
    pub fn dashboard_back(&self, id: &str) -> Result<ClickResult, crate::client::ClientError> {
        self.post(&format!("/v1/dashboards/{}/back", crate::client::path_segment(id)), json!({}))
    }

    /// `POST /v1/dashboards/:id/answer`.
    pub fn dashboard_answer(&self, id: &str, confirm: &str, yes: bool) -> Result<(), crate::client::ClientError> {
        self.post::<Value>(&format!("/v1/dashboards/{}/answer", crate::client::path_segment(id)), answer_body(confirm, yes))
            .map(|_| ())
    }

    /// `POST /v1/dashboards/:id/close`: the host stops the dashboard's instance and timers.
    pub fn dashboard_close(&self, id: &str) -> Result<(), crate::client::ClientError> {
        self.post::<Value>(&format!("/v1/dashboards/{}/close", crate::client::path_segment(id)), json!({}))
            .map(|_| ())
    }

    /// `PATCH /v1/dashboards/:id`: a new name, icon or colour. Only the given fields go in the body.
    pub fn dashboard_edit(&self, id: &str, title: Option<&str>, icon: Option<&str>, color: Option<&str>) -> Result<(), crate::client::ClientError> {
        self.patch::<Value>(&format!("/v1/dashboards/{}", crate::client::path_segment(id)), edit_body(title, icon, color)).map(|_| ())
    }

    /// `DELETE /v1/dashboards/:id` (desktop only).
    pub fn dashboard_delete(&self, id: &str) -> Result<(), crate::client::ClientError> {
        self.delete::<Value>(&format!("/v1/dashboards/{}", crate::client::path_segment(id))).map(|_| ())
    }

    /// `GET /v1/dashboards/:id/script` (desktop only): the dashboard's code file on the host.
    pub fn dashboard_script(&self, id: &str) -> Result<String, crate::client::ClientError> {
        #[derive(Deserialize)]
        struct Script {
            path: String,
        }
        Ok(self.get::<Script>(&format!("/v1/dashboards/{}/script", crate::client::path_segment(id)))?.path)
    }

    /// `POST /v1/dashboards/:id/reset-approval` (desktop only): forgets every decision, so the dashboard asks again. Answers the dashboard.
    pub fn dashboard_reset_approval(&self, id: &str) -> Result<Dashboard, crate::client::ClientError> {
        self.post(&format!("/v1/dashboards/{}/reset-approval", crate::client::path_segment(id)), json!({}))
    }

    /// `POST /v1/dashboards/:id/approve` or `/deny`, with the pending tokens the person saw. Answers the updated dashboard.
    pub fn dashboard_decide(&self, id: &str, allow: bool, tokens: &[String]) -> Result<Dashboard, crate::client::ClientError> {
        let verb = if allow { "approve" } else { "deny" };
        self.post(&format!("/v1/dashboards/{}/{verb}", crate::client::path_segment(id)), decision_body(tokens))
    }
}

// Colours and tones.

/// The colour a manifest names, as a 0xRRGGBB value. The system colours of the Mac, and blue for a name it does not know.
pub fn color_rgb(name: &str) -> u32 {
    match name {
        "indigo" => 0x5e5ce6,
        "purple" => 0xbf5af2,
        "pink" => 0xff375f,
        "red" => 0xff453a,
        "orange" => 0xff9f0a,
        "yellow" => 0xffd60a,
        "green" => 0x30d158,
        "teal" => 0x40c8e0,
        "gray" => 0x8e8e93,
        _ => 0x0a84ff,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Tone {
    /// The primary text colour.
    Neutral,
    Good,
    Warn,
    Bad,
    Info,
}

impl Tone {
    pub fn parse(tone: Option<&str>) -> Self {
        match tone {
            Some("good") => Self::Good,
            Some("warn") => Self::Warn,
            Some("bad") => Self::Bad,
            Some("info") => Self::Info,
            _ => Self::Neutral,
        }
    }
}

// The tree.

/// The path of a child: its parent's path and its index, such as `0.2.1`. The root is `0`.
pub fn child_path(parent: &str, index: usize) -> String {
    format!("{parent}.{index}")
}

impl Node {
    /// The children that draw in the page. A `sheet` is out of flow, like a fixed box.
    pub fn flow_children(&self) -> impl Iterator<Item = (usize, &Node)> {
        self.children.iter().enumerate().filter(|(_, c)| c.kind != "sheet")
    }

    /// True for the node kinds that hold state the person changes.
    pub fn is_control(&self) -> bool {
        matches!(self.kind.as_str(), "toggle" | "picker" | "datepicker" | "stepper" | "slider")
    }

    pub fn is_field(&self) -> bool {
        matches!(self.kind.as_str(), "textfield" | "search")
    }

    /// Whether a child takes an equal share of the leftover room: `grow`, or a `stat` or `picker` in a row unless `grow` is false.
    pub fn grows(&self, in_row: bool) -> bool {
        self.grow.unwrap_or(in_row && matches!(self.kind.as_str(), "stat" | "picker"))
    }

    /// A `row` with `style: "scroll"`: its children keep their natural width and never share leftover room, and the row scrolls sideways.
    pub fn scrolls(&self) -> bool {
        self.kind == "row" && self.style.as_deref() == Some("scroll")
    }
}

// The four components a client handles by itself: `tabs`, `more`, `range` and the scrolling `row`. The choices they make are pure
// functions here. The Mac's `DashboardLocalViews.swift` is the reference.

/// The index of the option of a `tabs` node that shows. A pick inside the options wins, then the option equal to `value`, then the first.
/// None when there are no options.
pub fn tabs_selected_index(node: &Node, picked: Option<usize>) -> Option<usize> {
    if node.options.is_empty() {
        return None;
    }
    if let Some(picked) = picked.filter(|p| *p < node.options.len()) {
        return Some(picked);
    }
    Some(node.value.as_ref().and_then(|v| node.options.iter().position(|o| o == v)).unwrap_or(0))
}

/// The child under the selected option, or none when the node has no such child.
pub fn tabs_selected_child(node: &Node, picked: Option<usize>) -> Option<&Node> {
    node.children.get(tabs_selected_index(node, picked)?)
}

/// How many children of a `more` node show before the button: `lines`, or 5 when it is missing or negative.
pub fn more_count(node: &Node) -> usize {
    node.lines.filter(|n| *n >= 0).map_or(5, |n| n as usize)
}

/// True when a `more` node has more children than its count, so the button shows.
pub fn more_has_button(node: &Node) -> bool {
    node.children.len() > more_count(node)
}

/// The children of a `more` node that show: the first `count` while collapsed, all of them once expanded.
pub fn more_visible(node: &Node, expanded: bool) -> impl Iterator<Item = (usize, &Node)> {
    let shown = if expanded || !more_has_button(node) { node.children.len() } else { more_count(node) };
    node.children.iter().enumerate().take(shown)
}

/// The button of a `more` node: `label` replaces "Show more", and "Show less" is fixed.
pub fn more_button_title(node: &Node, expanded: bool) -> String {
    if expanded {
        return "Show less".into();
    }
    node.label.clone().filter(|l| !l.is_empty()).unwrap_or_else(|| "Show more".into())
}

/// The limits of a `range` and its two ends, cut to the limits and in order. A missing or non-finite value falls back to 0, 1 and the
/// limits. Returns `(min, max, low, high)`.
pub fn range_bounds(node: &Node) -> (f64, f64, f64, f64) {
    let finite = |v: Option<f64>| v.filter(|v| v.is_finite());
    let (mut lo, mut hi) = (finite(node.min).unwrap_or(0.0), finite(node.max).unwrap_or(1.0));
    if lo > hi {
        std::mem::swap(&mut lo, &mut hi);
    }
    let a = finite(node.points.first().copied()).unwrap_or(lo).clamp(lo, hi);
    let b = finite(node.points.get(1).copied()).unwrap_or(hi).clamp(lo, hi);
    (lo, hi, a.min(b), a.max(b))
}

/// Where the filled part of a `range` starts and ends along the track, each from 0 to 1. A zero-width track fills nothing.
pub fn range_fractions(node: &Node) -> (f64, f64) {
    let (lo, hi, low, high) = range_bounds(node);
    let span = hi - lo;
    if span > 0.0 {
        ((low - lo) / span, (high - lo) / span)
    } else {
        (0.0, 0.0)
    }
}

/// "8 to 21". A whole number has no decimals, anything else at most two.
pub fn range_value_text(node: &Node) -> String {
    let (_, _, low, high) = range_bounds(node);
    let number = |v: f64| format_number((v * 100.0).round() / 100.0);
    format!("{} to {}", number(low), number(high))
}

/// Calls `visit` with each node of the tree and its path, parents first.
pub fn walk<'a>(node: &'a Node, path: &str, visit: &mut impl FnMut(&str, &'a Node)) {
    visit(path, node);
    for (ix, child) in node.children.iter().enumerate() {
        walk(child, &child_path(path, ix), visit);
    }
}

/// The `terminal` nodes the host approved, with their paths. Each one runs its command on the host while the dashboard is open.
pub fn terminals(root: &Node) -> Vec<(String, &Node)> {
    let mut found = Vec::new();
    walk(root, "0", &mut |path, node| {
        if node.kind == "terminal" && node.approved == Some(true) && node.command.first().is_some_and(|c| !c.is_empty()) {
            found.push((path.to_string(), node));
        }
    });
    found
}

/// The first open sheet of the tree, with its path. Only one is drawn.
pub fn first_sheet(root: &Node) -> Option<(String, &Node)> {
    let mut found = None;
    walk(root, "0", &mut |path, node| {
        if found.is_none() && node.kind == "sheet" {
            found = Some((path.to_string(), node));
        }
    });
    found
}

/// The paths and nodes of every field of the tree.
pub fn fields(root: &Node) -> Vec<(String, &Node)> {
    let mut found = Vec::new();
    walk(root, "0", &mut |path, node| {
        if node.is_field() {
            found.push((path.to_string(), node));
        }
    });
    found
}

// Fields.

/// Keeps the text a field holds while the script draws the view again. The field sends each text it holds, and the next view can
/// carry that text back in `value`. That is an echo and must not replace what the person typed since. A `value` the field never
/// sent is the script changing the text, such as a Clear button, and replaces it.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct InputEcho {
    /// What the field sent and the script has not shown back yet, oldest first.
    sent: Vec<String>,
    /// A text the script set. Putting it in the field would send it straight back, so the next change with this text is skipped once.
    adopted: Option<String>,
}

impl InputEcho {
    /// The field's text changed to `text`. True when it should be sent to the script.
    pub fn typed(&mut self, text: &str) -> bool {
        if self.adopted.as_deref() == Some(text) {
            self.adopted = None;
            return false;
        }
        self.adopted = None;
        self.sent.push(text.to_string());
        if self.sent.len() > 50 {
            self.sent.remove(0);
        }
        true
    }

    /// A view came back with `value`, and the field holds `current`. Returns the text the field should take, or None to keep it.
    pub fn shown(&mut self, value: &str, current: &str) -> Option<String> {
        if let Some(echoed) = self.sent.iter().rposition(|s| s == value) {
            self.sent.drain(..=echoed);
            return None;
        }
        self.sent.clear();
        if value == current {
            return None;
        }
        self.adopted = Some(value.to_string());
        Some(value.to_string())
    }
}

// Controls.

/// What the person set on a `toggle`, `picker`, `datepicker`, `stepper` or `slider` since the script last sent its `value`. A new
/// value from the script replaces it.
#[derive(Debug, Clone, Default)]
pub struct ControlState {
    /// The `value` each control had in the last view, by path.
    seen: HashMap<String, Option<String>>,
    local: HashMap<String, String>,
}

impl ControlState {
    /// Takes a new view: a control whose `value` changed drops the person's setting, and a control that is gone is forgotten.
    pub fn apply(&mut self, root: &Node) {
        let mut seen = HashMap::new();
        walk(root, "0", &mut |path, node| {
            if node.is_control() {
                if self.seen.get(path).is_some_and(|before| *before != node.value) {
                    self.local.remove(path);
                }
                seen.insert(path.to_string(), node.value.clone());
            }
        });
        self.local.retain(|path, _| seen.contains_key(path));
        self.seen = seen;
    }

    pub fn set(&mut self, path: &str, value: &str) {
        self.local.insert(path.to_string(), value.to_string());
    }

    /// The value to show: the person's, else the script's.
    pub fn value(&self, path: &str, node: &Node) -> String {
        self.local.get(path).cloned().or_else(|| node.value.clone()).unwrap_or_default()
    }
}

/// A number as the script reads it: `3`, not `3.0`.
pub fn format_number(number: f64) -> String {
    if number == number.round() && number.abs() < 1e15 {
        format!("{}", number as i64)
    } else {
        format!("{number}")
    }
}

/// The value one press of + (`direction` 1) or - (`direction` -1) gives a stepper, or None at the limit, where nothing is sent.
pub fn stepped(value: f64, direction: i32, min: Option<f64>, max: Option<f64>, step: Option<f64>) -> Option<f64> {
    let size = match step {
        Some(s) if s > 0.0 => s,
        _ => 1.0,
    };
    // Round away the error of repeated 0.1 steps, so 0.1 + 0.2 shows 0.3.
    let next = ((value + f64::from(direction) * size) * 1e9).round() / 1e9;
    if let Some(min) = min {
        if next < min {
            return (value > min).then_some(min);
        }
    }
    if let Some(max) = max {
        if next > max {
            return (value < max).then_some(max);
        }
    }
    Some(next)
}

/// The number a `stepper` or `slider` holds: its value, else its minimum, else 0.
pub fn number_of(node: &Node, value: &str) -> f64 {
    value.trim().parse().ok().or(node.min).unwrap_or(0.0)
}

/// The size of one press on a slider that has no `step`: a twentieth of its range.
pub fn slider_step(node: &Node) -> f64 {
    match node.step {
        Some(s) if s > 0.0 => s,
        _ => {
            let (lo, hi) = (node.min.unwrap_or(0.0), node.max.unwrap_or(100.0));
            ((hi - lo).abs() / 20.0).max(f64::MIN_POSITIVE)
        }
    }
}

/// How far a slider is, from 0 to 1.
pub fn slider_fraction(node: &Node, value: f64) -> f64 {
    let (lo, hi) = (node.min.unwrap_or(0.0), node.max.unwrap_or(100.0));
    let (lo, hi) = if lo <= hi { (lo, hi) } else { (hi, lo) };
    if hi == lo {
        0.0
    } else {
        ((value - lo) / (hi - lo)).clamp(0.0, 1.0)
    }
}

// What the person sends.

/// One thing the person did that the host must run: a click, a change of a field or control, or a submit.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Outgoing {
    pub handler: String,
    /// None for a click.
    pub value: Option<String>,
    /// A change of a field or control. A later change of the same handler replaces one that waits.
    pub change: bool,
}

impl Outgoing {
    pub fn click(handler: &str) -> Self {
        Self { handler: handler.into(), value: None, change: false }
    }

    pub fn change(handler: &str, value: &str) -> Self {
        Self { handler: handler.into(), value: Some(value.into()), change: true }
    }

    pub fn submit(handler: &str, value: &str) -> Self {
        Self { handler: handler.into(), value: Some(value.into()), change: false }
    }
}

/// Sends what the person did one at a time, in the order they did it. Two calls in flight can arrive in either order, which would
/// leave the script with an older text than the field shows. Changes to one handler that wait behind a send collapse into the newest
/// one. A click or a submit keeps its place after the changes before it.
#[derive(Debug, Clone, Default)]
pub struct SendQueue {
    pending: VecDeque<Outgoing>,
    sending: bool,
}

impl SendQueue {
    pub fn push(&mut self, event: Outgoing) {
        match self.pending.back_mut() {
            Some(last) if event.change && last.change && last.handler == event.handler => *last = event,
            _ => self.pending.push_back(event),
        }
    }

    /// The next event to send, and the queue is then busy until `finished`. None while a send runs or nothing waits.
    pub fn take_next(&mut self) -> Option<Outgoing> {
        if self.sending {
            return None;
        }
        let next = self.pending.pop_front()?;
        self.sending = true;
        Some(next)
    }

    /// The send that `take_next` handed out ended.
    pub fn finished(&mut self) {
        self.sending = false;
    }

    pub fn busy(&self) -> bool {
        self.sending || !self.pending.is_empty()
    }

    pub fn waiting(&self) -> usize {
        self.pending.len()
    }
}

/// "Updated now" while the view is under a minute old, else "Updated 5 min. ago".
pub fn updated_label(updated: &str, now: i64) -> Option<String> {
    let ago = crate::inbox::ago(updated, now)?;
    Some(if ago == "just now" { "Updated now".into() } else { format!("Updated {ago}") })
}

// The icons a dashboard can have.

/// The symbols the Mac's icon picker offers: the SF Symbol name a dashboard stores, the words the search matches, and the bundled icon
/// the desktop draws for it. The first eight are the "Suggested" group.
pub const SYMBOLS: [(&str, &str, &str); 43] = [
    ("rectangle.split.3x1", "board kanban columns work", "icons/dash-board.svg"),
    ("square.grid.2x2", "grid apps dashboard", "icons/dash-grid.svg"),
    ("chart.bar", "chart bars graph stats", "icons/dash-chart-bar.svg"),
    ("chart.line.uptrend.xyaxis", "chart line trend graph", "icons/dash-chart-line.svg"),
    ("chart.pie", "chart pie share", "icons/dash-chart-pie.svg"),
    ("list.bullet", "list items todo", "icons/dash-list.svg"),
    ("tablecells", "table grid spreadsheet", "icons/dash-table.svg"),
    ("gauge.with.dots.needle.67percent", "gauge meter speed", "icons/dash-gauge.svg"),
    ("briefcase", "work job office", "icons/dash-briefcase.svg"),
    ("hammer", "build tools fix", "icons/dash-hammer.svg"),
    ("terminal", "command shell code", "icons/dash-terminal.svg"),
    ("server.rack", "server host ops", "icons/dash-server.svg"),
    ("cloud", "cloud weather deploy", "icons/dash-cloud.svg"),
    ("arrow.triangle.branch", "git branch merge", "icons/dash-branch.svg"),
    ("arrow.triangle.pull", "pull request git review", "icons/dash-pull.svg"),
    ("bolt", "power fast energy", "icons/dash-bolt.svg"),
    ("shippingbox", "release package ship", "icons/dash-box.svg"),
    ("tag", "label version release", "icons/dash-tag.svg"),
    ("flag", "milestone goal", "icons/dash-flag.svg"),
    ("star", "favourite important", "icons/dash-star.svg"),
    ("flame", "hot trending fire", "icons/dash-flame.svg"),
    ("leaf", "green health nature", "icons/dash-leaf.svg"),
    ("globe", "web world network", "icons/dash-globe.svg"),
    ("calendar", "date schedule plan", "icons/dash-calendar.svg"),
    ("cart", "shop buy money", "icons/dash-cart.svg"),
    ("creditcard", "money pay cost budget", "icons/dash-card.svg"),
    ("house", "home", "icons/dash-house.svg"),
    ("heart", "health love", "icons/dash-heart.svg"),
    ("doc.text", "document notes write", "icons/dash-doc.svg"),
    ("folder", "files project", "icons/folder.svg"),
    ("book", "read docs wiki", "icons/dash-book.svg"),
    ("cup.and.saucer", "coffee break", "icons/dash-cup.svg"),
    ("tray", "inbox mail", "icons/dash-tray.svg"),
    ("bell", "alerts notify", "icons/dash-bell-sym.svg"),
    ("person.2", "people team agents", "icons/dash-people.svg"),
    ("clock", "time hours timer", "icons/dash-clock.svg"),
    ("checklist", "tasks done checks", "icons/dash-checklist.svg"),
    ("magnifyingglass", "search find", "icons/dash-search-sym.svg"),
    ("lock", "security secret", "icons/dash-lock.svg"),
    ("ant", "bug error", "icons/dash-bug.svg"),
    ("wrench.and.screwdriver", "settings tools fix", "icons/dash-tools.svg"),
    ("map", "location travel", "icons/dash-map.svg"),
    ("airplane", "travel flight", "icons/dash-plane.svg"),
];

/// Symbols an agent may choose that the picker does not list.
const MORE_SYMBOLS: [(&str, &str); 31] = [
    ("trophy", "icons/sym-trophy.svg"),
    ("character.book.closed", "icons/sym-letter-book.svg"),
    ("lock.shield", "icons/sym-lock-shield.svg"),
    ("person.crop.circle.badge.exclamationmark", "icons/sym-person-alert.svg"),
    ("person.crop.circle", "icons/person-circle.svg"),
    ("person.text.rectangle", "icons/person-circle.svg"),
    ("person", "icons/person.svg"),
    ("paperplane", "icons/sym-paperplane.svg"),
    ("eye.slash", "icons/sym-eye-slash.svg"),
    ("eye", "icons/eye.svg"),
    ("lock.open", "icons/sym-lock-open.svg"),
    ("safari", "icons/sym-compass.svg"),
    ("smallcircle.filled.circle", "icons/sym-dot-circle.svg"),
    ("chevron.left", "icons/chevron-left.svg"),
    ("chevron.right", "icons/chevron-right.svg"),
    ("chevron.up", "icons/chevron-up.svg"),
    ("chevron.down", "icons/chevron-down.svg"),
    ("bubble", "icons/bubble.svg"),
    ("arrow.clockwise", "icons/refresh.svg"),
    ("arrow.up.forward", "icons/arrow-up-right.svg"),
    ("arrow.up.right", "icons/arrow-up-right.svg"),
    ("macwindow", "icons/window.svg"),
    ("checkmark.circle", "icons/check-circle.svg"),
    ("checkmark", "icons/check.svg"),
    ("xmark", "icons/x.svg"),
    ("wand.and.stars", "icons/wand.svg"),
    ("play", "icons/play.svg"),
    ("pause", "icons/pause.svg"),
    ("link", "icons/link.svg"),
    ("trash", "icons/trash.svg"),
    ("plus", "icons/plus.svg"),
];

/// Every symbol name with an icon, the picker's and the extra ones.
pub fn mapped_symbols() -> impl Iterator<Item = (&'static str, &'static str)> {
    SYMBOLS.iter().map(|(n, _, icon)| (*n, *icon)).chain(MORE_SYMBOLS.iter().copied())
}

/// The icon for a symbol, or None when the app has no drawing for it. A variant such as `briefcase.fill` gets its base symbol.
pub fn known_symbol_icon(symbol: &str) -> Option<&'static str> {
    let mut name = symbol;
    loop {
        let listed = SYMBOLS.iter().find(|(n, _, _)| *n == name).map(|(_, _, icon)| *icon);
        if let Some(icon) = listed.or_else(|| MORE_SYMBOLS.iter().find(|(n, _)| *n == name).map(|(_, icon)| *icon)) {
            return Some(icon);
        }
        name = name.rsplit_once('.')?.0;
    }
}

/// The icon for a stored symbol. A symbol the app has no drawing for gets the grid.
pub fn symbol_icon(symbol: &str) -> &'static str {
    known_symbol_icon(symbol).unwrap_or("icons/dash-grid.svg")
}

/// The symbols whose name or words contain every word of `query`, as the Mac's picker matches. An empty query lists them all.
pub fn matching_symbols(query: &str) -> Vec<(&'static str, &'static str)> {
    let terms: Vec<String> = query.to_lowercase().split_whitespace().map(String::from).collect();
    SYMBOLS
        .iter()
        .filter(|(name, words, _)| terms.iter().all(|t| name.to_lowercase().contains(t.as_str()) || words.contains(t.as_str())))
        .map(|(name, _, icon)| (*name, *icon))
        .collect()
}

/// The colour names the picker offers, in the Mac's order.
pub const COLOR_NAMES: [&str; 10] = ["blue", "indigo", "purple", "pink", "red", "orange", "yellow", "green", "teal", "gray"];

// The list and the approval card.

/// One row of the list.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Entry {
    pub id: String,
    pub title: String,
    /// The first letter of the title, drawn in place of the SF Symbol.
    pub initial: String,
    pub color: u32,
    /// The count the dashboard shows. None when it shows none or has none yet.
    pub count: Option<i64>,
    pub pending: bool,
}

pub fn entries(dashboards: &[Dashboard]) -> Vec<Entry> {
    dashboards
        .iter()
        .map(|d| Entry {
            id: d.id.clone(),
            title: d.title.clone(),
            initial: d.title.chars().next().map(|c| c.to_uppercase().collect()).unwrap_or_default(),
            color: color_rgb(&d.color),
            count: if d.shows_count { d.count } else { None },
            pending: d.pending(),
        })
        .collect()
}

/// The card for what a dashboard asks for and has not been allowed yet, in the Mac's and the phone's words.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ApprovalCard {
    pub title: String,
    pub intro: &'static str,
    pub capabilities: Vec<Capability>,
    /// Approve and Deny are offered.
    pub can_decide: bool,
    /// Under the buttons, or in their place when the host sent no list to decide on.
    pub note: &'static str,
}

pub fn approval_card(d: &Dashboard) -> ApprovalCard {
    let edit = d.decided && d.capabilities.iter().any(|c| c.is_new);
    let can_decide = d.can_decide();
    ApprovalCard {
        title: if edit { format!("Allow more for \"{}\"?", d.title) } else { format!("Add \"{}\"?", d.title) },
        intro: if edit {
            "The code changed and it now asks for more. The other capabilities were approved before."
        } else {
            "It runs only what you allow here. Until you approve, none of it runs."
        },
        capabilities: d.capabilities.clone(),
        can_decide,
        note: match (can_decide, edit) {
            (true, true) => "Deny keeps what you approved before. The new capabilities stay off.",
            (true, false) => "Deny adds the dashboard with none of these.",
            (false, _) => "This host does not send the list to decide on. Update ironpet on the host, or approve there.",
        },
    }
}

/// What the Capabilities sheet shows: the request while something waits, else what the dashboard may do.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CapabilitiesSheet {
    Decide(ApprovalCard),
    Review(CapabilitiesReview),
}

/// What a decided dashboard may run, with "Ask again" to be asked once more.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CapabilitiesReview {
    pub title: String,
    /// Whether what is listed is allowed.
    pub status: &'static str,
    pub capabilities: Vec<Capability>,
}

pub fn capabilities_sheet(d: &Dashboard) -> CapabilitiesSheet {
    if d.pending() {
        return CapabilitiesSheet::Decide(approval_card(d));
    }
    CapabilitiesSheet::Review(CapabilitiesReview {
        title: format!("What \"{}\" may do", d.title),
        status: if d.capabilities.is_empty() {
            "It asks for nothing."
        } else if d.has_denied {
            "You refused some of this. The rest is allowed. Ask again to decide once more."
        } else {
            "All of this is allowed. Ask again to decide once more."
        },
        capabilities: d.capabilities.clone(),
    })
}

/// The text of a dashboard that has no tree to draw.
pub fn empty_view_text(view: &DashboardView) -> &'static str {
    if view.root.is_none() && view.error.is_none() {
        "Nothing to show"
    } else {
        ""
    }
}

/// The page state: the list, the dashboard that is open, and what was sent.
#[derive(Debug, Default)]
pub struct DashboardsModel {
    /// None until the first read ends.
    list: Option<Result<Vec<Dashboard>, String>>,
    /// What the last failed read said. The last good list stays in `list` until a good read replaces it.
    list_error: Option<String>,
    open: Option<Open>,
}

/// The dashboard that is open.
#[derive(Debug)]
pub struct Open {
    pub id: String,
    /// None until the first view arrives.
    pub view: Option<Result<DashboardView, String>>,
    /// What the last click or Back said went wrong, in the host's words.
    pub notice: Option<String>,
    pub controls: ControlState,
    pub queue: SendQueue,
    /// What a decision said went wrong.
    pub decision_notice: Option<String>,
}

impl DashboardsModel {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn with_list(list: Vec<Dashboard>) -> Self {
        Self { list: Some(Ok(list)), list_error: None, open: None }
    }

    /// A good read replaces the list and clears the error. A failed read keeps a list that was loaded, so the sidebar rows do not
    /// vanish for one timeout, and only records the error. With no list yet, the failure is the list's state.
    pub fn apply_list(&mut self, list: Result<Vec<Dashboard>, String>) {
        match list {
            Ok(list) => {
                self.list = Some(Ok(list));
                self.list_error = None;
            }
            Err(e) => {
                if !matches!(self.list, Some(Ok(_))) {
                    self.list = Some(Err(e.clone()));
                }
                self.list_error = Some(e);
            }
        }
    }

    pub fn loaded(&self) -> bool {
        self.list.is_some()
    }

    /// The error of the last read, whether or not an earlier list is still shown.
    pub fn error(&self) -> Option<&str> {
        self.list_error.as_deref()
    }

    /// The error the page shows: only while no list is loaded. A poll that fails once over a good list is not news.
    pub fn page_error(&self) -> Option<&str> {
        match &self.list {
            Some(Err(e)) => Some(e),
            _ => None,
        }
    }

    /// Shows a new name, icon or colour at once, before the host's list comes back with it.
    pub fn apply_edit(&mut self, id: &str, title: Option<&str>, icon: Option<&str>, color: Option<&str>) {
        if let Some(d) = self.list.as_mut().and_then(|l| l.as_mut().ok()).and_then(|l| l.iter_mut().find(|d| d.id == id)) {
            if let Some(title) = title {
                d.title = title.trim().to_string();
            }
            if let Some(icon) = icon {
                d.icon = icon.to_string();
            }
            if let Some(color) = color {
                d.color = color.to_string();
            }
        }
    }

    pub fn dashboards(&self) -> &[Dashboard] {
        match &self.list {
            Some(Ok(list)) => list,
            _ => &[],
        }
    }

    pub fn open(&mut self, id: &str) {
        self.open = Some(Open {
            id: id.to_string(),
            view: None,
            notice: None,
            controls: ControlState::default(),
            queue: SendQueue::default(),
            decision_notice: None,
        });
    }

    pub fn open_id(&self) -> Option<&str> {
        self.open.as_ref().map(|o| o.id.as_str())
    }

    pub fn current(&self) -> Option<&Open> {
        self.open.as_ref()
    }

    pub fn current_mut(&mut self) -> Option<&mut Open> {
        self.open.as_mut()
    }

    /// Leaves the open dashboard. Returns its id so the caller can tell the host to close it.
    pub fn close(&mut self) -> Option<String> {
        self.open.take().map(|o| o.id)
    }

    /// A view for the open dashboard. One for another dashboard, from a read that was in flight when it was left, is dropped. A read
    /// that failed keeps the view that is shown and says why.
    pub fn apply_view(&mut self, id: &str, view: Result<DashboardView, String>) {
        let Some(open) = self.open.as_mut().filter(|o| o.id == id) else { return };
        match view {
            Ok(view) => {
                if let Some(root) = &view.root {
                    open.controls.apply(root);
                }
                // The list shows the count and the approval of the view's dashboard.
                if let Some(Ok(list)) = &mut self.list {
                    if let Some(entry) = list.iter_mut().find(|d| d.id == id) {
                        *entry = view.dashboard.clone();
                    }
                }
                open.view = Some(Ok(view));
            }
            Err(e) if matches!(open.view, Some(Ok(_))) => open.notice = Some(e),
            Err(e) => open.view = Some(Err(e)),
        }
    }

    /// What a click, change or Back answered: its error, and the effects the desktop carries out.
    pub fn apply_click(&mut self, result: Result<ClickResult, String>) -> Vec<Effect> {
        let Some(open) = self.open.as_mut() else { return vec![] };
        match result {
            Ok(done) => {
                open.notice = done.error;
                done.effects
            }
            Err(e) => {
                open.notice = Some(e);
                vec![]
            }
        }
    }

    /// The notice of the open view while it is read-only: the host that runs the dashboard cannot be reached and the view is the
    /// last one it logged. Taps, field changes, confirms, Approve and Deny do nothing until a view comes without it.
    pub fn read_only(&self) -> Option<&str> {
        match self.open.as_ref()?.view.as_ref()? {
            Ok(v) => v.notice.as_deref().filter(|n| !n.is_empty()),
            Err(_) => None,
        }
    }

    /// Queues what the person did. False, and nothing queued, while the view is read-only or no dashboard is open.
    pub fn send(&mut self, event: Outgoing) -> bool {
        if self.read_only().is_some() {
            return false;
        }
        let Some(open) = self.open.as_mut() else { return false };
        open.queue.push(event);
        true
    }

    /// Remembers what the person set on a control at once. False while the view is read-only.
    pub fn set_control(&mut self, path: &str, value: &str) -> bool {
        if self.read_only().is_some() {
            return false;
        }
        let Some(open) = self.open.as_mut() else { return false };
        open.controls.set(path, value);
        true
    }

    /// Back goes to the host, so it is not offered while the view is read-only.
    pub fn can_go_back(&self) -> bool {
        self.read_only().is_none()
            && matches!(self.open.as_ref().and_then(|o| o.view.as_ref()), Some(Ok(v)) if v.can_go_back == Some(true))
    }

    /// The question the script waits on. None while the view is read-only, since the answer would not reach the script.
    pub fn confirm(&self) -> Option<&Confirm> {
        if self.read_only().is_some() {
            return None;
        }
        match self.open.as_ref()?.view.as_ref()? {
            Ok(v) => v.confirm.as_ref(),
            Err(_) => None,
        }
    }

    /// The dashboard and the list a decision sends. None while the view is read-only or nothing is pending.
    pub fn decision(&self) -> Option<(String, Vec<String>)> {
        if self.read_only().is_some() {
            return None;
        }
        let open = self.open.as_ref()?;
        let Some(Ok(view)) = &open.view else { return None };
        view.dashboard.can_decide().then(|| (open.id.clone(), view.dashboard.pending_tokens.clone()))
    }

    /// The person answered. The question leaves the view at once, so the dialog does not show twice.
    pub fn answered(&mut self) {
        if let Some(Some(Ok(view))) = self.open.as_mut().map(|o| o.view.as_mut()) {
            view.confirm = None;
        }
    }

    /// A decision came back: the dashboard it changed replaces the one of the list and the open view.
    pub fn apply_decision(&mut self, result: Result<Dashboard, String>) {
        let Some(open) = self.open.as_mut() else { return };
        match result {
            Ok(updated) => {
                open.decision_notice = None;
                if let Some(Ok(view)) = open.view.as_mut() {
                    view.dashboard = updated.clone();
                }
                if let Some(Ok(list)) = &mut self.list {
                    if let Some(entry) = list.iter_mut().find(|d| d.id == updated.id) {
                        *entry = updated;
                    }
                }
            }
            Err(e) => open.decision_notice = Some(e),
        }
    }
}

/// The text of a refused decision. A conflict means the request changed after it was shown.
pub fn decision_error(error: &crate::client::ClientError) -> String {
    match error {
        crate::client::ClientError::Api { status: 409, .. } => {
            "This request changed on the host. Look at it again before you decide.".into()
        }
        other => host_message(other),
    }
}

// Pictures.

/// The most bytes of one picture the desktop downloads.
pub const MAX_IMAGE_BYTES: usize = 5 * 1024 * 1024;

/// How long a picture may take, connecting and reading together.
pub const IMAGE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(10);

/// True for an address the desktop loads a picture from: http or https with a host. A `file:`, `data:` or relative address is not
/// fetched, so the alt text stands in.
pub fn image_url_ok(url: &str) -> bool {
    match url::Url::parse(url.trim()) {
        Ok(parsed) => matches!(parsed.scheme(), "http" | "https") && parsed.host_str().is_some_and(|h| !h.is_empty()),
        Err(_) => false,
    }
}

/// The address of an `image` node when the desktop can load it.
pub fn image_source(node: &Node) -> Option<&str> {
    if node.kind != "image" {
        return None;
    }
    node.url.as_deref().map(str::trim).filter(|u| image_url_ok(u))
}

/// The addresses of every loadable picture of the tree, each once.
pub fn image_urls(root: &Node) -> Vec<String> {
    let mut found: Vec<String> = Vec::new();
    walk(root, "0", &mut |_, node| {
        if let Some(url) = image_source(node) {
            if !found.iter().any(|f| f == url) {
                found.push(url.to_string());
            }
        }
    });
    found
}

/// Why a picture did not load. The view shows the alt text for each.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ImageError {
    BadUrl,
    TooLarge,
    Failed(String),
}

/// Reads at most `limit` bytes. A source with more is `TooLarge`, so a host cannot fill memory.
pub fn read_capped(mut reader: impl std::io::Read, limit: usize) -> Result<Vec<u8>, ImageError> {
    let mut bytes = Vec::new();
    (&mut reader)
        .take(limit as u64 + 1)
        .read_to_end(&mut bytes)
        .map_err(|e| ImageError::Failed(e.to_string()))?;
    if bytes.len() > limit {
        return Err(ImageError::TooLarge);
    }
    Ok(bytes)
}

/// Downloads a picture: 10 seconds in all, 5 MiB at most. Blocks, so the caller runs it off the UI thread.
pub fn fetch_image(url: &str) -> Result<Vec<u8>, ImageError> {
    fetch_image_limited(url, MAX_IMAGE_BYTES, IMAGE_TIMEOUT)
}

fn fetch_image_limited(url: &str, limit: usize, timeout: std::time::Duration) -> Result<Vec<u8>, ImageError> {
    if !image_url_ok(url) {
        return Err(ImageError::BadUrl);
    }
    let agent = ureq::AgentBuilder::new().timeout(timeout).redirects(3).build();
    let response = agent.get(url.trim()).call().map_err(|e| ImageError::Failed(e.to_string()))?;
    if response.header("Content-Length").and_then(|v| v.trim().parse::<usize>().ok()).is_some_and(|n| n > limit) {
        return Err(ImageError::TooLarge);
    }
    read_capped(response.into_reader(), limit)
}

/// The grid a `table` node draws: the column count (the longer of the header and the longest row) and every row padded with empty cells to that count.
pub fn table_grid(columns: &[String], rows: &[Vec<String>]) -> (usize, Vec<Vec<String>>) {
    let count = rows.iter().map(Vec::len).fold(columns.len(), usize::max);
    let padded = rows
        .iter()
        .map(|row| {
            let mut cells = row.clone();
            cells.resize(count, String::new());
            cells
        })
        .collect();
    (count, padded)
}

#[cfg(test)]
mod tests {
    #[test]
    fn every_mapped_symbol_has_an_icon_file_and_variants_use_the_base_symbol() {
        let folder = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../app/assets");
        for (name, icon) in mapped_symbols() {
            assert!(folder.join(icon).is_file(), "{name} points at {icon}, which is not in app/assets");
            assert_eq!(known_symbol_icon(name), Some(icon), "{name}");
        }
        assert_eq!(known_symbol_icon("briefcase.fill"), known_symbol_icon("briefcase"));
        assert!(known_symbol_icon("briefcase").is_some());
        assert_eq!(known_symbol_icon("trophy.fill"), Some("icons/sym-trophy.svg"));
        assert_eq!(known_symbol_icon("person.crop.circle.fill"), known_symbol_icon("person.crop.circle"));
        assert_eq!(known_symbol_icon("eye.slash.fill"), known_symbol_icon("eye.slash"));
        assert_eq!(known_symbol_icon("no.such.symbol"), None);
        assert_eq!(known_symbol_icon(""), None);
        assert_eq!(symbol_icon("no.such.symbol"), "icons/dash-grid.svg");
    }

    #[test]
    fn a_table_grid_pads_short_rows_and_widens_to_the_longest_row() {
        let text = |cells: &[&str]| cells.iter().map(|c| c.to_string()).collect::<Vec<_>>();
        let header = text(&["#", "Name", "Runs"]);
        let (count, rows) = table_grid(&header, &[text(&["1", "Aero"]), text(&["2", "", "9"]), text(&[])]);
        assert_eq!(count, 3);
        assert_eq!(rows, [text(&["1", "Aero", ""]), text(&["2", "", "9"]), text(&["", "", ""])]);
        let (count, rows) = table_grid(&header, &[text(&["1", "Aero", "3", "extra"]), text(&["2"])]);
        assert_eq!(count, 4, "a row longer than the header adds a column");
        assert_eq!(rows[1], text(&["2", "", "", ""]));
        let (count, rows) = table_grid(&[], &[text(&["a", "b"]), text(&["c"])]);
        assert_eq!((count, rows[1].clone()), (2, text(&["c", ""])), "no header");
        assert_eq!(table_grid(&header, &[]), (3, vec![]), "no rows keeps the header's columns");
        assert_eq!(table_grid(&[], &[]), (0, vec![]));
    }

    use super::*;
    use crate::client::fake::serve;

    /// A view with one node of every kind the Mac draws, in the shapes the host writes.
    const EVERY_KIND: &str = r##"{
      "dashboard": {"id":"d1","title":"Release board","icon":"rectangle.split.3x1","color":"indigo","shows_count":true,"count":3,
                    "approval":"approved","capabilities":[],"pending_tokens":[],"decided":true},
      "root": {"type":"column","children":[
        {"type":"text","text":"Release board","style":"title","tone":"good"},
        {"type":"row","children":[
          {"type":"stat","label":"Open PRs","value":"12","caption":"2 new","tone":"warn"},
          {"type":"stat","label":"Failing","value":"1","grow":false},
          {"type":"spacer"},
          {"type":"button","label":"Refresh","symbol":"arrow.clockwise","action":"refresh","tone":"info"}
        ]},
        {"type":"card","text":"Next steps","badge":"Draft","caption":"Due Friday","action":"open-card","children":[
          {"type":"text","text":"Cut the branch","style":"caption"}]},
        {"type":"list","children":[
          {"type":"item","text":"Fix the login test","caption":"ironpet","badge":"#376","symbol":"ant","tone":"bad","action":"open-376",
           "actions":[{"label":"Close","tone":"bad","symbol":"xmark","action":"close-376"},{"label":"No action"}]}
        ]},
        {"type":"table","columns":["PR","State"],"rows":[["#376","Open"],["#377","Merged"]]},
        {"type":"chart","text":"Builds","chart":"bar","points":[3,5,2.5],"labels":["Mon","Tue","Wed"],"tone":"info"},
        {"type":"divider"},
        {"type":"markdown","text":"**Done** in `main`"},
        {"type":"web","html":"<p>Hi</p>","height":120},
        {"type":"terminal","command":["htop"],"approved":false},
        {"type":"textfield","value":"abc","placeholder":"Title","action":"title-changed","submit":"title-submit"},
        {"type":"search","placeholder":"Search","action":"q"},
        {"type":"image","url":"https://example.com/a.png","path":"a.png","text":"A build graph"},
        {"type":"progress","fraction":0.4,"text":"Uploading","tone":"good"},
        {"type":"progress"},
        {"type":"toggle","label":"Notify me","value":"true","action":"notify"},
        {"type":"picker","label":"Range","style":"segmented","options":["Day","Week"],"value":"Day","action":"range"},
        {"type":"datepicker","label":"Due","value":"2026-12-24","action":"due"},
        {"type":"stepper","label":"Count","value":"3","min":0,"max":10,"step":1,"action":"count"},
        {"type":"slider","label":"Volume","value":"40","min":0,"max":100,"action":"volume"},
        {"type":"sheet","text":"Details","action":"sheet-closed","children":[{"type":"text","text":"Inside"}]},
        {"type":"hologram"}
      ]},
      "updated":"2026-12-13T12:00:00Z",
      "confirm":{"id":"c1","text":"Delete the branch?"},
      "can_go_back":true
    }"##;

    fn view() -> DashboardView {
        serde_json::from_str(EVERY_KIND).unwrap()
    }

    fn kids(view: &DashboardView) -> &[Node] {
        &view.root.as_ref().unwrap().children
    }

    #[test]
    fn a_view_parses_with_every_node_kind() {
        let v = view();
        let kinds: Vec<&str> = kids(&v).iter().map(|n| n.kind.as_str()).collect();
        assert_eq!(
            kinds,
            [
                "text", "row", "card", "list", "table", "chart", "divider", "markdown", "web", "terminal", "textfield", "search",
                "image", "progress", "progress", "toggle", "picker", "datepicker", "stepper", "slider", "sheet", "hologram"
            ]
        );
        assert_eq!(v.dashboard.title, "Release board");
        assert_eq!(v.dashboard.count, Some(3));
        assert_eq!(v.confirm, Some(Confirm { id: "c1".into(), text: "Delete the branch?".into() }));
        assert_eq!(v.can_go_back, Some(true));
        assert_eq!(v.updated.as_deref(), Some("2026-12-13T12:00:00Z"));
    }

    #[test]
    fn each_kind_keeps_the_fields_the_mac_draws() {
        let v = view();
        let k = kids(&v);
        assert_eq!((k[0].style.as_deref(), k[0].tone.as_deref()), (Some("title"), Some("good")));
        let row = &k[1].children;
        assert_eq!(row[0].label.as_deref(), Some("Open PRs"));
        assert_eq!(row[0].value.as_deref(), Some("12"));
        assert_eq!(row[0].caption.as_deref(), Some("2 new"));
        assert_eq!(row[3].action.as_deref(), Some("refresh"));
        assert_eq!(k[2].badge.as_deref(), Some("Draft"));
        assert_eq!(k[2].action.as_deref(), Some("open-card"));
        let item = &k[3].children[0];
        assert_eq!((item.text.as_deref(), item.badge.as_deref(), item.symbol.as_deref()), (Some("Fix the login test"), Some("#376"), Some("ant")));
        assert_eq!(item.actions.len(), 2);
        assert_eq!(item.actions[0].action.as_deref(), Some("close-376"));
        assert_eq!(item.actions[1].action, None);
        assert_eq!(k[4].columns, ["PR", "State"]);
        assert_eq!(k[4].rows[1], ["#377", "Merged"]);
        assert_eq!(k[5].points, [3.0, 5.0, 2.5]);
        assert_eq!((k[5].chart.as_deref(), k[5].labels.len()), (Some("bar"), 3));
        assert_eq!(k[7].text.as_deref(), Some("**Done** in `main`"));
        assert_eq!((k[8].html.as_deref(), k[8].height), (Some("<p>Hi</p>"), Some(120.0)));
        assert_eq!((k[9].command.clone(), k[9].approved), (vec!["htop".to_string()], Some(false)));
        assert_eq!((k[10].action.as_deref(), k[10].submit.as_deref(), k[10].placeholder.as_deref()), (Some("title-changed"), Some("title-submit"), Some("Title")));
        assert_eq!((k[12].url.as_deref(), k[12].path.as_deref(), k[12].text.as_deref()), (Some("https://example.com/a.png"), Some("a.png"), Some("A build graph")));
        assert_eq!((k[13].fraction, k[14].fraction), (Some(0.4), None));
        assert_eq!(k[16].options, ["Day", "Week"]);
        assert_eq!(k[16].style.as_deref(), Some("segmented"));
        assert_eq!((k[18].min, k[18].max, k[18].step), (Some(0.0), Some(10.0), Some(1.0)));
        assert_eq!(k[20].children.len(), 1);
    }

    #[test]
    fn a_sheet_is_out_of_flow_and_found_by_its_path() {
        let v = view();
        let root = v.root.as_ref().unwrap();
        assert_eq!(root.flow_children().count(), root.children.len() - 1);
        assert!(root.flow_children().all(|(_, c)| c.kind != "sheet"));
        let (path, sheet) = first_sheet(root).unwrap();
        assert_eq!(path, "0.20");
        assert_eq!(sheet.text.as_deref(), Some("Details"));
        assert_eq!(sheet.action.as_deref(), Some("sheet-closed"));
        assert!(first_sheet(&Node::default()).is_none());
    }

    #[test]
    fn a_stat_grows_in_a_row_unless_told_not_to() {
        let v = view();
        let row = &kids(&v)[1].children;
        assert!(row[0].grows(true));
        assert!(!row[1].grows(true), "grow:false wins");
        assert!(!row[0].grows(false), "a stat in a column keeps its size");
        let text = Node { kind: "text".into(), grow: Some(true), ..Node::default() };
        assert!(text.grows(false));
    }

    #[test]
    fn the_wire_bodies_carry_the_handler_the_text_and_the_tokens() {
        assert_eq!(click_body("refresh", None).to_string(), r#"{"handler":"refresh"}"#);
        assert_eq!(click_body("q", Some("abc")).to_string(), r#"{"handler":"q","value":"abc"}"#);
        let long = "x".repeat(MAX_VALUE_LENGTH + 5);
        let body = click_body("q", Some(&long));
        assert_eq!(body["value"].as_str().unwrap().chars().count(), MAX_VALUE_LENGTH);
        assert_eq!(answer_body("c1", false).to_string(), r#"{"confirm":"c1","yes":false}"#);
        let tokens = vec!["run:herdr-app do agent.focus".to_string(), "write".to_string()];
        assert_eq!(decision_body(&tokens).to_string(), r#"{"tokens":["run:herdr-app do agent.focus","write"]}"#);
    }

    #[test]
    fn the_client_calls_every_route_with_its_body() {
        let fake = serve(vec![
            (200, r#"{"dashboards":[{"id":"d1","title":"Board","icon":"x","color":"teal","shows_count":false,"approval":"pending","capabilities":[],"pending_tokens":["write"]}]}"#),
            (200, EVERY_KIND_SHORT),
            (200, r#"{"effects":[{"kind":"open","value":"https://example.com"},{"kind":"chat"}],"error":null}"#),
            (200, r#"{"effects":[],"error":"The script failed"}"#),
            (200, r#"{"accepted":true}"#),
            (200, r#"{}"#),
            (200, r#"{"id":"d1","title":"Board","icon":"x","color":"teal","shows_count":false,"approval":"approved","capabilities":[]}"#),
            (409, r#"{"error":{"code":"conflict","message":"The request changed"}}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        let list = client.dashboards().unwrap();
        assert!(list[0].can_decide());
        assert_eq!(client.dashboard_view("d1").unwrap().dashboard.id, "d1");
        let clicked = client.dashboard_click("d1", "refresh", Some("abc")).unwrap();
        assert_eq!(clicked.effects.len(), 2);
        assert_eq!(client.dashboard_back("d1").unwrap().error.as_deref(), Some("The script failed"));
        client.dashboard_answer("d1", "c1", true).unwrap();
        client.dashboard_close("d1").unwrap();
        let approved = client.dashboard_decide("d1", true, &["write".to_string()]).unwrap();
        assert_eq!(approved.approval, "approved");
        let refused = client.dashboard_decide("d1", false, &["write".to_string()]).unwrap_err();
        assert_eq!(decision_error(&refused), "This request changed on the host. Look at it again before you decide.");
        let seen = fake.seen.lock().unwrap();
        let lines: Vec<&str> = seen.iter().map(|s| s.line.as_str()).collect();
        assert_eq!(
            lines,
            [
                "GET /v1/dashboards HTTP/1.1",
                "GET /v1/dashboards/d1/view HTTP/1.1",
                "POST /v1/dashboards/d1/click HTTP/1.1",
                "POST /v1/dashboards/d1/back HTTP/1.1",
                "POST /v1/dashboards/d1/answer HTTP/1.1",
                "POST /v1/dashboards/d1/close HTTP/1.1",
                "POST /v1/dashboards/d1/approve HTTP/1.1",
                "POST /v1/dashboards/d1/deny HTTP/1.1",
            ]
        );
        assert_eq!(seen[2].body, r#"{"handler":"refresh","value":"abc"}"#);
        assert_eq!(seen[4].body, r#"{"confirm":"c1","yes":true}"#);
        assert_eq!(seen[6].body, r#"{"tokens":["write"]}"#);
    }

    const EVERY_KIND_SHORT: &str = r#"{"dashboard":{"id":"d1","title":"Board","icon":"x","color":"teal","approval":"approved","capabilities":[]},"root":{"type":"text","text":"Hi"}}"#;

    #[test]
    fn a_field_keeps_what_was_typed_when_the_view_echoes_an_older_text() {
        let mut echo = InputEcho::default();
        // The person types "a" then "ab". The host's next view still carries "a".
        assert!(echo.typed("a"));
        assert!(echo.typed("ab"));
        assert_eq!(echo.shown("a", "ab"), None);
        assert_eq!(echo.shown("ab", "ab"), None);
        // A value the field never sent is the script's, such as a Clear button.
        assert_eq!(echo.shown("", "ab"), Some(String::new()));
        // Setting the field to that text would send it straight back, and that one change is not sent.
        assert!(!echo.typed(""));
        assert!(echo.typed("x"));
        // The same text as the field holds changes nothing.
        let mut other = InputEcho::default();
        assert_eq!(other.shown("same", "same"), None);
    }

    #[test]
    fn a_control_keeps_the_persons_setting_until_the_script_sends_a_new_value() {
        let toggle = |value: &str| Node {
            kind: "column".into(),
            children: vec![Node { kind: "toggle".into(), value: Some(value.into()), ..Node::default() }],
            ..Node::default()
        };
        let mut state = ControlState::default();
        let first = toggle("false");
        state.apply(&first);
        assert_eq!(state.value("0.0", &first.children[0]), "false");
        state.set("0.0", "true");
        // The same view again, as the poll brings it: the person's setting stays.
        state.apply(&first);
        assert_eq!(state.value("0.0", &first.children[0]), "true");
        // The script confirms it, then changes it: the script's value wins each time it changes.
        let confirmed = toggle("true");
        state.apply(&confirmed);
        assert_eq!(state.value("0.0", &confirmed.children[0]), "true");
        state.set("0.0", "false");
        let reset = toggle("true");
        state.apply(&reset);
        assert_eq!(state.value("0.0", &reset.children[0]), "false", "an unchanged script value does not undo the person");
        let changed = toggle("false");
        state.apply(&changed);
        state.set("0.0", "true");
        state.apply(&toggle("true"));
        assert_eq!(state.value("0.0", &confirmed.children[0]), "true");
        // A control that left the tree is forgotten.
        state.apply(&Node::default());
        assert_eq!(state.value("0.0", &first.children[0]), "false");
    }

    #[test]
    fn a_stepper_stops_at_its_limits_and_rounds_tenths() {
        assert_eq!(stepped(3.0, 1, Some(0.0), Some(10.0), Some(1.0)), Some(4.0));
        assert_eq!(stepped(10.0, 1, Some(0.0), Some(10.0), None), None);
        assert_eq!(stepped(9.5, 1, None, Some(10.0), Some(1.0)), Some(10.0));
        assert_eq!(stepped(0.0, -1, Some(0.0), None, None), None);
        assert_eq!(stepped(0.1, 1, None, None, Some(0.2)), Some(0.3));
        assert_eq!(stepped(1.0, 1, None, None, Some(-5.0)), Some(2.0));
        assert_eq!(format_number(3.0), "3");
        assert_eq!(format_number(0.3), "0.3");
        assert_eq!(format_number(-2.0), "-2");
    }

    #[test]
    fn a_slider_steps_by_a_twentieth_without_a_step_and_clamps_its_bar() {
        let slider = Node { kind: "slider".into(), min: Some(0.0), max: Some(100.0), ..Node::default() };
        assert_eq!(slider_step(&slider), 5.0);
        assert_eq!(slider_step(&Node { step: Some(2.0), ..slider.clone() }), 2.0);
        assert_eq!(slider_fraction(&slider, 25.0), 0.25);
        assert_eq!(slider_fraction(&slider, 400.0), 1.0);
        assert_eq!(slider_fraction(&Node { min: Some(5.0), max: Some(5.0), ..slider.clone() }, 5.0), 0.0);
        assert_eq!(number_of(&slider, ""), 0.0);
        assert_eq!(number_of(&Node { min: Some(2.0), ..slider.clone() }, "x"), 2.0);
        assert_eq!(number_of(&slider, " 7.5 "), 7.5);
    }

    #[test]
    fn the_queue_sends_in_order_and_collapses_changes_to_one_handler() {
        let mut queue = SendQueue::default();
        queue.push(Outgoing::change("q", "a"));
        let first = queue.take_next().unwrap();
        assert_eq!(first.value.as_deref(), Some("a"));
        // While "a" is in flight, more typing arrives.
        queue.push(Outgoing::change("q", "ab"));
        queue.push(Outgoing::change("q", "abc"));
        queue.push(Outgoing::change("other", "1"));
        queue.push(Outgoing::change("q", "abcd"));
        queue.push(Outgoing::submit("go", "abcd"));
        queue.push(Outgoing::click("refresh"));
        assert!(queue.take_next().is_none(), "one at a time");
        queue.finished();
        let order: Vec<(String, Option<String>)> = std::iter::from_fn(|| {
            let next = queue.take_next()?;
            queue.finished();
            Some((next.handler, next.value))
        })
        .collect();
        assert_eq!(
            order,
            [
                ("q".to_string(), Some("abc".to_string())),
                ("other".to_string(), Some("1".to_string())),
                ("q".to_string(), Some("abcd".to_string())),
                ("go".to_string(), Some("abcd".to_string())),
                ("refresh".to_string(), None),
            ]
        );
        assert!(!queue.busy());
    }

    #[test]
    fn a_submit_is_never_merged_into_the_changes_before_it() {
        let mut queue = SendQueue::default();
        queue.push(Outgoing::change("q", "a"));
        queue.push(Outgoing::submit("q", "a"));
        queue.push(Outgoing::change("q", "b"));
        assert_eq!(queue.waiting(), 3);
    }

    #[test]
    fn the_list_shows_the_initial_colour_and_count_only_when_the_dashboard_shows_one() {
        let make = |id: &str, title: &str, color: &str, shows: bool, count: Option<i64>, approval: &str| Dashboard {
            id: id.into(),
            title: title.into(),
            color: color.into(),
            shows_count: shows,
            count,
            approval: approval.into(),
            ..Dashboard::default()
        };
        let list = entries(&[
            make("a", "release board", "green", true, Some(4), "approved"),
            make("b", "Budget", "mystery", false, Some(9), "pending"),
            make("c", "", "red", true, None, "approved"),
        ]);
        assert_eq!((list[0].initial.as_str(), list[0].count, list[0].color), ("R", Some(4), 0x30d158));
        assert_eq!((list[1].count, list[1].color, list[1].pending), (None, 0x0a84ff, true));
        assert_eq!((list[2].initial.as_str(), list[2].count), ("", None));
        assert_eq!(color_rgb("gray"), 0x8e8e93);
    }

    #[test]
    fn the_approval_card_asks_the_first_time_and_marks_what_an_edit_adds() {
        let cap = |kind: &str, is_new: bool| Capability { kind: kind.into(), title: kind.into(), detail: "d".into(), is_new };
        let first = Dashboard {
            title: "Board".into(),
            approval: "pending".into(),
            pending_tokens: vec!["run".into()],
            capabilities: vec![cap("run", true)],
            decided: false,
            ..Dashboard::default()
        };
        let card = approval_card(&first);
        assert_eq!(card.title, "Add \"Board\"?");
        assert!(card.can_decide);
        assert_eq!(card.note, "Deny adds the dashboard with none of these.");
        let edit = Dashboard { decided: true, ..first.clone() };
        let card = approval_card(&edit);
        assert_eq!(card.title, "Allow more for \"Board\"?");
        assert!(card.intro.starts_with("The code changed"));
        assert_eq!(card.note, "Deny keeps what you approved before. The new capabilities stay off.");
        // A host that sends no pending list cannot be decided on from here.
        let blind = Dashboard { pending_tokens: vec![], ..first };
        assert!(!approval_card(&blind).can_decide);
        assert!(approval_card(&blind).note.starts_with("This host does not send the list"));
    }

    #[test]
    fn a_dashboard_from_a_host_that_sends_no_decided_flag_counts_as_decided() {
        let d: Dashboard = serde_json::from_str(r#"{"id":"d","title":"Board","approval":"pending","pending_tokens":["run:ls"],"capabilities":[{"kind":"run","title":"Run","detail":"ls","is_new":true}]}"#).unwrap();
        assert!(d.decided, "as the phone reads it");
        assert!(!d.has_denied);
        assert_eq!(approval_card(&d).title, "Allow more for \"Board\"?");
        let fresh: Dashboard = serde_json::from_str(r#"{"id":"d","title":"Board","decided":false,"has_denied":true}"#).unwrap();
        assert!(!fresh.decided && fresh.has_denied);
    }

    #[test]
    fn the_capabilities_sheet_lists_what_a_decided_dashboard_may_do_and_offers_ask_again() {
        let cap = |kind: &str| Capability { kind: kind.into(), title: kind.into(), detail: "d".into(), is_new: false };
        let approved = Dashboard {
            title: "Board".into(),
            approval: "approved".into(),
            decided: true,
            capabilities: vec![cap("run"), cap("terminal")],
            ..Dashboard::default()
        };
        let CapabilitiesSheet::Review(review) = capabilities_sheet(&approved) else { panic!("an approved dashboard is reviewed, not decided") };
        assert_eq!(review.title, "What \"Board\" may do");
        assert_eq!(review.capabilities.len(), 2);
        assert!(review.status.starts_with("All of this is allowed"));
        let denied = Dashboard { has_denied: true, ..approved.clone() };
        let CapabilitiesSheet::Review(review) = capabilities_sheet(&denied) else { panic!() };
        assert!(review.status.starts_with("You refused some of this"));
        let nothing = Dashboard { capabilities: vec![], ..approved.clone() };
        let CapabilitiesSheet::Review(review) = capabilities_sheet(&nothing) else { panic!() };
        assert_eq!(review.status, "It asks for nothing.");
        // After "Ask again" the host sends the dashboard as pending with its list, and the sheet becomes the request.
        let pending = Dashboard { approval: "pending".into(), pending_tokens: vec!["run:ls".into()], decided: false, ..approved };
        let CapabilitiesSheet::Decide(card) = capabilities_sheet(&pending) else { panic!("a pending dashboard shows Approve and Deny") };
        assert!(card.can_decide);
        assert_eq!(card.title, "Add \"Board\"?");
        assert!(!card.note.starts_with("This host does not send the list"), "a host of this build sends the list");
    }

    #[test]
    fn asking_again_replaces_the_dashboard_of_the_list_and_the_open_view() {
        let done = Dashboard { id: "d1".into(), title: "Board".into(), approval: "approved".into(), decided: true, ..Dashboard::default() };
        let mut model = DashboardsModel::with_list(vec![done.clone()]);
        model.open("d1");
        model.apply_view("d1", Ok(DashboardView { dashboard: done.clone(), ..DashboardView::default() }));
        let pending = Dashboard { approval: "pending".into(), pending_tokens: vec!["prompt".into()], decided: false, ..done };
        model.apply_decision(Ok(pending.clone()));
        assert!(model.dashboards()[0].pending());
        assert_eq!(model.decision(), Some(("d1".to_string(), vec!["prompt".to_string()])));
    }

    #[test]
    fn the_model_drops_a_view_for_a_dashboard_that_was_left_and_keeps_a_shown_view_on_a_failed_read() {
        let mut model = DashboardsModel::with_list(vec![Dashboard { id: "d1".into(), title: "Board".into(), ..Dashboard::default() }]);
        model.open("d1");
        model.apply_view("d2", Ok(view()));
        assert!(model.current().unwrap().view.is_none());
        model.apply_view("d1", Ok(view()));
        assert!(model.can_go_back());
        assert_eq!(model.confirm().unwrap().id, "c1");
        // The list takes the count of the view's dashboard.
        assert_eq!(model.dashboards()[0].count, Some(3));
        model.apply_view("d1", Err("Cannot reach the host".into()));
        assert!(matches!(model.current().unwrap().view, Some(Ok(_))));
        assert_eq!(model.current().unwrap().notice.as_deref(), Some("Cannot reach the host"));
        model.answered();
        assert!(model.confirm().is_none());
        assert_eq!(model.close().as_deref(), Some("d1"));
        model.apply_view("d1", Ok(view()));
        assert!(model.current().is_none());
        // A first read that fails shows its reason instead of a view.
        model.open("d1");
        model.apply_view("d1", Err("not found".into()));
        assert!(matches!(model.current().unwrap().view, Some(Err(_))));
        assert!(!model.can_go_back());
    }

    #[test]
    fn a_click_result_sets_the_notice_and_hands_back_the_effects() {
        let mut model = DashboardsModel::new();
        assert!(model.apply_click(Ok(ClickResult::default())).is_empty());
        model.open("d1");
        let effects = model.apply_click(Ok(ClickResult {
            effects: vec![Effect { kind: "chat".into(), value: None }],
            error: Some("The script failed".into()),
        }));
        assert_eq!(effects.len(), 1);
        assert_eq!(model.current().unwrap().notice.as_deref(), Some("The script failed"));
        assert!(model.apply_click(Err("Cannot reach the host".into())).is_empty());
        assert_eq!(model.current().unwrap().notice.as_deref(), Some("Cannot reach the host"));
        assert!(model.apply_click(Ok(ClickResult::default())).is_empty());
        assert_eq!(model.current().unwrap().notice, None);
    }

    #[test]
    fn a_decision_replaces_the_dashboard_in_the_list_and_the_view() {
        let pending = Dashboard { id: "d1".into(), approval: "pending".into(), pending_tokens: vec!["write".into()], ..Dashboard::default() };
        let mut model = DashboardsModel::with_list(vec![pending.clone()]);
        model.open("d1");
        model.apply_view("d1", Ok(DashboardView { dashboard: pending.clone(), ..DashboardView::default() }));
        model.apply_decision(Err("This request changed on the host. Look at it again before you decide.".into()));
        assert!(model.current().unwrap().decision_notice.is_some());
        model.apply_decision(Ok(Dashboard { approval: "approved".into(), ..pending }));
        assert_eq!(model.dashboards()[0].approval, "approved");
        let open = model.current().unwrap();
        assert!(open.decision_notice.is_none());
        assert_eq!(open.view.as_ref().unwrap().as_ref().unwrap().dashboard.approval, "approved");
        assert_eq!(empty_view_text(&DashboardView::default()), "Nothing to show");
    }

    #[test]
    fn tones_default_to_the_text_colour() {
        assert_eq!(Tone::parse(Some("warn")), Tone::Warn);
        assert_eq!(Tone::parse(Some("info")), Tone::Info);
        assert_eq!(Tone::parse(Some("pink")), Tone::Neutral);
        assert_eq!(Tone::parse(None), Tone::Neutral);
    }

    #[test]
    fn only_http_and_https_addresses_with_a_host_are_loaded() {
        for ok in ["http://example.com/a.png", "https://example.com/a.png?x=1", " https://cdn.example.com/a.webp "] {
            assert!(image_url_ok(ok), "{ok}");
        }
        for bad in ["", "a.png", "/a.png", "file:///etc/passwd", "data:image/png;base64,AAAA", "ftp://example.com/a.png", "javascript:alert(1)", "https://"] {
            assert!(!image_url_ok(bad), "{bad}");
        }
    }

    #[test]
    fn the_tree_lists_each_loadable_picture_once() {
        let root: Node = serde_json::from_str(
            r#"{"type":"column","children":[
              {"type":"image","url":"https://example.com/a.png","text":"A"},
              {"type":"image","url":"https://example.com/a.png"},
              {"type":"image","path":"b.png","text":"B"},
              {"type":"image","url":"file:///c.png"},
              {"type":"card","children":[{"type":"image","url":"http://example.com/d.jpg"}]},
              {"type":"text","url":"https://example.com/e.png"}]}"#,
        )
        .unwrap();
        assert_eq!(image_urls(&root), ["https://example.com/a.png", "http://example.com/d.jpg"]);
        assert_eq!(image_source(&root.children[2]), None);
    }

    #[test]
    fn a_read_stops_one_byte_past_the_limit() {
        assert_eq!(read_capped(&[7u8; 10][..], 10).unwrap().len(), 10);
        assert_eq!(read_capped(&[7u8; 11][..], 10), Err(ImageError::TooLarge));
        assert_eq!(read_capped(&b""[..], 10).unwrap(), Vec::<u8>::new());
    }

    /// Answers one request with `head` and `body`, then closes.
    fn serve_once(head: &'static str, body: Vec<u8>, delay: std::time::Duration) -> String {
        use std::io::Write;
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/pic.png", listener.local_addr().unwrap());
        std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut buf = [0u8; 1024];
            let _ = stream.read(&mut buf);
            std::thread::sleep(delay);
            let _ = stream.write_all(format!("HTTP/1.1 200 OK\r\n{head}Connection: close\r\n\r\n").as_bytes());
            let _ = stream.write_all(&body);
        });
        url
    }

    #[test]
    fn a_picture_is_downloaded_within_the_size_cap_and_the_timeout() {
        let none = std::time::Duration::ZERO;
        let url = serve_once("Content-Type: image/png\r\n", vec![1, 2, 3], none);
        assert_eq!(fetch_image(&url).unwrap(), vec![1, 2, 3]);
        // Over the cap by its declared length, and over it with no length at all.
        let url = serve_once("Content-Length: 100\r\n", vec![0; 100], none);
        assert_eq!(fetch_image_limited(&url, 50, IMAGE_TIMEOUT), Err(ImageError::TooLarge));
        let url = serve_once("", vec![0; 100], none);
        assert_eq!(fetch_image_limited(&url, 50, IMAGE_TIMEOUT), Err(ImageError::TooLarge));
        // A host that stays silent is given up on.
        let url = serve_once("", vec![1], std::time::Duration::from_secs(3));
        assert!(matches!(fetch_image_limited(&url, 50, std::time::Duration::from_millis(300)), Err(ImageError::Failed(_))));
        assert_eq!(fetch_image("file:///etc/passwd"), Err(ImageError::BadUrl));
    }
}

#[cfg(test)]
mod picker_tests {
    use super::*;

    fn sample(id: &str, title: &str) -> Dashboard {
        Dashboard { id: id.into(), title: title.into(), icon: "square.grid.2x2".into(), color: "blue".into(), ..Default::default() }
    }

    #[test]
    fn a_failed_read_keeps_the_rows_and_a_good_read_replaces_them() {
        let nine: Vec<Dashboard> = (0..9).map(|n| sample(&format!("d{n}"), &format!("Board {n}"))).collect();
        let mut model = DashboardsModel::new();
        model.apply_list(Err("timeout".into()));
        assert!(model.loaded() && model.dashboards().is_empty());
        assert_eq!(model.error(), Some("timeout"));
        assert_eq!(model.page_error(), Some("timeout"), "with nothing loaded the page shows the error");
        model.apply_list(Ok(nine.clone()));
        assert_eq!((model.dashboards().len(), model.error()), (9, None));
        for _ in 0..3 {
            model.apply_list(Err("429".into()));
            assert_eq!(model.dashboards().len(), 9, "a failed read keeps the nine rows");
            assert_eq!(model.error(), Some("429"));
            assert_eq!(model.page_error(), None, "a poll that failed over a good list is not shown");
        }
        model.apply_list(Ok(nine[..8].to_vec()));
        assert_eq!((model.dashboards().len(), model.error()), (8, None));
    }

    #[test]
    fn the_title_rule_trims_and_counts_characters() {
        for off in ["", "   ", "\n", &"a".repeat(61), &"\u{e9}".repeat(61)] {
            assert_eq!(clean_title(off), None, "{off:?}");
        }
        assert_eq!(clean_title("  Work  ").as_deref(), Some("Work"));
        assert!(clean_title(&"a".repeat(60)).is_some());
        assert!(clean_title(&"\u{e9}".repeat(60)).is_some());
    }

    #[test]
    fn the_edit_body_has_only_the_given_fields_and_a_trimmed_title() {
        assert_eq!(edit_body(Some("  Work "), None, None), json!({"title": "Work"}));
        assert_eq!(edit_body(Some("Work"), Some("star"), Some("red")), json!({"title": "Work", "icon": "star", "color": "red"}));
        assert_eq!(edit_body(None, None, Some("teal")), json!({"color": "teal"}));
    }

    #[test]
    fn the_form_sends_only_what_changed_and_is_off_for_a_bad_name() {
        let mut form = EditForm::new("Work", "square.grid.2x2", "blue");
        assert!(form.can_save());
        assert_eq!(form.change(), None);
        form.title = "  Work  ".into();
        assert_eq!(form.change(), None, "the same name once trimmed is no change");
        form.title = " Play ".into();
        form.color = "red".into();
        assert_eq!(form.change(), Some(Edit { title: Some("Play".into()), icon: None, color: Some("red".into()) }));
        form.icon = "star".into();
        assert_eq!(form.change().unwrap().icon.as_deref(), Some("star"));
        for bad in ["", "   ", &"a".repeat(61)] {
            form.title = bad.into();
            assert!(!form.can_save());
            assert_eq!(form.change(), None);
        }
    }

    #[test]
    fn apply_edit_updates_title_icon_and_colour_and_a_form_that_is_dropped_changes_nothing() {
        let mut model = DashboardsModel::with_list(vec![sample("a", "Work"), sample("b", "Home")]);
        let mut form = EditForm::new("Work", "square.grid.2x2", "blue");
        form.title = "Changed".into();
        form.color = "red".into();
        drop(form);
        assert_eq!(model.dashboards()[0].title, "Work");
        model.apply_edit("a", Some(" Play "), Some("star"), Some("red"));
        let a = &model.dashboards()[0];
        assert_eq!((a.title.as_str(), a.icon.as_str(), a.color.as_str()), ("Play", "star", "red"));
        assert_eq!(model.dashboards()[1].title, "Home");
        model.apply_edit("a", None, None, Some("teal"));
        assert_eq!(model.dashboards()[0].title, "Play");
        assert_eq!(model.dashboards()[0].color, "teal");
    }


    #[test]
    fn the_picker_matches_names_and_words_and_every_stored_symbol_has_an_icon() {
        assert_eq!(matching_symbols("").len(), SYMBOLS.len());
        assert_eq!(matching_symbols("coffee")[0].0, "cup.and.saucer");
        assert!(matching_symbols("git").iter().any(|(s, _)| *s == "arrow.triangle.branch"));
        assert!(matching_symbols("zzz").is_empty());
        assert_eq!(symbol_icon("shippingbox"), "icons/dash-box.svg");
        assert_eq!(symbol_icon("no.such.symbol"), "icons/dash-grid.svg");
        assert_eq!(updated_label("2026-12-14T09:44:00Z", crate::inbox::epoch("2026-12-14T09:44:20Z").unwrap()).as_deref(), Some("Updated now"));
        assert_eq!(updated_label("2026-12-14T09:40:00Z", crate::inbox::epoch("2026-12-14T09:44:20Z").unwrap()).as_deref(), Some("Updated 4 min. ago"));
    }
}

#[cfg(test)]
mod viewer_tests {
    use super::*;

    const NOTICE: &str = "Runs on Mac A, not reachable";

    fn view(notice: Option<&str>, pending: bool) -> DashboardView {
        let mut v: DashboardView = serde_json::from_str(
            r#"{"dashboard":{"id":"d1","title":"Board","approval":"pending","pending_tokens":["run:gh pr list"],"decided":false},
                "root":{"type":"column","children":[{"type":"button","label":"Go","action":"go"},{"type":"toggle","value":"false","action":"t"}]},
                "confirm":{"id":"c1","text":"Sure?"},"can_go_back":true}"#,
        )
        .unwrap();
        v.notice = notice.map(String::from);
        if !pending {
            v.dashboard.approval = "approved".into();
        }
        v
    }

    fn open_model(notice: Option<&str>) -> DashboardsModel {
        let mut model = DashboardsModel::with_list(vec![Dashboard { id: "d1".into(), ..Dashboard::default() }]);
        model.open("d1");
        model.apply_view("d1", Ok(view(notice, true)));
        model
    }

    #[test]
    fn a_view_with_a_notice_is_read_only_and_sends_and_queues_nothing() {
        let mut model = open_model(Some(NOTICE));
        assert_eq!(model.read_only(), Some(NOTICE));
        assert!(!model.send(Outgoing::click("go")));
        assert!(!model.send(Outgoing::change("t", "true")));
        assert!(!model.send(Outgoing::submit("s", "x")));
        assert!(!model.set_control("0.1", "true"));
        assert_eq!(model.current().unwrap().queue.waiting(), 0);
        assert!(!model.current().unwrap().queue.busy());
        assert_eq!(model.current().unwrap().controls.value("0.1", &Node::default()), "");
        assert!(model.confirm().is_none(), "no question to answer");
        assert!(model.decision().is_none(), "Approve and Deny do nothing");
        assert!(!model.can_go_back());
    }

    #[test]
    fn a_later_view_without_the_notice_is_interactive_again() {
        let mut model = open_model(Some(NOTICE));
        assert!(!model.send(Outgoing::click("go")));
        model.apply_view("d1", Ok(view(None, true)));
        assert_eq!(model.read_only(), None);
        assert!(model.send(Outgoing::click("go")));
        assert_eq!(model.current_mut().unwrap().queue.take_next(), Some(Outgoing::click("go")));
        assert!(model.set_control("0.1", "true"));
        assert_eq!(model.confirm().map(|c| c.id.as_str()), Some("c1"));
        assert_eq!(model.decision(), Some(("d1".to_string(), vec!["run:gh pr list".to_string()])));
        assert!(model.can_go_back());
        // And the notice can come back.
        model.apply_view("d1", Ok(view(Some(NOTICE), true)));
        assert!(!model.send(Outgoing::click("go")));
    }

    #[test]
    fn the_list_keeps_the_host_and_its_name_and_an_older_host_still_parses() {
        let list: DashboardList = serde_json::from_str(
            r#"{"dashboards":[{"id":"a","title":"A","host":"node_00000000000000aa","host_name":"Mac A"},{"id":"b","title":"B"}]}"#,
        )
        .unwrap();
        assert_eq!(list.dashboards[0].host.as_deref(), Some("node_00000000000000aa"));
        assert_eq!(list.dashboards[0].host_name.as_deref(), Some("Mac A"));
        assert_eq!(list.dashboards[1].host, None);
        assert_eq!(list.dashboards[1].host_name, None);
        let view: DashboardView = serde_json::from_str(r#"{"dashboard":{"id":"a","title":"A","host":"n","host_name":"Mac A"},"notice":"Runs on Mac A, not reachable"}"#).unwrap();
        assert_eq!(view.dashboard.host_name.as_deref(), Some("Mac A"));
        assert_eq!(view.notice.as_deref(), Some(NOTICE));
    }

    fn node_of(json: serde_json::Value) -> Node {
        serde_json::from_value(json).unwrap()
    }

    #[test]
    fn the_four_components_decode_from_the_wire() {
        let tabs = node_of(serde_json::json!({ "type": "tabs", "text": "Units", "options": ["a", "b"], "value": "b", "children": [{ "type": "text" }, { "type": "text" }] }));
        assert_eq!((tabs.kind.as_str(), tabs.options.len(), tabs.children.len()), ("tabs", 2, 2));
        let more = node_of(serde_json::json!({ "type": "more", "lines": 2, "label": "All" }));
        assert_eq!(more.lines, Some(2));
        let range = node_of(serde_json::json!({ "type": "range", "min": 0, "max": 30, "points": [8, 21], "text": "Today" }));
        assert_eq!((range.min, range.max, range.points.clone()), (Some(0.0), Some(30.0), vec![8.0, 21.0]));
        let row = node_of(serde_json::json!({ "type": "row", "style": "scroll" }));
        assert!(row.scrolls());
        assert!(!node_of(serde_json::json!({ "type": "column", "style": "scroll" })).scrolls());
    }

    #[test]
    fn a_pick_inside_the_options_wins_then_the_value_then_the_first_option() {
        let tabs = node_of(serde_json::json!({ "type": "tabs", "options": ["a", "b", "c"], "value": "c", "children": [{}, {}, {}] }));
        assert_eq!(tabs_selected_index(&tabs, None), Some(2));
        assert_eq!(tabs_selected_index(&tabs, Some(1)), Some(1));
        assert_eq!(tabs_selected_index(&tabs, Some(9)), Some(2), "a pick outside the options is ignored");
        let unknown = Node { value: Some("z".into()), ..tabs.clone() };
        assert_eq!(tabs_selected_index(&unknown, None), Some(0));
        assert_eq!(tabs_selected_index(&Node::default(), None), None);
    }

    #[test]
    fn the_child_under_the_picked_tab_shows_and_a_missing_child_shows_nothing() {
        let tabs = node_of(serde_json::json!({ "type": "tabs", "options": ["a", "b", "c"], "children": [{ "text": "one" }, { "text": "two" }] }));
        assert_eq!(tabs_selected_child(&tabs, Some(1)).and_then(|c| c.text.as_deref()), Some("two"));
        assert!(tabs_selected_child(&tabs, Some(2)).is_none(), "the third option has no child");
    }

    #[test]
    fn a_more_node_shows_five_children_unless_lines_says_otherwise() {
        let kids = |n: usize| (0..n).map(|i| serde_json::json!({ "type": "text", "text": i.to_string() })).collect::<Vec<_>>();
        let seven = node_of(serde_json::json!({ "type": "more", "children": kids(7) }));
        assert_eq!(more_count(&seven), 5);
        assert!(more_has_button(&seven));
        assert_eq!(more_visible(&seven, false).count(), 5);
        assert_eq!(more_visible(&seven, true).count(), 7);
        let five = node_of(serde_json::json!({ "type": "more", "children": kids(5) }));
        assert!(!more_has_button(&five), "with count children or fewer there is no button");
        let two = node_of(serde_json::json!({ "type": "more", "lines": 2, "children": kids(7) }));
        assert_eq!(more_visible(&two, false).map(|(ix, _)| ix).collect::<Vec<_>>(), vec![0, 1]);
        let negative = node_of(serde_json::json!({ "type": "more", "lines": -1, "children": kids(7) }));
        assert_eq!(more_count(&negative), 5);
        let none = node_of(serde_json::json!({ "type": "more", "lines": 0, "children": kids(2) }));
        assert_eq!(more_visible(&none, false).count(), 0);
    }

    #[test]
    fn the_more_button_reads_show_more_the_label_or_show_less() {
        let plain = Node::default();
        assert_eq!(more_button_title(&plain, false), "Show more");
        assert_eq!(more_button_title(&plain, true), "Show less");
        let labelled = Node { label: Some("All 12".into()), ..Node::default() };
        assert_eq!(more_button_title(&labelled, false), "All 12");
        assert_eq!(more_button_title(&labelled, true), "Show less");
        assert_eq!(more_button_title(&Node { label: Some(String::new()), ..Node::default() }, false), "Show more");
    }

    #[test]
    fn a_range_fills_from_low_to_high_on_the_track() {
        let range = |json: serde_json::Value| node_of(json);
        let r = range(serde_json::json!({ "type": "range", "min": 0, "max": 30, "points": [6, 21] }));
        assert_eq!(range_fractions(&r), (0.2, 0.7));
        assert_eq!(range_value_text(&r), "6 to 21");
        // Values outside the track are cut, and a low above the high is swapped.
        let cut = range(serde_json::json!({ "type": "range", "min": 10, "max": 20, "points": [40, 5] }));
        assert_eq!(range_fractions(&cut), (0.0, 1.0));
        let swapped = range(serde_json::json!({ "type": "range", "min": 0, "max": 10, "points": [8, 2] }));
        assert_eq!(range_fractions(&swapped), (0.2, 0.8));
        // Missing limits are 0 and 1, missing ends are the limits, and a flat track fills nothing.
        assert_eq!(range_bounds(&Node::default()), (0.0, 1.0, 0.0, 1.0));
        assert_eq!(range_fractions(&range(serde_json::json!({ "min": 5, "max": 5, "points": [5, 5] }))), (0.0, 0.0));
        assert_eq!(range_bounds(&range(serde_json::json!({ "min": 9, "max": 3 }))), (3.0, 9.0, 3.0, 9.0));
        assert_eq!(range_value_text(&range(serde_json::json!({ "min": 0, "max": 1, "points": [0.125, 0.5] }))), "0.13 to 0.5");
    }
}
