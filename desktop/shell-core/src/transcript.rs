//! What the chat draws from the host's items: tool calls folded into one row of steps, the clock under each message, and the
//! markdown of a reply. The Mac chat is the reference. No GUI code, so a test can drive it.

use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use pulldown_cmark::{CodeBlockKind, Event, Options, Parser, Tag, TagEnd};

use crate::inbox::epoch;
use crate::models::{ChatItem, FormLine, ItemReply};

/// A row of the transcript.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Row {
    User { id: String, text: String, time: Option<String>, reply: Option<ItemReply> },
    Assistant { id: String, blocks: Arc<[Block]>, time: Option<String> },
    /// An assistant message that carries a widget. The card is drawn from the tree the view keeps for `id`, so a row holds only what
    /// tells that it changed, which is the revision.
    Widget { id: String, title: Option<String>, revision: i64, time: Option<String> },
    /// Consecutive tool calls, folded. The steps show when the row is opened.
    Tools { id: String, steps: Vec<ToolStep> },
    Error { id: String, text: String },
    /// A picture or another file sent with a message. The host has its bytes under the row's id.
    Attachment { id: String, name: String, is_image: bool, time: Option<String> },
    /// The read-only record of a question of the agent that was answered or skipped.
    Form { id: String, message: String, skipped: bool, lines: Vec<FormLine> },
}

impl Row {
    pub fn id(&self) -> &str {
        match self {
            Row::User { id, .. } | Row::Assistant { id, .. } | Row::Widget { id, .. } | Row::Tools { id, .. } | Row::Error { id, .. } | Row::Attachment { id, .. } | Row::Form { id, .. } => id,
        }
    }
}

/// One tool call of a folded row.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ToolStep {
    pub id: String,
    /// The host's text, `Ran `ls`` for a command.
    pub text: String,
    /// Whether the call worked. `None` while it runs.
    pub ok: Option<bool>,
    /// The node id of the device that ran the call, when the host says.
    pub ran_node: Option<String>,
    /// The device's name as the host knew it when the call ran.
    pub ran_name: Option<String>,
}

/// The mark of a folded tool row.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ToolState {
    /// A call has no result yet.
    Running,
    /// A call failed.
    Failed,
    /// Every call succeeded.
    Done,
}

/// "08:00" for an ISO time, in the zone `offset_secs` east of UTC names.
pub fn clock(iso: &str, offset_secs: i32) -> Option<String> {
    let local = epoch(iso)? + i64::from(offset_secs);
    let minutes = local.rem_euclid(86_400) / 60;
    Some(format!("{:02}:{:02}", minutes / 60, minutes % 60))
}

/// A step that is still running makes the row running, then a failed one makes it failed. As on the Mac.
pub fn tool_state(steps: &[ToolStep]) -> ToolState {
    if steps.iter().any(|s| s.ok.is_none()) {
        ToolState::Running
    } else if steps.iter().any(|s| s.ok == Some(false)) {
        ToolState::Failed
    } else {
        ToolState::Done
    }
}

/// The verb and the noun of a step, from the first word of its text.
fn kind_of(text: &str) -> (&'static str, &'static str) {
    let first = text.split(' ').find(|w| !w.is_empty()).unwrap_or("").to_lowercase();
    match first.as_str() {
        "ran" => ("ran", "command"),
        "read" => ("read", "file"),
        "edited" | "wrote" | "created" => ("edited", "file"),
        "deleted" => ("deleted", "file"),
        "searched" | "grepped" | "listed" | "found" => ("searched", "time"),
        _ => ("used", "tool"),
    }
}

/// Line breaks as single spaces, for a one-line preview.
pub fn single_line(text: &str) -> String {
    text.replace("\r\n", "\n").replace('\r', "\n").replace('\n', " ")
}

/// The text of the folded line. While it is folded and a step runs, it is that step's text. Otherwise it counts the steps by kind:
/// "Ran 2 commands, read 1 file".
pub fn tool_header(steps: &[ToolStep], expanded: bool) -> String {
    if !expanded {
        if let Some(running) = steps.iter().rev().find(|s| s.ok.is_none()) {
            return single_line(&running.text);
        }
    }
    let mut counts: Vec<(&str, &str, usize)> = Vec::new();
    for step in steps {
        let (verb, noun) = kind_of(&step.text);
        match counts.iter_mut().find(|(v, _, _)| *v == verb) {
            Some((_, _, n)) => *n += 1,
            None => counts.push((verb, noun, 1)),
        }
    }
    let text = counts
        .iter()
        .map(|(verb, noun, n)| format!("{verb} {n} {noun}{}", if *n == 1 { "" } else { "s" }))
        .collect::<Vec<_>>()
        .join(", ");
    let mut chars = text.chars();
    match chars.next() {
        Some(first) => first.to_uppercase().collect::<String>() + chars.as_str(),
        None => text,
    }
}

/// A step's text as the verb and the command. The command is what lies between the first and the last backtick, so backticks
/// inside it stay. A step with no pair of backticks is all verb.
pub fn step_parts(text: &str) -> (String, Option<String>) {
    // As on the Mac, a step is split only when it ends in the command's closing backtick.
    if let (Some(first), Some(last)) = (text.find('`'), text.rfind('`')) {
        if last > first && text.trim_end().ends_with('`') {
            let command = &text[first + 1..last];
            if !command.is_empty() {
                return (text[..first].trim_end().to_string(), Some(command.to_string()));
            }
        }
    }
    (text.to_string(), None)
}

/// Whether a step has more to show than its one line: it has a line break.
pub fn has_line_breaks(text: &str) -> bool {
    text.contains(['\n', '\r'])
}

/// "Ran on <device name>" for a step that ran on another node than the chat's owner. `names` are the nodes the host lists.
/// Nothing when the step does not say where it ran, when the owner is not known, or when both are the same node.
/// A node that `names` does not list takes `ran_name`, the name the host recorded with the step, before "Another device".
pub fn ran_on_label(ran_node: Option<&str>, ran_name: Option<&str>, owner: Option<&str>, names: &[(String, String)]) -> Option<String> {
    let (ran, owner) = (ran_node?, owner?);
    if ran == owner {
        return None;
    }
    let listed = names.iter().find(|(node, _)| node == ran).map(|(_, name)| name.trim()).filter(|n| !n.is_empty());
    let name = listed.or(ran_name.map(str::trim).filter(|n| !n.is_empty()));
    Some(format!("Ran on {}", name.unwrap_or("Another device")))
}

