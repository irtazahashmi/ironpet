//! Settings, Voice, Speech models: the models that let voice run on the host itself. The host downloads and keeps them
//! (`/v1/settings/speech-models`); this model holds what the page draws and the words it uses. No GUI code.

use serde::Deserialize;

use crate::pages::PagesHost;

pub const MODELS_NOTE: &str = "On the host, voice notes, dictation, spoken messages, meeting transcripts and spoken replies run on models ironpet downloads once. They need no server and no network after the download. Choosing a speech server keeps recordings and reply text going to it, as before.";
pub const NOT_SET_UP: &str = "Not set up. Download the models below.";

#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct ModelRow {
    pub id: String,
    pub title: String,
    #[serde(default)]
    pub model_name: String,
    /// `notDownloaded`, `downloading`, `ready` or `failed`.
    #[serde(default)]
    pub state: String,
    #[serde(default)]
    pub fraction: f64,
    #[serde(default)]
    pub message: Option<String>,
    #[serde(default)]
    pub bytes_on_disk: i64,
    #[serde(default)]
    pub estimated_bytes: i64,
    #[serde(default)]
    pub required: bool,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct Choice {
    pub id: String,
    #[serde(alias = "title", default)]
    pub name: String,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct ModelsState {
    #[serde(default)]
    pub supported: bool,
    #[serde(default)]
    pub message: Option<String>,
    #[serde(default)]
    pub preparing: bool,
    #[serde(default)]
    pub models: Vec<ModelRow>,
    #[serde(default)]
    pub ready: bool,
    #[serde(default)]
    pub downloading: bool,
    #[serde(default)]
    pub total_bytes: i64,
    #[serde(default)]
    pub missing_bytes: i64,
    #[serde(default)]
    pub engines: Vec<Choice>,
    #[serde(default)]
    pub languages: Vec<Choice>,
}

/// "500 MB", as the Mac's byte formatter writes a file size (decimal units).
pub fn size_text(bytes: i64) -> String {
    let b = bytes.max(0) as f64;
    if b >= 1e9 {
        format!("{:.2} GB", b / 1e9)
    } else if b >= 1e6 {
        format!("{:.0} MB", b / 1e6)
    } else if b >= 1e3 {
        format!("{:.0} KB", b / 1e3)
    } else {
        format!("{b:.0} bytes")
    }
}

/// What a row says on its right: the size to download, the progress, the size on disk, or the failure.
pub fn row_status(row: &ModelRow) -> String {
    match row.state.as_str() {
        "downloading" => format!("{}%", (row.fraction * 100.0).floor() as i64),
        "ready" => size_text(row.bytes_on_disk),
        "failed" => row.message.clone().unwrap_or_default(),
        _ => format!("Not downloaded, {}", size_text(row.estimated_bytes)),
    }
}

/// The line that says what voice uses right now.
pub fn in_use_text(on_host: bool, ready: bool, base_url: &str) -> String {
    match (on_host, ready) {
        (false, _) => format!("In use: the speech server at {base_url}"),
        (true, true) => "In use: models on the host".to_string(),
        (true, false) => NOT_SET_UP.to_string(),
    }
}

/// The label of the main download button.
pub fn download_label(state: &ModelsState) -> String {
    let retry = state.models.iter().any(|m| m.required && m.state == "failed");
    let size = size_text(state.missing_bytes);
    if retry { format!("Retry download ({size})") } else { format!("Download ({size})") }
}

#[derive(Debug, Clone, Default)]
pub struct ModelsModel {
    pub state: Option<ModelsState>,
    pub error: Option<String>,
}

impl ModelsModel {
    pub fn load(&mut self, host: &dyn PagesHost) {
        match host.speech_models() {
            Ok(s) => {
                self.state = Some(s);
                self.error = None;
            }
            Err(e) => self.error = Some(e),
        }
    }

    fn take(&mut self, answer: Result<ModelsState, String>) {
        match answer {
            Ok(s) => {
                self.state = Some(s);
                self.error = None;
            }
            Err(e) => self.error = Some(e),
        }
    }

    pub fn download(&mut self, host: &dyn PagesHost, id: Option<&str>) {
        let a = host.speech_models_download(id);
        self.take(a);
    }

    pub fn cancel(&mut self, host: &dyn PagesHost) {
        let a = host.speech_models_cancel();
        self.take(a);
    }

    pub fn remove(&mut self, host: &dyn PagesHost, id: Option<&str>) {
        let a = host.speech_models_remove(id);
        self.take(a);
    }

    pub fn warm_up(&mut self, host: &dyn PagesHost, engine: &str) {
        let a = host.speech_models_warm_up(engine);
        self.take(a);
    }

    pub fn downloading(&self) -> bool {
        self.state.as_ref().is_some_and(|s| s.downloading)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn row(state: &str) -> ModelRow {
        ModelRow { id: "speech".into(), title: "Text to speech".into(), model_name: "Kokoro 82M".into(), state: state.into(), fraction: 0.425, message: Some("No space".into()), bytes_on_disk: 110_000_000, estimated_bytes: 110_000_000, required: true }
    }

    #[test]
    fn a_row_says_what_the_mac_says() {
        assert_eq!(row_status(&row("notDownloaded")), "Not downloaded, 110 MB");
        assert_eq!(row_status(&row("downloading")), "42%");
        assert_eq!(row_status(&row("ready")), "110 MB");
        assert_eq!(row_status(&row("failed")), "No space");
        assert_eq!(size_text(1_500_000_000), "1.50 GB");
    }

    #[test]
    fn the_in_use_line_follows_where_voice_runs() {
        assert_eq!(in_use_text(false, false, "http://x/v1"), "In use: the speech server at http://x/v1");
        assert_eq!(in_use_text(true, false, ""), NOT_SET_UP);
        assert_eq!(in_use_text(true, true, ""), "In use: models on the host");
    }

    #[test]
    fn the_download_button_names_the_size_and_offers_retry_after_a_failure() {
        let mut s = ModelsState { missing_bytes: 610_000_000, models: vec![row("notDownloaded")], ..Default::default() };
        assert_eq!(download_label(&s), "Download (610 MB)");
        s.models = vec![row("failed")];
        assert_eq!(download_label(&s), "Retry download (610 MB)");
    }

    #[test]
    fn the_hosts_answer_decodes() {
        let s: ModelsState = serde_json::from_value(serde_json::json!({"supported": true, "message": null, "models": [{"id": "speech", "title": "T", "state": "ready"}],
            "engines": [{"id": "parakeet-ultra", "name": "Parakeet Ultra"}], "languages": [{"id": "serbian", "title": "Serbian (Latin script)"}]})).unwrap();
        assert_eq!(s.languages[0].name, "Serbian (Latin script)");
        assert_eq!(s.engines[0].id, "parakeet-ultra");
    }
}
