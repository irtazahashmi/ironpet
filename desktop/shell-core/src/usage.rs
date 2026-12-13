//! Settings, Usage: what ironpet itself ran, by feature and model, for a range of days (`GET /v1/usage?range=`). The host does not send
//! a chart or token detail, so the page is a summary line and a table of rows. No GUI code.

use serde::Deserialize;

use crate::pages::PagesHost;

/// The ranges of the Mac's picker.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Range {
    Today,
    Week,
    Month,
    Quarter,
}

impl Range {
    pub const ALL: [Range; 4] = [Self::Today, Self::Week, Self::Month, Self::Quarter];

    pub fn label(self) -> &'static str {
        match self {
            Self::Today => "Today",
            Self::Week => "7 days",
            Self::Month => "30 days",
            Self::Quarter => "90 days",
        }
    }

    /// The `range` the host takes, in days.
    pub fn days(self) -> u32 {
        match self {
            Self::Today => 1,
            Self::Week => 7,
            Self::Month => 30,
            Self::Quarter => 90,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct Row {
    pub feature: String,
    pub model: String,
    pub currency: Option<String>,
    #[serde(default)]
    pub requests: i64,
    pub total_tokens: Option<i64>,
    pub cost: Option<f64>,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct Usage {
    #[serde(default)]
    pub days: u32,
    #[serde(default)]
    pub rows: Vec<Row>,
    #[serde(default)]
    pub today_cost: f64,
    #[serde(default)]
    pub range_cost: f64,
    #[serde(default)]
    pub has_cost: bool,
}

/// What the Mac prints for a number the harness or provider did not report.
pub const NOT_REPORTED: &str = "\u{2013}";

/// The features in the Mac's order, with the title each has there.
const FEATURES: [(&str, &str); 12] = [
    ("chat", "Chat"),
    ("automations", "Automations"),
    ("jobs", "Background jobs"),
    ("voiceMode", "Voice mode"),
    ("meetingSummary", "Meeting summaries"),
    ("voiceTranscription", "Voice transcription"),
    ("meetingTranscription", "Meeting transcription"),
    ("memory", "Memory"),
    ("taskScan", "Task scan"),
    ("replyDraft", "Reply drafts"),
    ("journal", "Journal"),
    ("inboxReview", "Inbox review"),
];

pub fn feature_title(feature: &str) -> String {
    FEATURES
        .iter()
        .find(|(raw, _)| *raw == feature)
        .map_or_else(|| feature.to_string(), |(_, title)| title.to_string())
}

/// Transcription is counted in requests, an agent in turns.
fn is_transcription(feature: &str) -> bool {
    matches!(feature, "voiceTranscription" | "meetingTranscription")
}

/// "148", "12,345" is written "12K" from 10,000 on, as the Mac does. Nothing is a dash.
pub fn count(value: Option<i64>) -> String {
    let Some(value) = value else {
        return NOT_REPORTED.into();
    };
    if value >= 1_000_000 {
        compact(value as f64 / 1_000_000.0, "M")
    } else if value >= 10_000 {
        compact(value as f64 / 1_000.0, "K")
    } else {
        grouped(value)
    }
}

fn compact(value: f64, unit: &str) -> String {
    // Three significant figures at most, no trailing zeros: 412K, 1.2M, 12K.
    let text = if value >= 100.0 {
        format!("{value:.0}")
    } else {
        format!("{value:.1}")
    };
    let text = if text.contains('.') {
        text.trim_end_matches('0').trim_end_matches('.')
    } else {
        text.as_str()
    };
    format!("{text}{unit}")
}

fn grouped(value: i64) -> String {
    let digits = value.abs().to_string();
    let mut out = String::new();
    for (i, c) in digits.chars().enumerate() {
        if i > 0 && (digits.len() - i).is_multiple_of(3) {
            out.push(',');
        }
        out.push(c);
    }
    if value < 0 {
        out.insert(0, '-');
    }
    out
}

/// "$3.12", "$0.0042" under a dollar, "EUR 1.50" for another currency, a dash when nothing was reported.
pub fn cost(value: Option<f64>, currency: Option<&str>) -> String {
    let Some(value) = value else {
        return NOT_REPORTED.into();
    };
    let symbol = match currency {
        None | Some("USD") => "$".to_string(),
        Some(other) => format!("{other} "),
    };
    let places = if value < 1.0 { 4 } else { 2 };
    format!("{symbol}{value:.places$}")
}

/// The line above the table. Today is always there, whatever range is chosen.
pub fn summary_line(today: f64, range: f64) -> String {
    format!(
        "Today {} \u{b7} This range {}",
        cost(Some(today), None),
        cost(Some(range), None)
    )
}

/// One row of the table, as text.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RowText {
    pub model: String,
    /// "148 turns" or "12 requests".
    pub requests: String,
    /// "Total 412K tokens", or "Tokens not reported".
    pub tokens: String,
    /// Empty when no row of the range has a cost.
    pub cost: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Group {
    pub title: String,
    pub rows: Vec<RowText>,
}

impl Usage {
    /// The rows grouped by feature, in the Mac's order. A feature this app does not know comes last under its own name.
    pub fn groups(&self) -> Vec<Group> {
        let mut order: Vec<&str> = FEATURES.iter().map(|(raw, _)| *raw).collect();
        for row in &self.rows {
            if !order.contains(&row.feature.as_str()) {
                order.push(&row.feature);
            }
        }
        order
            .into_iter()
            .filter_map(|feature| {
                let rows: Vec<RowText> = self
                    .rows
                    .iter()
                    .filter(|r| r.feature == feature)
                    .map(|r| RowText {
                        model: r.model.clone(),
                        requests: format!(
                            "{} {}",
                            r.requests,
                            if is_transcription(feature) { "requests" } else { "turns" }
                        ),
                        tokens: r.total_tokens.map_or_else(
                            || "Tokens not reported".to_string(),
                            |t| format!("Total {} tokens", count(Some(t))),
                        ),
                        cost: self
                            .has_cost
                            .then(|| cost(r.cost, r.currency.as_deref())),
                    })
                    .collect();
                (!rows.is_empty()).then(|| Group {
                    title: feature_title(feature),
                    rows,
                })
            })
            .collect()
    }
}

#[derive(Debug, Clone)]
pub struct UsageModel {
    range: Range,
    usage: Option<Usage>,
    message: Option<String>,
}

impl Default for UsageModel {
    fn default() -> Self {
        Self {
            range: Range::Month,
            usage: None,
            message: None,
        }
    }
}

impl UsageModel {
    pub fn new() -> Self {
        Self::default()
    }

    /// A model filled with usage, for previews.
    pub fn with_usage(range: Range, usage: Usage) -> Self {
        Self {
            range,
            usage: Some(usage),
            message: None,
        }
    }

    pub fn range(&self) -> Range {
        self.range
    }

    pub fn usage(&self) -> Option<&Usage> {
        self.usage.as_ref()
    }

    pub fn message(&self) -> Option<&str> {
        self.message.as_deref()
    }

    pub fn set_range(&mut self, range: Range) {
        self.range = range;
    }

    /// Reads the usage of the chosen range. A failure keeps the last numbers and shows the message.
    pub fn load(&mut self, host: &dyn PagesHost) {
        match host.usage(self.range.days()) {
            Ok(usage) => {
                self.usage = Some(usage);
                self.message = None;
            }
            Err(e) => self.message = Some(e),
        }
    }

    /// What the table says while it has no rows.
    pub fn empty_text(&self) -> &'static str {
        if self.usage.is_some() {
            "Nothing recorded in this range yet."
        } else {
            "Loading\u{2026}"
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pages::fake::FakePages;

    fn row(feature: &str, model: &str, requests: i64, tokens: Option<i64>, cost: Option<f64>) -> Row {
        Row { feature: feature.into(), model: model.into(), currency: None, requests, total_tokens: tokens, cost }
    }

    #[test]
    fn numbers_read_as_the_mac_writes_them() {
        assert_eq!(count(None), "\u{2013}");
        assert_eq!(count(Some(148)), "148");
        assert_eq!(count(Some(9_999)), "9,999");
        assert_eq!(count(Some(12_000)), "12K");
        assert_eq!(count(Some(412_000)), "412K");
        assert_eq!(count(Some(1_250_000)), "1.2M");
        assert_eq!(count(Some(210_000)), "210K");
        assert_eq!(count(Some(100_000)), "100K");
        assert_eq!(count(Some(1_000_000)), "1M");
        assert_eq!(count(Some(38_500)), "38.5K");
        assert_eq!(cost(Some(3.12), None), "$3.12");
        assert_eq!(cost(Some(0.0042), Some("USD")), "$0.0042");
        assert_eq!(cost(Some(1.5), Some("EUR")), "EUR 1.50");
        assert_eq!(cost(None, None), "\u{2013}");
        assert_eq!(summary_line(0.5, 12.0), "Today $0.5000 \u{b7} This range $12.00");
    }

    #[test]
    fn rows_group_by_feature_in_the_macs_order_with_its_words() {
        let usage = Usage {
            days: 7,
            rows: vec![
                row("memory", "haiku", 20, Some(30_000), Some(0.2)),
                row("chat", "claude-sonnet", 148, Some(412_000), Some(3.12)),
                row("chat", "gpt-5", 3, None, None),
                row("voiceTranscription", "whisper-1", 12, None, None),
                row("surprise", "x", 1, None, None),
            ],
            today_cost: 0.0,
            range_cost: 3.32,
            has_cost: true,
        };
        let groups = usage.groups();
        let titles: Vec<_> = groups.iter().map(|g| g.title.as_str()).collect();
        assert_eq!(titles, ["Chat", "Voice transcription", "Memory", "surprise"]);
        assert_eq!(groups[0].rows.len(), 2);
        assert_eq!(groups[0].rows[0].requests, "148 turns");
        assert_eq!(groups[0].rows[0].tokens, "Total 412K tokens");
        assert_eq!(groups[0].rows[0].cost.as_deref(), Some("$3.12"));
        assert_eq!(groups[0].rows[1].tokens, "Tokens not reported");
        assert_eq!(groups[0].rows[1].cost.as_deref(), Some("\u{2013}"));
        assert_eq!(groups[1].rows[0].requests, "12 requests");
        let no_cost = Usage { has_cost: false, ..usage };
        assert!(no_cost.groups()[0].rows[0].cost.is_none());
    }

    #[test]
    fn each_range_asks_for_its_days_and_a_failure_keeps_the_numbers() {
        assert_eq!(Range::ALL.map(Range::days), [1, 7, 30, 90]);
        assert_eq!(Range::ALL.map(Range::label), ["Today", "7 days", "30 days", "90 days"]);
        let host = FakePages::new();
        host.usage.borrow_mut().rows.push(row("chat", "m", 1, None, None));
        let mut model = UsageModel::new();
        assert_eq!(model.range(), Range::Month);
        assert_eq!(model.empty_text(), "Loading\u{2026}");
        model.set_range(Range::Week);
        model.load(&host);
        assert_eq!(*host.calls.borrow(), ["usage 7"]);
        assert_eq!(model.usage().unwrap().rows.len(), 1);
        *host.fail.borrow_mut() = Some("usage is not recorded on this Mac".into());
        model.load(&host);
        assert_eq!(model.message(), Some("usage is not recorded on this Mac"));
        assert_eq!(model.usage().unwrap().rows.len(), 1);
    }
}