/// Only these addresses open from a link: http, https and mailto. Nothing else, such as `javascript:`, `file:` or a relative one.
pub fn link_is_openable(url: &str) -> bool {
    let lower = url.to_ascii_lowercase();
    ["http://", "https://", "mailto:"].iter().any(|scheme| lower.starts_with(scheme) && lower.len() > scheme.len())
}

/// The parsed markdown of the assistant messages on screen. A message is parsed again only when its text changed.
#[derive(Debug, Default)]
pub struct MarkdownCache {
    entries: HashMap<(String, String), (String, Arc<[Block]>)>,
    seen: HashSet<(String, String)>,
    /// How many times a message was parsed, for tests.
    pub parses: usize,
}

impl MarkdownCache {
    /// The blocks of message `id` of `pet`. `begin` starts a pass and `finish` drops what the pass did not ask for.
    pub fn blocks(&mut self, pet: &str, id: &str, text: &str) -> Arc<[Block]> {
        let key = (pet.to_string(), id.to_string());
        self.seen.insert(key.clone());
        if let Some((cached, blocks)) = self.entries.get(&key) {
            if cached == text {
                return blocks.clone();
            }
        }
        self.parses += 1;
        let blocks: Arc<[Block]> = markdown(text).into();
        self.entries.insert(key, (text.to_string(), blocks.clone()));
        blocks
    }

    pub fn begin(&mut self) {
        self.seen.clear();
    }

    /// Forgets the messages that were not asked for since `begin`.
    pub fn finish(&mut self) {
        let seen = &self.seen;
        self.entries.retain(|key, _| seen.contains(key));
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }
}

/// The rows of a transcript for `pet`. Consecutive `tool` items become one row. Items of a kind the desktop does not draw are
/// skipped. A reply is parsed through `cache`, so a message that did not change is not parsed again.
pub fn rows(items: &[ChatItem], offset_secs: i32, cache: &mut MarkdownCache, pet: &str) -> Vec<Row> {
    cache.begin();
    let mut rows: Vec<Row> = Vec::new();
    let mut tools: Vec<&ChatItem> = Vec::new();
    fn flush(rows: &mut Vec<Row>, tools: &mut Vec<&ChatItem>) {
        let Some(first) = tools.first() else { return };
        rows.push(Row::Tools {
            id: first.id.clone(),
            steps: tools
                .iter()
                .map(|t| ToolStep {
                    id: t.id.clone(),
                    text: t.text.clone().unwrap_or_default(),
                    ok: t.ok,
                    ran_node: t.run.as_ref().and_then(|r| r.ran_node.clone()),
                    ran_name: t.run.as_ref().and_then(|r| r.ran_name.clone()),
                })
                .collect(),
        });
        tools.clear();
    }
    for item in items {
        if item.kind == "tool" {
            // The two tools that make a widget are not steps to show: the card is their result.
            if item.run.as_ref().and_then(|r| r.name.as_deref()).is_some_and(crate::chat_widget::is_widget_tool) {
                continue;
            }
            tools.push(item);
            continue;
        }
        if item.kind == "assistant" {
            if let Some(widget) = &item.widget {
                flush(&mut rows, &mut tools);
                rows.push(Row::Widget {
                    id: item.id.clone(),
                    title: widget.title.clone().filter(|t| !t.trim().is_empty()),
                    revision: widget.revision,
                    time: item.date.as_deref().and_then(|d| clock(d, offset_secs)),
                });
                continue;
            }
        }
        if item.kind == "screenshot" {
            flush(&mut rows, &mut tools);
            rows.push(Row::Attachment {
                id: item.id.clone(),
                name: item.file_name.clone().unwrap_or_else(|| "Picture".into()),
                is_image: item.is_image.unwrap_or(true),
                time: item.date.as_deref().and_then(|d| clock(d, offset_secs)),
            });
            continue;
        }
        if item.kind == "form" {
            flush(&mut rows, &mut tools);
            rows.push(Row::Form {
                id: item.id.clone(),
                message: item.text.clone().unwrap_or_default(),
                skipped: item.skipped.unwrap_or(false),
                lines: item.lines.clone().unwrap_or_default(),
            });
            continue;
        }
        let text = item.text.clone().unwrap_or_default();
        if text.is_empty() {
            continue;
        }
        let time = item.date.as_deref().and_then(|d| clock(d, offset_secs));
        let row = match item.kind.as_str() {
            "user" => Row::User { id: item.id.clone(), text, time, reply: item.reply.clone() },
            "assistant" => Row::Assistant { id: item.id.clone(), blocks: cache.blocks(pet, &item.id, &text), time },
            "error" => Row::Error { id: item.id.clone(), text },
            _ => continue,
        };
        flush(&mut rows, &mut tools);
        rows.push(row);
    }
    flush(&mut rows, &mut tools);
    cache.finish();
    rows
}

/// How a piece of text looks. Styles nest, so a link can be bold and code can be struck through.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Style {
    pub bold: bool,
    pub italic: bool,
    pub code: bool,
    pub strike: bool,
    /// The address the text opens, as written.
    pub link: Option<String>,
    /// The text is the description of a picture, `![description](address)`. Its link is the picture's address.
    pub image: bool,
}

impl Style {
    pub fn plain() -> Self {
        Self::default()
    }

    pub fn bold() -> Self {
        Self { bold: true, ..Self::default() }
    }

    pub fn code() -> Self {
        Self { code: true, ..Self::default() }
    }

    pub fn link(url: &str) -> Self {
        Self { link: Some(url.to_string()), ..Self::default() }
    }
}

/// A piece of text with one look.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Span {
    pub text: String,
    pub style: Style,
}

impl Span {
    pub fn new(text: &str, style: Style) -> Self {
        Self { text: text.to_string(), style }
    }
}

