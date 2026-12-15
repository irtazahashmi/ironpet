//! The Transcripts screen: the meetings as the Mac lists them, the page of one meeting, and the numbers behind the audio player. The
//! routes are `GET /v1/meetings/details`, the text, regenerate, ask and delete routes of `/v1/meetings`, the audio and suggestion routes
//! the desktop has, and `meeting-uploads` for Import.

use serde::Deserialize;

use crate::inbox::long_time;

#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct Device {
    #[serde(default)]
    pub name: String,
    /// An SF Symbol name: `iphone`, `laptopcomputer`, `desktopcomputer`.
    #[serde(default)]
    pub symbol: String,
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct Audio {
    /// `none`, `ready`, `waiting` or `removed`.
    #[serde(default)]
    pub state: String,
    pub device: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct Suggestions {
    pub title: Option<String>,
    #[serde(default)]
    pub speakers: std::collections::BTreeMap<String, String>,
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct Meeting {
    pub id: String,
    #[serde(default)]
    pub date: String,
    #[serde(default)]
    pub preview: String,
    pub title: Option<String>,
    pub r#ref: Option<String>,
    #[serde(default)]
    pub room: bool,
    #[serde(default)]
    pub active: bool,
    #[serde(default)]
    pub has_summary: bool,
    #[serde(default)]
    pub has_transcript: bool,
    pub device: Option<Device>,
    /// The host's folder of the meeting, which the app opens when it runs on the same machine.
    #[serde(default)]
    pub folder: String,
    #[serde(default)]
    pub audio: Audio,
    #[serde(default)]
    pub can_ask: bool,
    #[serde(default)]
    pub can_delete: bool,
    pub regenerate_blocked: Option<String>,
    pub summary_blocked: Option<String>,
    pub suggestions: Option<Suggestions>,
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct Regeneration {
    pub id: String,
    #[serde(default)]
    pub label: String,
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct ImportState {
    pub stage: Option<String>,
    pub error: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct Library {
    #[serde(default)]
    pub meetings: Vec<Meeting>,
    pub regeneration: Option<Regeneration>,
    #[serde(default, rename = "import")]
    pub importing: ImportState,
    #[serde(default)]
    pub errors: std::collections::BTreeMap<String, String>,
    #[serde(default)]
    pub import_extensions: Vec<String>,
}

/// What the page's switch shows.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Page {
    Summary,
    Transcript,
}

impl Page {
    pub fn title(self) -> &'static str {
        match self {
            Page::Summary => "Summary",
            Page::Transcript => "Transcript",
        }
    }
}

/// "16. Nov 2026 at 9:30", in the zone `offset_secs` east of UTC names.
pub fn date_label(iso: &str, offset_secs: i32) -> String {
    long_time(iso, offset_secs, false)
}

/// The row's heading and the page's title: the meeting's title when it has one, otherwise the date.
pub fn heading(m: &Meeting, offset_secs: i32) -> String {
    m.title.clone().filter(|t| !t.is_empty()).unwrap_or_else(|| date_label(&m.date, offset_secs))
}

/// The line under the heading: the start of the summary, or why there is none.
pub fn description(m: &Meeting) -> String {
    if !m.preview.is_empty() {
        m.preview.clone()
    } else if m.active {
        "Recording...".into()
    } else {
        "No transcript".into()
    }
}

/// What the search looks at: the title and the date as the row shows them, and the preview.
pub fn filter<'a>(meetings: &'a [Meeting], query: &str, offset_secs: i32) -> Vec<&'a Meeting> {
    let q = query.trim().to_lowercase();
    meetings
        .iter()
        .filter(|m| {
            q.is_empty() || {
                let date = date_label(&m.date, offset_secs);
                let title = m.title.as_ref().map(|t| format!("{t}, {date}")).unwrap_or(date);
                title.to_lowercase().contains(&q) || m.preview.to_lowercase().contains(&q)
            }
        })
        .collect()
}

/// The icon file of a device symbol.
pub fn device_icon(symbol: &str) -> &'static str {
    match symbol {
        "iphone" | "iphone.gen3" | "ipad" => "icons/phone.svg",
        "laptopcomputer" | "macbook" => "icons/laptop.svg",
        _ => "icons/desktop.svg",
    }
}

/// The notice that stands in for the audio player, as the Mac words it. None when there is a player or nothing to say.
pub fn audio_notice(audio: &Audio) -> Option<String> {
    match audio.state.as_str() {
        "waiting" => Some(format!("The audio has not synced yet from {}.", audio.device.as_deref().unwrap_or("the recording device"))),
        "removed" => Some("The recording was removed after the time set in Keep recordings. The transcript and summary stay.".into()),
        _ => None,
    }
}

