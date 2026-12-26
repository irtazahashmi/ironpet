//! What the chat draws from the host's items: tool calls folded into one summary row, the clock under each message, and the
//! markdown of a reply. The Mac chat is the reference. No GUI code, so a test can drive it.

use crate::inbox::epoch;
use crate::models::ChatItem;

/// A row of the transcript.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Row {
    User { id: String, text: String, time: Option<String> },
    Assistant { id: String, blocks: Vec<Block>, time: Option<String> },
    /// Consecutive tool calls, folded. `lines` are the host's text for each call, shown when the row is opened.
    Tools { id: String, summary: String, status: ToolStatus, lines: Vec<String> },
    Error { id: String, text: String },
    /// A picture or another file sent with a message. The host has its bytes under the row's id.
    Attachment { id: String, name: String, is_image: bool, time: Option<String> },
}

impl Row {
    pub fn id(&self) -> &str {
        match self {
            Row::User { id, .. } | Row::Assistant { id, .. } | Row::Tools { id, .. } | Row::Error { id, .. } | Row::Attachment { id, .. } => id,
        }
    }
}

/// The icon of a tool row.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ToolStatus {
    /// Every call succeeded.
    Done,
    /// A call failed.
    Failed,
    /// A call has no result yet.
    Running,
}

/// "08:00" for an ISO time, in the zone `offset_secs` east of UTC names.
pub fn clock(iso: &str, offset_secs: i32) -> Option<String> {
    let local = epoch(iso)? + i64::from(offset_secs);
    let minutes = local.rem_euclid(86_400) / 60;
    Some(format!("{:02}:{:02}", minutes / 60, minutes % 60))
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Kind {
    Command,
    Read,
    Edit,
    Search,
    Web,
    Other,
}

fn kind_of(name: Option<&str>) -> Kind {
    match name.unwrap_or("").to_lowercase().as_str() {
        "bash" | "shell" | "terminal" | "execute" | "exec" | "run" | "powershell" => Kind::Command,
        "read" | "notebookread" | "view" | "cat" => Kind::Read,
        "edit" | "write" | "multiedit" | "notebookedit" | "update" | "patch" | "applypatch" => Kind::Edit,
        "grep" | "glob" | "ls" | "search" | "find" | "list" => Kind::Search,
        "webfetch" | "websearch" | "fetch" => Kind::Web,
        _ => Kind::Other,
    }
}

fn plural(n: usize, one: &str, many: &str) -> String {
    format!("{n} {}", if n == 1 { one } else { many })
}

/// "Ran 1 command, read 1 file" for a run of tool calls, in the order each kind first appears.
pub fn tool_summary(names: &[Option<&str>]) -> String {
    let mut counts: Vec<(Kind, usize)> = Vec::new();
    for name in names {
        let kind = kind_of(*name);
        match counts.iter_mut().find(|(k, _)| *k == kind) {
            Some((_, n)) => *n += 1,
            None => counts.push((kind, 1)),
        }
    }
    let parts: Vec<String> = counts
        .into_iter()
        .map(|(kind, n)| match kind {
            Kind::Command => format!("ran {}", plural(n, "command", "commands")),
            Kind::Read => format!("read {}", plural(n, "file", "files")),
            Kind::Edit => format!("edited {}", plural(n, "file", "files")),
            Kind::Search => format!("searched {}", plural(n, "time", "times")),
            Kind::Web => format!("fetched {}", plural(n, "page", "pages")),
            Kind::Other => format!("used {}", plural(n, "tool", "tools")),
        })
        .collect();
    let mut text = parts.join(", ");
    if let Some(first) = text.get(..1) {
        text = first.to_uppercase() + &text[1..];
    }
    text
}

/// The rows of a transcript. Consecutive `tool` items become one row. Items of a kind the desktop does not draw are skipped.
pub fn rows(items: &[ChatItem], offset_secs: i32) -> Vec<Row> {
    let mut rows: Vec<Row> = Vec::new();
    let mut tools: Vec<&ChatItem> = Vec::new();
    fn flush(rows: &mut Vec<Row>, tools: &mut Vec<&ChatItem>) {
        let Some(first) = tools.first() else { return };
        let names: Vec<Option<&str>> = tools
            .iter()
            .map(|t| t.run.as_ref().and_then(|r| r.name.as_deref()))
            .collect();
        let status = if tools.iter().any(|t| t.ok == Some(false)) {
            ToolStatus::Failed
        } else if tools.iter().any(|t| t.ok.is_none()) {
            ToolStatus::Running
        } else {
            ToolStatus::Done
        };
        rows.push(Row::Tools {
            id: first.id.clone(),
            summary: tool_summary(&names),
            status,
            lines: tools.iter().filter_map(|t| t.text.clone()).collect(),
        });
        tools.clear();
    }
    for item in items {
        if item.kind == "tool" {
            tools.push(item);
            continue;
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
        let text = item.text.clone().unwrap_or_default();
        if text.is_empty() {
            continue;
        }
        let time = item.date.as_deref().and_then(|d| clock(d, offset_secs));
        let row = match item.kind.as_str() {
            "user" => Row::User { id: item.id.clone(), text, time },
            "assistant" => Row::Assistant { id: item.id.clone(), blocks: markdown(&text), time },
            "error" => Row::Error { id: item.id.clone(), text },
            _ => continue,
        };
        flush(&mut rows, &mut tools);
        rows.push(row);
    }
    flush(&mut rows, &mut tools);
    rows
}

/// A piece of text with one look.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Span {
    pub text: String,
    pub style: Style,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Style {
    Plain,
    Bold,
    Italic,
    Code,
    /// The label of a link, drawn in the accent colour.
    Link,
}

/// A block of a reply.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Block {
    Paragraph(Vec<Span>),
    Heading(Vec<Span>),
    Bullet(Vec<Span>),
    /// A fenced block. Its text is shown as it is.
    Code(String),
}

fn span(text: &str, style: Style) -> Span {
    Span { text: text.to_string(), style }
}

/// Splits one line into plain, `**bold**`, `*italic*` and `` `code` `` spans. A marker with no partner stays as text.
pub fn inline(line: &str) -> Vec<Span> {
    let mut spans = Vec::new();
    let mut plain = String::new();
    let mut rest = line;
    let flush = |plain: &mut String, spans: &mut Vec<Span>| {
        if !plain.is_empty() {
            spans.push(span(plain, Style::Plain));
            plain.clear();
        }
    };
    while !rest.is_empty() {
        let (marker, style) = if rest.starts_with("**") {
            ("**", Style::Bold)
        } else if rest.starts_with('`') {
            ("`", Style::Code)
        } else if rest.starts_with('*') {
            ("*", Style::Italic)
        } else {
            let ch = rest.chars().next().unwrap();
            plain.push(ch);
            rest = &rest[ch.len_utf8()..];
            continue;
        };
        let body = &rest[marker.len()..];
        match body.find(marker).filter(|end| *end > 0) {
            Some(end) => {
                flush(&mut plain, &mut spans);
                spans.push(span(&body[..end], style));
                rest = &body[end + marker.len()..];
            }
            None => {
                plain.push_str(marker);
                rest = body;
            }
        }
    }
    flush(&mut plain, &mut spans);
    spans
}

/// Paragraphs, `#` headings, `-` and `*` bullets and fenced code blocks. Consecutive text lines join into one paragraph.
pub fn markdown(text: &str) -> Vec<Block> {
    let mut blocks = Vec::new();
    let mut paragraph: Vec<&str> = Vec::new();
    let mut code: Option<Vec<&str>> = None;
    fn end_paragraph(blocks: &mut Vec<Block>, paragraph: &mut Vec<&str>) {
        if !paragraph.is_empty() {
            blocks.push(Block::Paragraph(inline(&paragraph.join(" "))));
            paragraph.clear();
        }
    }
    for line in text.lines() {
        if line.trim_start().starts_with("```") {
            match code.take() {
                Some(lines) => blocks.push(Block::Code(lines.join("\n"))),
                None => {
                    end_paragraph(&mut blocks, &mut paragraph);
                    code = Some(Vec::new());
                }
            }
            continue;
        }
        if let Some(lines) = &mut code {
            lines.push(line);
            continue;
        }
        let trimmed = line.trim();
        if trimmed.is_empty() {
            end_paragraph(&mut blocks, &mut paragraph);
        } else if let Some(title) = trimmed.strip_prefix('#') {
            end_paragraph(&mut blocks, &mut paragraph);
            blocks.push(Block::Heading(inline(title.trim_start_matches('#').trim())));
        } else if let Some(item) = trimmed.strip_prefix("- ").or_else(|| trimmed.strip_prefix("* ")) {
            end_paragraph(&mut blocks, &mut paragraph);
            blocks.push(Block::Bullet(inline(item)));
        } else {
            paragraph.push(trimmed);
        }
    }
    // An unclosed fence still shows what was written, as a reply that is still streaming has one.
    if let Some(lines) = code {
        blocks.push(Block::Code(lines.join("\n")));
    }
    end_paragraph(&mut blocks, &mut paragraph);
    blocks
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
    fn a_file_of_a_message_is_a_row_with_or_without_text() {
        let picture = ChatItem { text: None, ..item("p", "screenshot", "") };
        let log = ChatItem { file_name: Some("a.log".into()), is_image: Some(false), ..item("f", "screenshot", "") };
        let rows = rows(&[picture, log], 0);
        assert!(matches!(&rows[0], Row::Attachment { is_image: true, id, name, .. } if id == "p" && name == "Picture"));
        assert!(matches!(&rows[1], Row::Attachment { is_image: false, name, .. } if name == "a.log"));
    }

    fn tool(id: &str, name: &str, ok: Option<bool>) -> ChatItem {
        ChatItem {
            ok,
            run: Some(ToolRunInfo { name: Some(name.into()) }),
            ..item(id, "tool", &format!("{name} output"))
        }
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
    fn a_summary_counts_each_kind_in_the_order_it_first_appears() {
        assert_eq!(tool_summary(&[Some("Bash"), Some("Read")]), "Ran 1 command, read 1 file");
        assert_eq!(tool_summary(&[Some("Edit"), Some("Bash")]), "Edited 1 file, ran 1 command");
        assert_eq!(
            tool_summary(&[Some("Bash"), Some("Read"), Some("Bash"), Some("Read"), Some("Read")]),
            "Ran 2 commands, read 3 files"
        );
        assert_eq!(tool_summary(&[None, Some("Mystery")]), "Used 2 tools");
        assert_eq!(tool_summary(&[Some("Grep")]), "Searched 1 time");
    }

    #[test]
    fn consecutive_tool_items_fold_into_one_row_between_messages() {
        let items = vec![
            item("1", "user", "hi"),
            tool("2", "Bash", Some(true)),
            tool("3", "Read", Some(true)),
            item("4", "assistant", "done"),
            tool("5", "Edit", Some(true)),
        ];
        let rows = rows(&items, 0);
        assert_eq!(rows.len(), 4);
        match &rows[1] {
            Row::Tools { id, summary, status, lines } => {
                assert_eq!(id, "2");
                assert_eq!(summary, "Ran 1 command, read 1 file");
                assert_eq!(*status, ToolStatus::Done);
                assert_eq!(lines.len(), 2);
            }
            other => panic!("expected a tool row, got {other:?}"),
        }
        assert!(matches!(&rows[3], Row::Tools { summary, .. } if summary == "Edited 1 file"));
    }

    #[test]
    fn a_failed_call_marks_the_row_failed_and_an_open_one_running() {
        let failed = rows(&[tool("1", "Bash", Some(false)), tool("2", "Read", Some(true))], 0);
        assert!(matches!(failed[0], Row::Tools { status: ToolStatus::Failed, .. }));
        let running = rows(&[tool("1", "Bash", None)], 0);
        assert!(matches!(running[0], Row::Tools { status: ToolStatus::Running, .. }));
    }

    #[test]
    fn messages_carry_their_clock_and_empty_or_unknown_items_are_skipped() {
        let mut user = item("1", "user", "hi");
        user.date = Some("2026-12-13T08:00:00Z".into());
        let items = vec![user, item("2", "assistant", ""), item("3", "a kind of a newer host", "x")];
        let rows = rows(&items, 0);
        assert_eq!(rows.len(), 1);
        assert!(matches!(&rows[0], Row::User { time: Some(t), .. } if t == "08:00"));
    }

    #[test]
    fn inline_markers_become_styled_spans() {
        let spans = inline("`refreshToken()` resolves **fast** and *later*");
        let styles: Vec<_> = spans.iter().map(|s| (s.text.as_str(), s.style)).collect();
        assert_eq!(
            styles,
            [
                ("refreshToken()", Style::Code),
                (" resolves ", Style::Plain),
                ("fast", Style::Bold),
                (" and ", Style::Plain),
                ("later", Style::Italic),
            ]
        );
    }

    #[test]
    fn a_marker_without_a_partner_stays_as_text() {
        let spans = inline("2 * 3 and `open");
        assert!(spans.iter().all(|s| s.style == Style::Plain));
        let text: String = spans.iter().map(|s| s.text.as_str()).collect();
        assert_eq!(text, "2 * 3 and `open");
    }

    #[test]
    fn blocks_cover_paragraphs_headings_bullets_and_fences() {
        let text = "# Plan\nFirst line\nsecond line\n\n- one\n- two with `code`\n\n```rust\nlet x = 1;\n\nlet y = 2;\n```\nAfter";
        let blocks = markdown(text);
        assert_eq!(blocks.len(), 6);
        assert!(matches!(&blocks[0], Block::Heading(s) if s[0].text == "Plan"));
        assert!(matches!(&blocks[1], Block::Paragraph(s) if s[0].text == "First line second line"));
        assert!(matches!(&blocks[2], Block::Bullet(_)));
        assert!(matches!(&blocks[3], Block::Bullet(s) if s.len() == 2));
        assert_eq!(blocks[4], Block::Code("let x = 1;\n\nlet y = 2;".into()));
        assert!(matches!(&blocks[5], Block::Paragraph(s) if s[0].text == "After"));
    }

    #[test]
    fn an_unclosed_fence_still_shows_its_text() {
        assert_eq!(markdown("```\nls -la"), [Block::Code("ls -la".into())]);
    }
}