/// What starts a list item.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Marker {
    Bullet,
    Number(u64),
    /// A task item, done or not.
    Task(bool),
}

/// One item of a list. Nested lists are flattened into the same list with a higher `indent`, as on the Mac.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ListItem {
    pub indent: usize,
    pub marker: Marker,
    pub spans: Vec<Span>,
}

/// A block of a reply.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Block {
    Paragraph(Vec<Span>),
    Heading { level: u8, spans: Vec<Span> },
    List(Vec<ListItem>),
    Quote(Vec<Block>),
    /// A fenced block. Its text is shown as it is.
    Code { language: Option<String>, text: String },
    Table { header: Vec<Vec<Span>>, rows: Vec<Vec<Vec<Span>>> },
    Rule,
    /// A paragraph that is only `![description](path)`, where the path is a file on the server's computer. The chat shows the picture.
    Image { alt: String, path: String },
    /// A line that is only a `[Connect Notion](ironpet://connect/notion)` link. The chat draws a button that opens Settings, Connect
    /// apps, at that app's step.
    Connect { label: String, slug: String },
}

/// The description and path of a paragraph that is one picture of a file on the server. A picture among other text stays a link, and a
/// picture of a web address stays one too.
fn only_server_image(spans: &[Span]) -> Option<(String, String)> {
    let first = spans.first()?;
    let link = first.style.link.as_deref()?;
    let one_picture = spans.iter().all(|s| s.style.image && s.style.link.as_deref() == Some(link));
    let path = crate::where_is::server_file(link)?;
    one_picture.then(|| (plain_text(spans), path))
}

/// The text of some spans, without their looks.
pub fn plain_text(spans: &[Span]) -> String {
    spans.iter().map(|s| s.text.as_str()).collect()
}

fn push_span(spans: &mut Vec<Span>, text: &str, style: &Style) {
    if text.is_empty() {
        return;
    }
    match spans.last_mut() {
        Some(last) if last.style == *style => last.text.push_str(text),
        _ => spans.push(Span::new(text, style.clone())),
    }
}

/// Cuts a trailing full stop, comma and the like from a bare address. A closing bracket stays when the address has its opening one.
fn trim_url(url: &str) -> &str {
    let mut end = url.len();
    loop {
        let candidate = &url[..end];
        let Some(last) = candidate.chars().last() else { break };
        let cut = match last {
            '.' | ',' | ';' | ':' | '!' | '?' | '\'' | '"' | '*' => true,
            ')' => candidate.matches(')').count() > candidate.matches('(').count(),
            ']' => candidate.matches(']').count() > candidate.matches('[').count(),
            _ => false,
        };
        if !cut {
            break;
        }
        end -= last.len_utf8();
    }
    &url[..end]
}

/// Pushes `text` as spans, with each bare `http://` or `https://` address as a link.
fn push_text(spans: &mut Vec<Span>, text: &str, style: &Style) {
    if style.link.is_some() || style.code {
        push_span(spans, text, style);
        return;
    }
    let mut rest = text;
    while !rest.is_empty() {
        let start = [rest.find("https://"), rest.find("http://")].into_iter().flatten().min();
        let Some(start) = start else { break };
        let after = &rest[start..];
        let word_end = after.find(char::is_whitespace).unwrap_or(after.len());
        let url = trim_url(&after[..word_end]);
        let scheme = if url.starts_with("https://") { 8 } else { 7 };
        if url.len() <= scheme {
            push_span(spans, &rest[..start + scheme], style);
            rest = &rest[start + scheme..];
            continue;
        }
        push_span(spans, &rest[..start], style);
        let mut linked = style.clone();
        linked.link = Some(url.to_string());
        push_span(spans, url, &linked);
        rest = &after[url.len()..];
    }
    push_span(spans, rest, style);
}

struct Builder {
    /// The finished blocks of each open quote. The first entry is the reply itself.
    sinks: Vec<Vec<Block>>,
    spans: Vec<Span>,
    /// The text since the last tag, held so a bare address that the parser split is found whole.
    pending: String,
    style: Style,
    styles: Vec<Style>,
    /// Open lists, each with the number of its next item.
    lists: Vec<Option<u64>>,
    items: Vec<ListItem>,
    item: Option<ListItem>,
    code: Option<(Option<String>, String)>,
    table: Option<(Vec<Vec<Span>>, Vec<Vec<Vec<Span>>>, Vec<Vec<Span>>)>,
}

impl Builder {
    fn flush_text(&mut self) {
        if !self.pending.is_empty() {
            let text = std::mem::take(&mut self.pending);
            push_text(&mut self.spans, &text, &self.style);
        }
    }

    fn block(&mut self, block: Block) {
        if let Some(sink) = self.sinks.last_mut() {
            sink.push(block);
        }
    }

    fn take_spans(&mut self) -> Vec<Span> {
        self.flush_text();
        std::mem::take(&mut self.spans)
    }

    /// Ends the open list item with the spans so far.
    fn end_item(&mut self) {
        let spans = self.take_spans();
        if let Some(mut item) = self.item.take() {
            item.spans.extend(spans);
            self.items.push(item);
        } else if !spans.is_empty() {
            // Text after a nested list: an item of its own, so nothing written disappears.
            self.items.push(ListItem { indent: self.lists.len().saturating_sub(1), marker: Marker::Bullet, spans });
        }
    }

    fn end_paragraph(&mut self) {
        let spans = self.take_spans();
        if spans.is_empty() {
            return;
        }
        if let Some(item) = self.item.as_mut() {
            if !item.spans.is_empty() {
                push_span(&mut item.spans, "\n", &Style::plain());
            }
            item.spans.extend(spans);
        } else if let Some((alt, path)) = only_server_image(&spans) {
            self.block(Block::Image { alt, path });
        } else {
            self.block(Block::Paragraph(spans));
        }
    }

