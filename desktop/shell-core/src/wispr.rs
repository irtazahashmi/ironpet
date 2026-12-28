//! The Wispr Flow bridge. Wispr Flow cannot find ironpet's text field, so it records each dictation in its local history under the
//! bundle id of the app it was addressed to. The Mac server reads that history (`GET /v1/wispr`), and while the chat is open the app asks
//! it for new entries and puts each one in the input. The text is inserted, never sent, as on the Mac.

use serde::Deserialize;

/// The bundle id Wispr Flow records for dictations meant for the desktop app (`desktop/release/macos/Info.plist`).
pub const DESKTOP_BUNDLE_ID: &str = "ai.ironpet.desktop";

/// How often the chat window asks, in milliseconds. The Mac's bridge polls every 0.4 s.
pub const POLL_MS: u64 = 400;

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct Answer {
    /// False when the host has no Wispr Flow history to read.
    pub available: bool,
    pub cursor: i64,
    #[serde(default)]
    pub items: Vec<Item>,
}

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct Item {
    pub text: String,
}

/// Where the chat window is in the history. The first answer only sets the starting point, so what was dictated before the window
/// opened is not inserted. Each later answer gives the new texts once.
#[derive(Debug, Default)]
pub struct Bridge {
    cursor: Option<i64>,
    off: bool,
    failures: u32,
}

impl Bridge {
    pub fn new() -> Self {
        Self::default()
    }

    /// The `after` to ask with: nothing for the first question, then the cursor of the last answer. `None` inside means "give the
    /// starting point". `None` outside means stop asking: the host has no history.
    pub fn next_question(&self) -> Option<Option<i64>> {
        if self.off {
            None
        } else {
            Some(self.cursor)
        }
    }

    /// The host did not answer, or refused (a server on another computer does). After three in a row the asking stops until the window
    /// is opened again.
    pub fn failed(&mut self) {
        self.failures += 1;
        self.off |= self.failures >= 3;
    }

    /// Takes an answer and returns the texts to insert, oldest first.
    pub fn answer(&mut self, answer: Answer) -> Vec<String> {
        self.failures = 0;
        if !answer.available {
            self.off = true;
            return vec![];
        }
        let first = self.cursor.is_none();
        self.cursor = Some(self.cursor.map_or(answer.cursor, |c| c.max(answer.cursor)));
        if first {
            return vec![];
        }
        answer.items.into_iter().map(|i| i.text).filter(|t| !t.trim().is_empty()).collect()
    }
}

/// True when `existing` already ends with `text`, because Wispr Flow typed the dictation into the field itself.
pub fn already_typed(existing: &str, text: &str) -> bool {
    existing.trim_end().ends_with(text)
}

/// The input after a dictation is added to it.
pub fn inserted(existing: &str, text: &str) -> String {
    let existing = existing.trim_end();
    if existing.is_empty() {
        text.to_string()
    } else {
        format!("{existing} {text}")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn answer(cursor: i64, texts: &[&str]) -> Answer {
        Answer { available: true, cursor, items: texts.iter().map(|t| Item { text: (*t).into() }).collect() }
    }

    #[test]
    fn the_first_answer_sets_the_starting_point_and_inserts_nothing() {
        let mut bridge = Bridge::new();
        assert_eq!(bridge.next_question(), Some(None));
        assert!(bridge.answer(answer(7, &["said before the chat opened"])).is_empty());
        assert_eq!(bridge.next_question(), Some(Some(7)));
    }

    #[test]
    fn a_dictation_is_given_once() {
        let mut bridge = Bridge::new();
        bridge.answer(answer(7, &[]));
        assert_eq!(bridge.answer(answer(9, &["first", "second"])), ["first", "second"]);
        assert_eq!(bridge.next_question(), Some(Some(9)));
        assert!(bridge.answer(answer(9, &[])).is_empty());
    }

    #[test]
    fn a_host_without_wispr_flow_ends_the_asking() {
        let mut bridge = Bridge::new();
        assert!(bridge.answer(Answer { available: false, cursor: 0, items: vec![] }).is_empty());
        assert_eq!(bridge.next_question(), None);
    }

    #[test]
    fn three_failures_in_a_row_end_the_asking_and_an_answer_resets_the_count() {
        let mut bridge = Bridge::new();
        bridge.failed();
        bridge.failed();
        bridge.answer(answer(1, &[]));
        bridge.failed();
        bridge.failed();
        assert!(bridge.next_question().is_some());
        bridge.failed();
        assert_eq!(bridge.next_question(), None);
    }

    #[test]
    fn text_wispr_typed_itself_is_not_added_twice() {
        assert!(already_typed("note: dictated words ", "dictated words"));
        assert!(!already_typed("note:", "dictated words"));
        assert_eq!(inserted("", "hello"), "hello");
        assert_eq!(inserted("one ", "two"), "one two");
    }

    #[test]
    fn the_answer_decodes() {
        let parsed: Answer = serde_json::from_str(r#"{"available":true,"cursor":4,"items":[{"text":"hi"}]}"#).unwrap();
        assert_eq!(parsed, answer(4, &["hi"]));
    }
}
