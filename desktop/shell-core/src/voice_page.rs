//! Settings, Voice: the voices the speech server offers, the preview of the saved voice and the personal word list. The words and the
//! audio live on the host (`/v1/settings/voices`, `/v1/settings/voice-preview`, `/v1/voice/words`); this model holds what the page
//! draws. No GUI code.

use serde::Deserialize;

use crate::pages::PagesHost;

pub const SPEECH_NOTE: &str = "In voice mode, ironpet reads the whole reply to each message you say, sentence by sentence as it is written, and tells the agent to keep it very brief. The agent narrates its progress in short lines, and each message it writes while it works is read as soon as it is complete. Replies to typed or dictated messages are not read until you press a reply's speaker button, which reads the whole reply with the same voice, speed and speech model. Nothing is read during calls and meeting recordings. Esc, the button or your next message stops it.";
pub const WORDS_NOTE: &str = "Names and terms that voice input should spell your way, such as a product or a teammate. Add how the recording usually gets it wrong, like \"length fuse\" for Langfuse. People, projects, organizations and tools that ironpet already remembers count without being added. The list stays on the host.";
pub const SPEED_STEP: f64 = 0.1;

#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct Voice {
    pub id: String,
    #[serde(default)]
    pub label: String,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct Word {
    pub id: String,
    pub term: String,
    #[serde(default)]
    pub misheard: Vec<String>,
}

/// What a preview answered: whether the server spoke, its words, and the WAV of each sentence to play.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Preview {
    pub ok: bool,
    pub message: String,
    pub wavs: Vec<Vec<u8>>,
}

/// The speed one step up or down, kept to a tenth and inside the Mac's range of 0.5 to 2.
pub fn stepped_speed(current: f64, up: bool) -> f64 {
    let next = current + if up { SPEED_STEP } else { -SPEED_STEP };
    ((next * 10.0).round() / 10.0).clamp(0.5, 2.0)
}

/// "1.5×".
pub fn speed_text(speed: f64) -> String {
    format!("{speed:.1}×")
}

/// "length fuse, lang fuse" as the forms of a term.
pub fn forms(text: &str) -> Vec<String> {
    text.split(',').map(str::trim).filter(|f| !f.is_empty()).map(str::to_string).collect()
}

#[derive(Debug, Clone, Default)]
pub struct VoiceModel {
    pub voices: Vec<Voice>,
    pub words: Vec<Word>,
    pub preview: Option<Preview>,
    pub error: Option<String>,
}

impl VoiceModel {
    /// Reads the word list, and the voices when voice is on (the Mac does not contact the server before).
    pub fn load(&mut self, host: &dyn PagesHost, voice_on: bool) {
        match host.word_list() {
            Ok(words) => {
                self.words = words;
                self.error = None;
            }
            Err(e) => self.error = Some(e),
        }
        if voice_on {
            self.voices = host.voice_voices().unwrap_or_default();
        }
    }

    pub fn run_preview(&mut self, host: &dyn PagesHost) {
        self.preview = Some(match host.voice_preview() {
            Ok(p) => p,
            Err(e) => Preview { ok: false, message: e, wavs: Vec::new() },
        });
    }

    fn take(&mut self, answer: Result<Vec<Word>, String>) -> bool {
        match answer {
            Ok(words) => {
                self.words = words;
                self.error = None;
                true
            }
            Err(e) => {
                self.error = Some(e);
                false
            }
        }
    }

    pub fn add_word(&mut self, host: &dyn PagesHost, term: &str, misheard: &str) -> bool {
        if term.trim().is_empty() {
            return false;
        }
        let answer = host.word_add(term.trim(), &forms(misheard));
        self.take(answer)
    }

    pub fn update_word(&mut self, host: &dyn PagesHost, id: &str, term: &str, misheard: &str) -> bool {
        let answer = host.word_update(id, term.trim(), &forms(misheard));
        self.take(answer)
    }

    pub fn remove_word(&mut self, host: &dyn PagesHost, id: &str) -> bool {
        let answer = host.word_remove(id);
        self.take(answer)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_speed_moves_by_a_tenth_inside_the_range() {
        assert_eq!(stepped_speed(1.0, true), 1.1);
        assert_eq!(stepped_speed(1.1, false), 1.0);
        assert_eq!(stepped_speed(2.0, true), 2.0);
        assert_eq!(stepped_speed(0.5, false), 0.5);
        assert_eq!(speed_text(1.5), "1.5×");
    }

    #[test]
    fn forms_split_on_commas_and_drop_blanks() {
        assert_eq!(forms("length fuse, lang fuse, ,"), vec!["length fuse", "lang fuse"]);
        assert!(forms("  ").is_empty());
    }
}