    fn handle(&mut self, event: Event<'_>) {
        match event {
            Event::Text(text) => {
                if let Some((_, code)) = self.code.as_mut() {
                    code.push_str(&text);
                } else {
                    self.pending.push_str(&text);
                }
            }
            Event::SoftBreak | Event::HardBreak => self.pending.push('\n'),
            Event::Html(text) | Event::InlineHtml(text) => self.pending.push_str(&text),
            Event::Code(text) => {
                self.flush_text();
                let mut style = self.style.clone();
                style.code = true;
                push_span(&mut self.spans, &text, &style);
            }
            Event::Rule => self.block(Block::Rule),
            Event::TaskListMarker(done) => {
                if let Some(item) = self.item.as_mut() {
                    item.marker = Marker::Task(done);
                }
            }
            Event::Start(tag) => self.start(tag),
            Event::End(tag) => self.end(tag),
            _ => {}
        }
    }

    fn start(&mut self, tag: Tag<'_>) {
        match tag {
            Tag::Emphasis => self.push_style(|s| s.italic = true),
            Tag::Strong => self.push_style(|s| s.bold = true),
            Tag::Strikethrough => self.push_style(|s| s.strike = true),
            Tag::Link { dest_url, .. } => {
                let url = dest_url.to_string();
                self.push_style(move |s| s.link = Some(url));
            }
            Tag::Image { dest_url, .. } => {
                let url = dest_url.to_string();
                self.push_style(move |s| {
                    s.link = Some(url);
                    s.image = true;
                });
            }
            Tag::BlockQuote(_) => self.sinks.push(Vec::new()),
            Tag::CodeBlock(kind) => {
                let language = match kind {
                    CodeBlockKind::Fenced(info) => info.split_whitespace().next().map(str::to_string),
                    CodeBlockKind::Indented => None,
                };
                self.code = Some((language, String::new()));
            }
            Tag::List(start) => {
                if self.lists.is_empty() {
                    self.items.clear();
                } else {
                    self.end_item();
                }
                self.lists.push(start);
            }
            Tag::Item => {
                let indent = self.lists.len().saturating_sub(1);
                let marker = match self.lists.last_mut() {
                    Some(Some(n)) => {
                        let marker = Marker::Number(*n);
                        *n += 1;
                        marker
                    }
                    _ => Marker::Bullet,
                };
                self.item = Some(ListItem { indent, marker, spans: Vec::new() });
            }
            Tag::Table(_) => self.table = Some((Vec::new(), Vec::new(), Vec::new())),
            _ => {}
        }
    }

    fn end(&mut self, tag: TagEnd) {
        match tag {
            TagEnd::Emphasis | TagEnd::Strong | TagEnd::Strikethrough | TagEnd::Link | TagEnd::Image => {
                self.flush_text();
                self.style = self.styles.pop().unwrap_or_default();
            }
            TagEnd::Paragraph => self.end_paragraph(),
            TagEnd::Heading(level) => {
                let spans = self.take_spans();
                self.block(Block::Heading { level: level as u8, spans });
            }
            TagEnd::BlockQuote(_) => {
                self.flush_text();
                let spans = std::mem::take(&mut self.spans);
                if !spans.is_empty() {
                    self.block(Block::Paragraph(spans));
                }
                if let Some(blocks) = self.sinks.pop() {
                    self.block(Block::Quote(blocks));
                }
            }
            TagEnd::CodeBlock => {
                if let Some((language, mut text)) = self.code.take() {
                    if text.ends_with('\n') {
                        text.pop();
                    }
                    if self.item.is_some() {
                        let item = self.item.as_mut().unwrap();
                        if !item.spans.is_empty() {
                            push_span(&mut item.spans, "\n", &Style::plain());
                        }
                        push_span(&mut item.spans, &text, &Style::code());
                    } else {
                        self.block(Block::Code { language, text });
                    }
                }
            }
            TagEnd::Item => self.end_item(),
            TagEnd::List(_) => {
                self.end_item();
                self.lists.pop();
                if self.lists.is_empty() {
                    let items = std::mem::take(&mut self.items);
                    if !items.is_empty() {
                        self.block(Block::List(items));
                    }
                }
            }
            TagEnd::TableCell => {
                let spans = self.take_spans();
                if let Some(table) = self.table.as_mut() {
                    table.2.push(spans);
                }
            }
            TagEnd::TableHead => {
                if let Some(table) = self.table.as_mut() {
                    table.0 = std::mem::take(&mut table.2);
                }
            }
            TagEnd::TableRow => {
                if let Some(table) = self.table.as_mut() {
                    let row = std::mem::take(&mut table.2);
                    table.1.push(row);
                }
            }
            TagEnd::Table => {
                if let Some((header, mut rows, _)) = self.table.take() {
                    let width = rows.iter().map(Vec::len).chain([header.len()]).max().unwrap_or(0);
                    let mut header = header;
                    header.resize(width, Vec::new());
                    for row in &mut rows {
                        row.resize(width, Vec::new());
                    }
                    self.block(Block::Table { header, rows });
                }
            }
            _ => {}
        }
    }

    fn push_style(&mut self, change: impl FnOnce(&mut Style)) {
        self.flush_text();
        self.styles.push(self.style.clone());
        change(&mut self.style);
    }
}

/// The blocks of a reply: paragraphs, headings, lists, quotes, tables, rules and code. A single line break in a paragraph stays
/// a line break. A marker that is still open, as in a reply that is still streaming, shows as the text written so far.
pub fn markdown(text: &str) -> Vec<Block> {
    let mut builder = Builder {
        sinks: vec![Vec::new()],
        spans: Vec::new(),
        pending: String::new(),
        style: Style::plain(),
        styles: Vec::new(),
        lists: Vec::new(),
        items: Vec::new(),
        item: None,
        code: None,
        table: None,
    };
    let options = Options::ENABLE_TABLES | Options::ENABLE_STRIKETHROUGH | Options::ENABLE_TASKLISTS;
    for event in Parser::new_ext(text, options) {
        builder.handle(event);
    }
    // Text the parser left open at the end of the input still shows.
    builder.end_paragraph();
    connect_blocks(builder.sinks.swap_remove(0))
}