/// "3:07" for a position in seconds.
pub fn clock(seconds: f64) -> String {
    let s = seconds.max(0.0) as u64;
    format!("{}:{:02}", s / 60, s % 60)
}

/// True when the file name ends in one of the host's import extensions, without regard to case.
pub fn can_import(name: &str, extensions: &[String]) -> bool {
    let lower = name.to_lowercase();
    extensions.iter().any(|e| lower.ends_with(&format!(".{}", e.trim_start_matches('.').to_lowercase())))
}

/// The two files "Ask Ghost" attaches, the ones that exist in the meeting's folder.
pub fn ask_files(m: &Meeting) -> Vec<std::path::PathBuf> {
    let folder = std::path::Path::new(&m.folder);
    ["transcript.md", "summary.md"].iter().map(|n| folder.join(n)).filter(|p| p.is_file()).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn meeting() -> Meeting {
        Meeting {
            id: "2026-11-16-0930".into(),
            date: "2026-11-16T09:30:00Z".into(),
            preview: "Ship the one-window layout on Friday.".into(),
            ..Default::default()
        }
    }

    #[test]
    fn a_meeting_is_headed_by_its_title_or_its_date_and_described_by_its_summary() {
        let mut m = meeting();
        assert_eq!(heading(&m, 0), "16. Nov 2026 at 9:30");
        m.title = Some("Launch planning".into());
        assert_eq!(heading(&m, 0), "Launch planning");
        m.preview.clear();
        assert_eq!(description(&m), "No transcript");
        m.active = true;
        assert_eq!(description(&m), "Recording...");
    }

    #[test]
    fn the_search_reads_the_title_with_its_date_and_the_preview() {
        let mut other = meeting();
        other.id = "b".into();
        other.title = Some("Standup".into());
        other.preview = "Tasks get due dates next.".into();
        let all = vec![meeting(), other];
        assert_eq!(filter(&all, "", 0).len(), 2);
        assert_eq!(filter(&all, "stand", 0).len(), 1);
        assert_eq!(filter(&all, "nov 2026", 0).len(), 2);
        assert_eq!(filter(&all, "layout", 0)[0].id, "2026-11-16-0930");
        assert!(filter(&all, "zzz", 0).is_empty());
    }

    #[test]
    fn the_audio_notice_the_clock_and_the_import_check_read_like_the_macs() {
        let waiting = Audio { state: "waiting".into(), device: Some("iPhone".into()) };
        assert_eq!(audio_notice(&waiting).unwrap(), "The audio has not synced yet from iPhone.");
        assert!(audio_notice(&Audio { state: "removed".into(), device: None }).unwrap().starts_with("The recording was removed"));
        assert_eq!(audio_notice(&Audio { state: "ready".into(), device: None }), None);
        assert_eq!(clock(187.4), "3:07");
        assert_eq!(clock(-1.0), "0:00");
        let ext = vec!["m4a".to_string(), "mp3".to_string(), "wav".to_string()];
        assert!(can_import("Call.M4A", &ext));
        assert!(!can_import("notes.txt", &ext));
        assert_eq!(device_icon("iphone"), "icons/phone.svg");
        assert_eq!(device_icon("laptopcomputer"), "icons/laptop.svg");
    }

    #[test]
    fn the_wire_library_reads_into_meetings_with_device_audio_and_suggestions() {
        let lib: Library = serde_json::from_str(
            r#"{"meetings":[{"id":"m","date":"2026-11-16T09:30:00Z","preview":"p","room":true,"device":{"name":"iPhone","symbol":"iphone"},
                "audio":{"state":"waiting","device":"iPhone"},"can_ask":true,"can_delete":true,"folder":"/x","regenerate_blocked":"No audio",
                "suggestions":{"title":"T","speakers":{"Speaker 1":"Jonas"}}}],
               "regeneration":{"id":"m","label":"Transcribing 2 of 8"},"import":{"stage":"Summarizing"},"errors":{"m":"failed"},"import_extensions":["m4a"]}"#,
        )
        .unwrap();
        assert_eq!(lib.meetings[0].device.as_ref().unwrap().symbol, "iphone");
        assert_eq!(lib.meetings[0].suggestions.as_ref().unwrap().speakers["Speaker 1"], "Jonas");
        assert_eq!(lib.regeneration.unwrap().label, "Transcribing 2 of 8");
        assert_eq!(lib.importing.stage.as_deref(), Some("Summarizing"));
        assert_eq!(lib.errors["m"], "failed");
    }
}
