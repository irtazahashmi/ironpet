//! Settings, Usage: what ironpet itself ran, by feature and model, for a range of days (`GET /v1/usage?range=`). The host does not send
//! a chart or token detail, so the page is a summary line and a table of rows. No GUI code.

use serde::Deserialize;

use crate::inbox::epoch;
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

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct Row {
    pub feature: String,
    pub model: String,
    pub currency: Option<String>,
    #[serde(default)]
    pub requests: i64,
    pub total_tokens: Option<i64>,
    pub cost: Option<f64>,
    /// The turn length of an agent, or the audio length a transcription provider reported.
    #[serde(default)]
    pub seconds: Option<f64>,
    #[serde(default)]
    pub input_tokens: Option<i64>,
    #[serde(default)]
    pub output_tokens: Option<i64>,
    #[serde(default)]
    pub cache_read_tokens: Option<i64>,
    #[serde(default)]
    pub cache_write_tokens: Option<i64>,
}

/// One column of the chart: a day, or an hour of today. Each map goes from a feature to its number in the column.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct Bucket {
    /// ISO time of the start of the day or hour, in UTC.
    pub time: String,
    #[serde(default)]
    pub requests: std::collections::BTreeMap<String, i64>,
    #[serde(default)]
    pub tokens: std::collections::BTreeMap<String, i64>,
    #[serde(default)]
    pub cost: std::collections::BTreeMap<String, f64>,
}

/// What the chart plots.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Metric {
    #[default]
    Requests,
    Tokens,
    Cost,
}

impl Metric {
    pub const ALL: [Metric; 3] = [Self::Requests, Self::Tokens, Self::Cost];

    pub fn label(self) -> &'static str {
        match self {
            Self::Requests => "Requests",
            Self::Tokens => "Tokens",
            Self::Cost => "Cost",
        }
    }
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
    /// The chart's columns, oldest first. Empty from a host that sends no detail.
    #[serde(default)]
    pub buckets: Vec<Bucket>,
    /// The columns are the hours of today.
    #[serde(default)]
    pub hourly: bool,
    /// Requests in the range that reported no cost. The cost chart counts them as 0.
    #[serde(default)]
    pub uncosted_events: i64,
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

/// The raw names of the features in the Mac's order, for the chart's stacks and legend.
pub fn feature_ids() -> impl Iterator<Item = &'static str> {
    FEATURES.iter().map(|(raw, _)| *raw)
}

/// One column of the chart.
#[derive(Debug, Clone, PartialEq)]
pub struct Column {
    /// The label under the column when the axis names it, else empty.
    pub label: String,
    /// The tooltip's title: "Tue 8. Dec", or "Dec 14, 06:00" for an hour.
    pub title: String,
    /// The features with a number in this column, in the Mac's order, as `(feature, value)`.
    pub parts: Vec<(&'static str, f64)>,
    pub total: f64,
}

/// What the chart draws: its columns and the values of the axis on the right, lowest first.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct Chart {
    pub columns: Vec<Column>,
    /// The axis ticks, from 0 up to the top of the plot.
    pub ticks: Vec<f64>,
}

impl Chart {
    /// The top of the plot, which is the last tick.
    pub fn top(&self) -> f64 {
        self.ticks.last().copied().unwrap_or(1.0)
    }
}

/// A step of 1, 2 or 5 times a power of ten that puts about four intervals under `max`.
fn tick_step(max: f64) -> f64 {
    let raw = max / 4.0;
    let power = 10f64.powf(raw.log10().floor());
    [1.0, 2.0, 5.0, 10.0].iter().map(|m| m * power).find(|step| *step >= raw).unwrap_or(10.0 * power)
}

const SHORT_MONTHS: [&str; 12] = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];