/// The label and app of spans that are only a connect link, such as `[Connect Notion](ironpet://connect/notion)`.
fn connect_of(spans: &[Span]) -> Option<(String, String)> {
    let [span] = spans else { return None };
    let slug = crate::connections::connect_link_slug(span.style.link.as_deref()?)?;
    (!span.text.is_empty()).then(|| (span.text.clone(), slug))
}

/// Turns each paragraph or list item that is only a connect link into a `Block::Connect`. A link inside a sentence stays text.
fn connect_blocks(blocks: Vec<Block>) -> Vec<Block> {
    let mut out = Vec::new();
    for block in blocks {
        match block {
            Block::Paragraph(spans) => match connect_of(&spans) {
                Some((label, slug)) => out.push(Block::Connect { label, slug }),
                None => out.push(Block::Paragraph(spans)),
            },
            Block::List(items) => {
                let mut rest = Vec::new();
                for item in items {
                    match connect_of(&item.spans) {
                        Some((label, slug)) if item.indent == 0 => {
                            if !rest.is_empty() {
                                out.push(Block::List(std::mem::take(&mut rest)));
                            }
                            out.push(Block::Connect { label, slug });
                        }
                        _ => rest.push(item),
                    }
                }
                if !rest.is_empty() {
                    out.push(Block::List(rest));
                }
            }
            other => out.push(other),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::ToolRunInfo;

    fn item(id: &str, kind: &str, text: &str) -> ChatItem {
        ChatItem {
            id: id.into(),
            kind: kind.into(),
            text: Some(text.into()),
            ..Default::default()
        }
    }

    #[test]
    fn a_user_message_keeps_the_quote_the_host_made_of_the_message_it_answers() {
        let item: ChatItem = serde_json::from_value(serde_json::json!({
            "id": "u1", "kind": "user", "text": "why?",
            "reply": { "item_id": "a1", "sender": "Ghost", "text": "the part", "selection": true, "from_user": false }
        }))
        .unwrap();
        let rows = rows_of(&[item]);
        let Row::User { reply: Some(reply), .. } = &rows[0] else { panic!("a user row with a reply") };
        assert_eq!((reply.sender.as_str(), reply.text.as_str(), reply.selection, reply.from_user), ("Ghost", "the part", Some(true), Some(false)));
        // A message without one, and a reply with only some of the fields, still read.
        let plain = rows_of(&[item_plain()]);
        assert!(matches!(&plain[0], Row::User { reply: None, .. }));
        let thin: ChatItem = serde_json::from_value(serde_json::json!({ "id": "u2", "kind": "user", "text": "x", "reply": { "sender": "You" } })).unwrap();
        assert!(matches!(&rows_of(&[thin])[0], Row::User { reply: Some(r), .. } if r.sender == "You" && r.text.is_empty()));
    }

    fn item_plain() -> ChatItem {
        item("u3", "user", "hello")
    }

    fn rows_of(items: &[ChatItem]) -> Vec<Row> {
        rows(items, 0, &mut MarkdownCache::default(), "pet")
    }

    #[test]
    fn a_line_that_is_only_a_connect_link_becomes_a_connect_block() {
        let blocks = markdown("Notion is not connected.\n\n[Connect Notion](ironpet://connect/notion)\n\n- [Connect Slack](ironpet://connect/Slack)");
        assert_eq!(blocks.len(), 3);
        assert!(matches!(&blocks[0], Block::Paragraph(_)));
        assert_eq!(blocks[1], Block::Connect { label: "Connect Notion".into(), slug: "notion".into() });
        assert_eq!(blocks[2], Block::Connect { label: "Connect Slack".into(), slug: "slack".into() });
        // Any other link, or a connect link inside a sentence, stays text.
        for text in ["[Docs](https://example.com)", "See [Connect Notion](ironpet://connect/notion) now", "[Connect](ironpet://pair?c=1)", "[](ironpet://connect/notion)"] {
            assert!(markdown(text).iter().all(|b| !matches!(b, Block::Connect { .. })), "{text}");
        }
    }

    #[test]
    fn an_answered_or_skipped_question_is_a_read_only_row_with_its_lines() {
        let answered: ChatItem = serde_json::from_value(serde_json::json!({
            "id": "f1", "kind": "form", "text": "Please answer.", "skipped": false,
            "lines": [{"question": "Test runner", "answer": "XCTest"}, {"question": "Checks", "answer": "lint, build"}]
        }))
        .unwrap();
        let skipped: ChatItem = serde_json::from_value(serde_json::json!({ "id": "f2", "kind": "form", "text": "", "skipped": true, "lines": [] })).unwrap();
        let rows = rows_of(&[item("u", "user", "hi"), answered, skipped]);
        assert_eq!(rows.len(), 3);
        let Row::Form { id, message, skipped, lines } = &rows[1] else { panic!("a form row") };
        assert_eq!((id.as_str(), message.as_str(), *skipped), ("f1", "Please answer.", false));
        assert_eq!(lines.len(), 2);
        assert_eq!((lines[0].question.as_str(), lines[0].answer.as_str()), ("Test runner", "XCTest"));
        assert!(matches!(&rows[2], Row::Form { skipped: true, lines, .. } if lines.is_empty()));
    }

    #[test]
    fn a_file_of_a_message_is_a_row_with_or_without_text() {
        let picture = ChatItem { text: None, ..item("p", "screenshot", "") };
        let log = ChatItem { file_name: Some("a.log".into()), is_image: Some(false), ..item("f", "screenshot", "") };
        let rows = rows_of(&[picture, log]);
        assert!(matches!(&rows[0], Row::Attachment { is_image: true, id, name, .. } if id == "p" && name == "Picture"));
        assert!(matches!(&rows[1], Row::Attachment { is_image: false, name, .. } if name == "a.log"));
    }

    #[test]
    fn an_assistant_message_with_a_widget_is_a_widget_row_and_one_without_stays_a_reply() {
        let widget = |title: Option<&str>| crate::chat_widget::ChatWidget {
            tree: Default::default(),
            title: title.map(String::from),
            revision: 3,
        };
        let with = ChatItem { widget: Some(widget(Some("Weather"))), ..item("w", "assistant", "It rains.") };
        let untitled = ChatItem { widget: Some(widget(Some("  "))), ..item("u", "assistant", "It rains.") };
        let plain = item("p", "assistant", "It rains.");
        let rows = rows_of(&[with, untitled, plain]);
        assert!(matches!(&rows[0], Row::Widget { id, title, revision: 3, .. } if id == "w" && title.as_deref() == Some("Weather")));
        assert!(matches!(&rows[1], Row::Widget { title: None, .. }));
        assert!(matches!(&rows[2], Row::Assistant { .. }));
    }

    #[test]
    fn the_rows_of_the_widget_tools_are_not_drawn_with_or_without_the_prefix() {
        let rows = rows_of(&[
            tool("a", "mcp__ironpet__chat_widget_guide", Some(true)),
            tool("b", "chat_widget_show", Some(true)),
            tool("c", "mcp__ironpet__chat_widget_show", Some(true)),
            item("r", "assistant", "Here it is."),
        ]);
        assert_eq!(rows.len(), 1);
        assert!(matches!(&rows[0], Row::Assistant { .. }));
        // Another tool beside them still folds into a row.
        let rows = rows_of(&[tool("a", "mcp__ironpet__chat_widget_show", Some(true)), tool("b", "Bash", Some(true))]);
        assert!(matches!(&rows[..], [Row::Tools { steps, .. }] if steps.len() == 1 && steps[0].id == "b"));
    }

    fn tool(id: &str, name: &str, ok: Option<bool>) -> ChatItem {
        ChatItem {
            ok,
            run: Some(ToolRunInfo { name: Some(name.into()), ran_node: None, ran_name: None }),
            ..item(id, "tool", &format!("{name} output"))
        }
    }

    fn step(text: &str, ok: Option<bool>) -> ToolStep {
        ToolStep { id: text.into(), text: text.into(), ok, ran_node: None, ran_name: None }
    }

    #[test]
    fn the_clock_uses_the_given_offset_and_wraps_the_day() {
        assert_eq!(clock("2026-12-13T08:00:00Z", 0).as_deref(), Some("08:00"));
        assert_eq!(clock("2026-12-13T08:05:00Z", 3600).as_deref(), Some("09:05"));
        assert_eq!(clock("2026-12-13T23:30:00Z", 3600).as_deref(), Some("00:30"));
        assert_eq!(clock("2026-12-13T00:10:00Z", -3600).as_deref(), Some("23:10"));
        assert_eq!(clock("nope", 0), None);
    }

    #[test]
    fn the_header_counts_each_kind_by_the_first_word_in_the_order_it_first_appears() {
        let done = |t: &str| step(t, Some(true));
        assert_eq!(tool_header(&[done("Ran `ls`"), done("Read a.rs")], false), "Ran 1 command, read 1 file");
        assert_eq!(tool_header(&[done("Edited a.rs"), done("Ran `ls`")], false), "Edited 1 file, ran 1 command");
        assert_eq!(
            tool_header(&[done("Ran `a`"), done("Read a"), done("Ran `b`"), done("Read b"), done("Read c")], false),
            "Ran 2 commands, read 3 files"
        );
        assert_eq!(tool_header(&[done("Wrote a"), done("Created b"), done("Deleted c")], false), "Edited 2 files, deleted 1 file");
        assert_eq!(tool_header(&[done("Mystery"), done("Other")], false), "Used 2 tools");
        assert_eq!(tool_header(&[done("Grepped x")], false), "Searched 1 time");
    }

    #[test]
    fn a_folded_row_shows_the_running_step_and_an_open_one_the_counts() {
        let steps = [step("Ran `ls`", Some(true)), step("Ran `sleep 9`\nand more", None)];
        assert_eq!(tool_header(&steps, false), "Ran `sleep 9` and more");
        assert_eq!(tool_header(&steps, true), "Ran 2 commands");
    }

    #[test]
    fn a_running_step_comes_before_a_failed_one() {
        let running = [step("a", Some(false)), step("b", None)];
        assert_eq!(tool_state(&running), ToolState::Running);
        assert_eq!(tool_state(&[step("a", Some(false)), step("b", Some(true))]), ToolState::Failed);
        assert_eq!(tool_state(&[step("a", Some(true))]), ToolState::Done);
    }

    #[test]
    fn consecutive_tool_items_fold_into_one_row_that_keeps_each_steps_text_and_result() {
        let items = vec![
            item("1", "user", "hi"),
            tool("2", "Bash", Some(true)),
            tool("3", "Read", Some(false)),
            tool("4", "Edit", None),
            item("5", "assistant", "done"),
            tool("6", "Edit", Some(true)),
        ];
        let rows = rows_of(&items);
        assert_eq!(rows.len(), 4);
        match &rows[1] {
            Row::Tools { id, steps } => {
                assert_eq!(id, "2");
                let seen: Vec<_> = steps.iter().map(|s| (s.text.as_str(), s.ok)).collect();
                assert_eq!(seen, [("Bash output", Some(true)), ("Read output", Some(false)), ("Edit output", None)]);
            }
            other => panic!("expected a tool row, got {other:?}"),
        }
        assert!(matches!(&rows[3], Row::Tools { steps, .. } if steps.len() == 1));
    }

    #[test]
    fn a_step_carries_the_node_it_ran_on() {
        let mut call = tool("2", "Bash", Some(true));
        call.run.as_mut().unwrap().ran_node = Some("node-b".into());
        let rows = rows_of(&[call]);
        assert!(matches!(&rows[0], Row::Tools { steps, .. } if steps[0].ran_node.as_deref() == Some("node-b")));
        let parsed: ToolRunInfo = serde_json::from_str(r#"{"name":"Bash","ran_node":"n1"}"#).unwrap();
        assert_eq!(parsed.ran_node.as_deref(), Some("n1"));
    }

    #[test]
    fn messages_carry_their_clock_and_empty_or_unknown_items_are_skipped() {
        let mut user = item("1", "user", "hi");
        user.date = Some("2026-12-13T08:00:00Z".into());
        let items = vec![user, item("2", "assistant", ""), item("3", "a kind of a newer host", "x")];
        let rows = rows_of(&items);
        assert_eq!(rows.len(), 1);
        assert!(matches!(&rows[0], Row::User { time: Some(t), .. } if t == "08:00"));
    }

    #[test]
    fn a_command_step_splits_between_its_first_and_last_backtick() {
        assert_eq!(step_parts("Ran `ls -la`"), ("Ran".into(), Some("ls -la".into())));
        assert_eq!(step_parts("Ran `echo `date``"), ("Ran".into(), Some("echo `date`".into())));
        assert_eq!(step_parts("Read src/main.rs"), ("Read src/main.rs".into(), None));
        assert_eq!(step_parts("Ran `ls` in src"), ("Ran `ls` in src".into(), None));
        assert_eq!(step_parts("Ran `open"), ("Ran `open".into(), None));
        assert_eq!(step_parts("Ran `a\nb`"), ("Ran".into(), Some("a\nb".into())));
    }

    #[test]
    fn only_a_step_with_a_line_break_has_more_to_show_by_text() {
        assert!(has_line_breaks("Ran `a\nb`"));
        assert!(has_line_breaks("a\r\nb"));
        assert!(!has_line_breaks("Ran `ls`"));
    }

    #[test]
    fn the_ran_on_label_names_another_device_and_stays_out_for_the_owner() {
        let names = vec![("n2".to_string(), "Studio".to_string()), ("n3".to_string(), " ".to_string())];
        assert_eq!(ran_on_label(Some("n2"), None, Some("n1"), &names).as_deref(), Some("Ran on Studio"));
        assert_eq!(ran_on_label(Some("n9"), None, Some("n1"), &names).as_deref(), Some("Ran on Another device"));
        assert_eq!(ran_on_label(Some("n3"), None, Some("n1"), &names).as_deref(), Some("Ran on Another device"));
        assert_eq!(ran_on_label(Some("n1"), None, Some("n1"), &names), None);
        assert_eq!(ran_on_label(None, None, Some("n1"), &names), None);
        assert_eq!(ran_on_label(Some("n2"), None, None, &names), None);
        // A desktop client has no node id, so the host sends its device id and its name with the step (S7).
        assert_eq!(ran_on_label(Some("dev-7"), Some("Office PC"), Some("n1"), &names).as_deref(), Some("Ran on Office PC"));
        assert_eq!(ran_on_label(Some("n2"), Some("Old name"), Some("n1"), &names).as_deref(), Some("Ran on Studio"), "a listed node keeps its listed name");
        assert_eq!(ran_on_label(Some("dev-7"), Some("  "), Some("n1"), &names).as_deref(), Some("Ran on Another device"));
    }

    #[test]
    fn only_http_https_and_mailto_addresses_open() {
        for ok in ["https://example.com", "http://example.com/a", "mailto:a@example.com", "HTTPS://EXAMPLE.COM"] {
            assert!(link_is_openable(ok), "{ok}");
        }
        for bad in ["javascript:alert(1)", "file:///etc/passwd", "ftp://example.com", "/relative/path", "example.com", "https://", ""] {
            assert!(!link_is_openable(bad), "{bad}");
        }
    }

    fn only_paragraph(text: &str) -> Vec<Span> {
        match markdown(text).as_slice() {
            [Block::Paragraph(spans)] => spans.clone(),
            other => panic!("expected one paragraph, got {other:?}"),
        }
    }

    #[test]
    fn a_paragraph_that_is_only_a_server_picture_becomes_an_image_block() {
        let blocks = markdown("Here it is.\n\n![glass mockup](/Users/x/glass.png)\n\nDone.");
        assert!(matches!(&blocks[1], Block::Image { alt, path } if alt == "glass mockup" && path == "/Users/x/glass.png"), "{blocks:?}");
        // A picture inside a sentence, or of a web address, stays a link.
        let mixed = markdown("See ![glass](/Users/x/glass.png) here");
        assert!(matches!(mixed.as_slice(), [Block::Paragraph(_)]), "{mixed:?}");
        let web = markdown("![logo](https://example.com/logo.png)");
        assert!(matches!(web.as_slice(), [Block::Paragraph(_)]), "{web:?}");
    }

    #[test]
    fn links_carry_their_address_and_a_bare_address_leaves_its_full_stop() {
        let spans = only_paragraph("See [#12](https://example.com/12), https://example.com/a. and <mailto:a@example.com>");
        let links: Vec<_> = spans.iter().filter_map(|s| s.style.link.as_deref().map(|l| (s.text.as_str(), l))).collect();
        assert_eq!(
            links,
            [("#12", "https://example.com/12"), ("https://example.com/a", "https://example.com/a"), ("mailto:a@example.com", "mailto:a@example.com")]
        );
        let text = plain_text(&spans);
        assert!(text.contains("a. and"), "{text}");
        assert!(spans.iter().any(|s| s.text.starts_with(". and") && s.style.link.is_none()));
    }

    #[test]
    fn styles_nest_and_escapes_stay_literal() {
        let spans = only_paragraph("**bold with a [link](https://example.com) and `code`**");
        let find = |text: &str| spans.iter().find(|s| s.text == text).unwrap_or_else(|| panic!("{text} in {spans:?}")).style.clone();
        assert!(find("bold with a ").bold);
        let link = find("link");
        assert!(link.bold && link.link.as_deref() == Some("https://example.com"));
        let code = find("code");
        assert!(code.bold && code.code);

        let both = only_paragraph("***both***");
        assert!(both[0].style.bold && both[0].style.italic);
        let gone = only_paragraph("~~gone~~");
        assert!(gone[0].style.strike && !gone[0].style.bold);
        assert_eq!(plain_text(&only_paragraph(r"\*not italic\*")), "*not italic*");
        assert!(only_paragraph(r"\*not italic\*").iter().all(|s| !s.style.italic));
    }

    #[test]
    fn a_single_line_break_stays_a_line_break() {
        assert_eq!(plain_text(&only_paragraph("one\ntwo")), "one\ntwo");
    }

    #[test]
    fn two_quoted_lines_are_one_quote_block() {
        match markdown("> a\n> b").as_slice() {
            [Block::Quote(blocks)] => match blocks.as_slice() {
                [Block::Paragraph(spans)] => assert_eq!(plain_text(spans), "a\nb"),
                other => panic!("{other:?}"),
            },
            other => panic!("{other:?}"),
        }
    }

    #[test]
    fn lists_keep_their_numbers_levels_and_task_state() {
        let blocks = markdown("3. three\n   - inner\n4. four\n\n- [x] done\n- [ ] todo");
        let [Block::List(numbered), Block::List(tasks)] = blocks.as_slice() else { panic!("{blocks:?}") };
        let shown: Vec<_> = numbered.iter().map(|i| (i.indent, i.marker, plain_text(&i.spans))).collect();
        assert_eq!(
            shown,
            [
                (0, Marker::Number(3), "three".to_string()),
                (1, Marker::Bullet, "inner".to_string()),
                (0, Marker::Number(4), "four".to_string()),
            ]
        );
        assert_eq!(tasks[0].marker, Marker::Task(true));
        assert_eq!(tasks[1].marker, Marker::Task(false));
        assert_eq!(plain_text(&tasks[0].spans), "done");
    }

    #[test]
    fn paragraphs_of_one_list_item_join_with_a_line_break() {
        let blocks = markdown("- first\n\n  second\n- next");
        let [Block::List(items)] = blocks.as_slice() else { panic!("{blocks:?}") };
        assert_eq!(plain_text(&items[0].spans), "first\nsecond");
        assert_eq!(items.len(), 2);
    }

    #[test]
    fn a_table_has_a_header_padded_rows_and_styled_cells() {
        let blocks = markdown("| a | b | c |\n|---|---|---|\n| **bold** [x](https://e.com) | 2 | 3 |\n| only one |");
        let [Block::Table { header, rows }] = blocks.as_slice() else { panic!("{blocks:?}") };
        assert_eq!(header.len(), 3);
        assert_eq!(plain_text(&header[1]), "b");
        assert_eq!(rows.len(), 2);
        assert!(rows.iter().all(|r| r.len() == 3));
        assert!(rows[0][0][0].style.bold);
        assert!(rows[0][0].iter().any(|s| s.style.link.as_deref() == Some("https://e.com")));
        assert!(rows[1][1].is_empty() && rows[1][2].is_empty());
    }

    #[test]
    fn a_rule_sits_between_two_paragraphs() {
        let blocks = markdown("before\n\n---\n\nafter");
        assert!(matches!(blocks.as_slice(), [Block::Paragraph(_), Block::Rule, Block::Paragraph(_)]));
    }

    #[test]
    fn headings_keep_their_level() {
        let blocks = markdown("# One\n## Two\n### Three");
        let levels: Vec<u8> = blocks.iter().map(|b| if let Block::Heading { level, .. } = b { *level } else { 0 }).collect();
        assert_eq!(levels, [1, 2, 3]);
    }

    #[test]
    fn a_fence_keeps_its_language_and_its_blank_lines() {
        let blocks = markdown("```rust\nlet x = 1;\n\nlet y = 2;\n```\n\n```\nplain\n```");
        assert_eq!(blocks[0], Block::Code { language: Some("rust".into()), text: "let x = 1;\n\nlet y = 2;".into() });
        assert_eq!(blocks[1], Block::Code { language: None, text: "plain".into() });
    }

    fn visible(blocks: &[Block]) -> String {
        let mut out = String::new();
        for block in blocks {
            match block {
                Block::Paragraph(s) | Block::Heading { spans: s, .. } => out.push_str(&plain_text(s)),
                Block::Code { text, .. } => out.push_str(text),
                Block::Quote(b) => out.push_str(&visible(b)),
                Block::List(items) => items.iter().for_each(|i| out.push_str(&plain_text(&i.spans))),
                Block::Table { header, rows } => {
                    header.iter().chain(rows.iter().flatten()).for_each(|c| out.push_str(&plain_text(c)));
                }
                Block::Rule => {}
                Block::Image { alt, .. } => out.push_str(alt),
                Block::Connect { label, .. } => out.push_str(label),
            }
            out.push(' ');
        }
        out
    }

    #[test]
    fn a_reply_that_is_still_streaming_shows_everything_written() {
        let link = visible(&markdown("Read the docs, see [the docs](https://exa"));
        for word in ["Read", "docs,", "see", "the", "docs", "https://exa"] {
            assert!(link.contains(word), "{word} in {link:?}");
        }
        let table = visible(&markdown("Results\n\n| name | count |"));
        for word in ["Results", "name", "count"] {
            assert!(table.contains(word), "{word} in {table:?}");
        }
        let fence = visible(&markdown("Run it:\n\n```sh\ncargo build\nmore wor"));
        for word in ["Run", "it:", "cargo", "build", "more", "wor"] {
            assert!(fence.contains(word), "{word} in {fence:?}");
        }
        assert!(matches!(markdown("```sh\nls").as_slice(), [Block::Code { .. }]));
    }

    #[test]
    fn a_finished_message_is_parsed_once_and_again_only_when_its_text_grows() {
        let mut cache = MarkdownCache::default();
        let mut items = vec![item("1", "assistant", "hello **there**")];
        for _ in 0..100 {
            rows(&items, 0, &mut cache, "ghost");
        }
        assert_eq!(cache.parses, 1);
        items[0].text = Some("hello **there** and more".into());
        rows(&items, 0, &mut cache, "ghost");
        rows(&items, 0, &mut cache, "ghost");
        assert_eq!(cache.parses, 2);
        // The same id of another pet is its own entry.
        rows(&items, 0, &mut cache, "bunny");
        assert_eq!(cache.parses, 3);
        assert_eq!(cache.len(), 1, "a pass keeps only what it asked for");
    }

    #[test]
    fn the_cache_forgets_a_message_that_left_the_chat() {
        let mut cache = MarkdownCache::default();
        rows(&[item("1", "assistant", "a"), item("2", "assistant", "b")], 0, &mut cache, "p");
        assert_eq!(cache.len(), 2);
        rows(&[item("2", "assistant", "b")], 0, &mut cache, "p");
        assert_eq!(cache.len(), 1);
        assert_eq!(cache.parses, 2);
    }
}