/// The chart of `metric`, with the labels in the zone `offset_secs` east of UTC names. The axis names every column of a week or
/// less, every 5th of a month, every 15th of a quarter and every 3rd hour of today.
pub fn chart(usage: &Usage, metric: Metric, offset_secs: i32) -> Chart {
    let stride = if usage.hourly {
        3
    } else {
        match usage.buckets.len() {
            0..=7 => 1,
            8..=30 => 5,
            _ => 15,
        }
    };
    let mut columns = Vec::new();
    for (index, bucket) in usage.buckets.iter().enumerate() {
        let parts: Vec<(&'static str, f64)> = FEATURES
            .iter()
            .filter_map(|(raw, _)| {
                let value = match metric {
                    Metric::Requests => bucket.requests.get(*raw).copied().map(|n| n as f64),
                    Metric::Tokens => bucket.tokens.get(*raw).copied().map(|n| n as f64),
                    Metric::Cost => bucket.cost.get(*raw).copied(),
                }?;
                (value > 0.0).then_some((*raw, value))
            })
            .collect();
        let at = epoch(&bucket.time).unwrap_or(0);
        let key = crate::timeline::day_key(at, offset_secs);
        let month = key.get(5..7).and_then(|m| m.parse::<usize>().ok()).and_then(|m| SHORT_MONTHS.get(m.wrapping_sub(1))).copied().unwrap_or("");
        let day = key.get(8..10).unwrap_or("").trim_start_matches('0');
        let hour = (at + i64::from(offset_secs)).rem_euclid(86_400) / 3600;
        let (label, title) = if usage.hourly {
            (
                if index % stride == 0 { format!("{hour:02}") } else { String::new() },
                format!("{month} {day}, {hour:02}:00"),
            )
        } else {
            let weekday: String = crate::timeline::weekday(&key).chars().take(3).collect();
            (
                if index % stride == 0 { format!("{day}. {month}") } else { String::new() },
                format!("{weekday} {day}. {month}"),
            )
        };
        let total = parts.iter().map(|(_, v)| v).sum();
        columns.push(Column { label, title, parts, total });
    }
    let max = columns.iter().map(|c| c.total).fold(0.0, f64::max);
    let step = tick_step(if max > 0.0 { max } else { 1.0 });
    let top = ((max / step).ceil().max(1.0)) * step;
    let mut ticks = Vec::new();
    let mut value = 0.0;
    while value <= top + step / 2.0 {
        ticks.push(value);
        value += step;
    }
    Chart { columns, ticks }
}

/// An axis label: "$6.00" or "$0" for cost, a plain or compact count otherwise.
pub fn axis_label(metric: Metric, value: f64) -> String {
    match metric {
        Metric::Cost if value == 0.0 => "$0".into(),
        Metric::Cost => cost(Some(value), None),
        _ => count(Some(value as i64)),
    }
}

/// The text of a tooltip row for `value` of `metric`.
pub fn value_label(metric: Metric, value: f64) -> String {
    match metric {
        Metric::Cost => cost(Some(value), None),
        _ => count(Some(value as i64)),
    }
}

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

/// The token counts of one row on a line. A count that was not reported is a dash, and a row with none says so.
pub fn token_line(row: &Row) -> String {
    let parts = [
        ("Input", row.input_tokens),
        ("Output", row.output_tokens),
        ("Cache read", row.cache_read_tokens),
        ("Cache write", row.cache_write_tokens),
    ];
    if parts.iter().any(|(_, n)| n.is_some()) {
        return parts.iter().map(|(name, n)| format!("{name} {}", count(*n))).collect::<Vec<_>>().join("  ");
    }
    row.total_tokens.map_or_else(|| "Tokens not reported".to_string(), |t| format!("Total {} tokens", count(Some(t))))
}

/// A turn length: "5.0 s", "20 s", "4 min 20 s", "1 h 5 min", or a dash.
pub fn time(seconds: Option<f64>) -> String {
    let Some(seconds) = seconds else {
        return NOT_REPORTED.into();
    };
    if seconds < 60.0 {
        return if seconds < 10.0 { format!("{seconds:.1} s") } else { format!("{seconds:.0} s") };
    }
    let minutes = (seconds / 60.0) as i64;
    if minutes < 60 {
        return format!("{minutes} min {} s", seconds as i64 % 60);
    }
    format!("{} h {} min", minutes / 60, minutes % 60)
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
    /// "Input 52K  Output 7,800  Cache read \u{2013}  Cache write \u{2013}", "Total 412K tokens" when only the total is known, or
    /// "Tokens not reported".
    pub tokens: String,
    /// "20 s", "4 min 20 s", or a dash.
    pub time: String,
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
                        tokens: token_line(r),
                        time: time(r.seconds),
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
        Row { feature: feature.into(), model: model.into(), requests, total_tokens: tokens, cost, ..Default::default() }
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
            ..Default::default()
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
    fn a_row_says_its_token_split_and_its_turn_length() {
        let mut r = row("chat", "claude-opus", 13, Some(60_000), Some(22.5));
        assert_eq!(token_line(&r), "Total 60K tokens");
        r.input_tokens = Some(52_000);
        r.output_tokens = Some(7_800);
        assert_eq!(token_line(&r), "Input 52K  Output 7,800  Cache read \u{2013}  Cache write \u{2013}");
        assert_eq!(time(None), "\u{2013}");
        assert_eq!(time(Some(5.0)), "5.0 s");
        assert_eq!(time(Some(20.0)), "20 s");
        assert_eq!(time(Some(260.0)), "4 min 20 s");
        assert_eq!(time(Some(3900.0)), "1 h 5 min");
        let mut usage = Usage { rows: vec![r], has_cost: true, ..Default::default() };
        usage.rows[0].seconds = Some(260.0);
        assert_eq!(usage.groups()[0].rows[0].time, "4 min 20 s");
    }

    #[test]
    fn the_chart_stacks_features_in_the_macs_order_and_rounds_its_axis() {
        let bucket = |time: &str, chat: f64, auto: f64| Bucket {
            time: time.into(),
            cost: [("chat".to_string(), chat), ("automations".to_string(), auto)].into_iter().collect(),
            ..Default::default()
        };
        let usage = Usage {
            buckets: vec![bucket("2026-12-08T00:00:00Z", 0.9, 0.6), bucket("2026-12-09T00:00:00Z", 5.5, 5.0)],
            ..Default::default()
        };
        let chart = chart(&usage, Metric::Cost, 0);
        assert_eq!(chart.columns[0].label, "8. Dec");
        assert_eq!(chart.columns[0].title, "Tue 8. Dec");
        assert_eq!(chart.columns[0].parts, [("chat", 0.9), ("automations", 0.6)]);
        assert_eq!(chart.ticks, [0.0, 5.0, 10.0, 15.0]);
        assert_eq!(axis_label(Metric::Cost, 0.0), "$0");
        assert_eq!(axis_label(Metric::Cost, 15.0), "$15.00");
        assert_eq!(axis_label(Metric::Requests, 5.0), "5");
        // Hours of today are named every third hour.
        let hours = Usage { hourly: true, buckets: (0..4).map(|h| bucket(&format!("2026-12-14T0{h}:00:00Z"), 1.0, 0.0)).collect(), ..Default::default() };
        let labels: Vec<_> = super::chart(&hours, Metric::Cost, 0).columns.into_iter().map(|c| c.label).collect();
        assert_eq!(labels, ["00", "", "", "03"]);
        assert_eq!(super::chart(&Usage::default(), Metric::Requests, 0).ticks, [0.0, 0.5]);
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
