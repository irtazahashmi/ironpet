//! The spoken conversation of the chat: the shortcut starts it, each utterance goes to the chat as a spoken message, the pet reads the
//! reply and listens again, and Esc or the pill ends it. The rules are the Mac's `SpokenMessageRecorder` and
//! `SpokenMessageController`. This module decides; it opens no microphone, speaks nothing and sends nothing. The chat window calls the
//! method for what happened and runs the steps it returns, so a test drives a whole conversation with a clock it moves by hand.

use std::collections::VecDeque;
use std::time::{Duration, Instant};

use crate::turn_detector::{Turn, TurnDetector};

/// How long a reply stays quiet before the microphone opens again.
pub const LISTEN_AGAIN_AFTER: Duration = Duration::from_millis(800);
/// How often the jobs of the chat are looked at while a spoken message waits for its reply.
pub const JOBS_EVERY: Duration = Duration::from_secs(3);

/// What the chat window does next.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Step {
    /// Open the microphone for the next message.
    Listen,
    /// The message ended: stop the recording so the host transcribes it.
    StopRecording,
    /// Send this text to the chat as a spoken message.
    Send(String),
    /// Read this line aloud (a job's result).
    Say(String),
    /// Read the agent sessions and pass the jobs on to `jobs_seen`.
    CheckJobs,
    /// The conversation is over: stop the microphone and the reading.
    End,
}

/// What the floating pill shows.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Pill {
    Listening,
    Transcribing,
    /// A message was sent. `reading` is true while the pet reads the reply.
    Waiting { reading: bool, heard: Option<String> },
}

impl Pill {
    /// The words on the pill, as the Mac's `SpokenMessageRecorder.State.title` has them. The pet reading its reply is the one state the
    /// Mac shows as waiting for the reply.
    pub fn title(&self) -> &'static str {
        match self {
            Pill::Listening => "Listening\u{2026}",
            Pill::Transcribing => "Got it\u{2026}",
            Pill::Waiting { reading: false, .. } => "Waiting for the reply\u{2026}",
            Pill::Waiting { reading: true, .. } => "Reading\u{2026}",
        }
    }
}

/// Tells when a key goes down, from polls of whether it is held. A key already held when the watch starts does not count.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct KeyEdge {
    was_down: bool,
}

impl KeyEdge {
    pub fn new(down_now: bool) -> Self {
        Self { was_down: down_now }
    }

    /// True once, on the poll that finds the key down after one that found it up.
    pub fn rose(&mut self, down: bool) -> bool {
        let rose = down && !self.was_down;
        self.was_down = down;
        rose
    }
}

#[derive(Debug)]
pub struct SpokenConversation {
    end_pause: f64,
    silence: f64,
    /// Present while the microphone listens for the next message.
    detector: Option<TurnDetector>,
    /// When the last message was sent, while the reply is written and read.
    waiting_since: Option<Instant>,
    jobs_checked: Option<Instant>,
    /// Lines about jobs that wait until nothing is being read aloud.
    to_say: VecDeque<String>,
    heard: Option<String>,
}

impl SpokenConversation {
    pub fn new(end_pause: f64, silence: f64) -> Self {
        Self { end_pause, silence, detector: None, waiting_since: None, jobs_checked: None, to_say: VecDeque::new(), heard: None }
    }

    /// The conversation begins. With `first` (the words after "Hey <pet name>" in the same breath) that text is the first message;
    /// without it the microphone opens for one.
    pub fn start(&mut self, first: Option<&str>, now: Instant) -> Vec<Step> {
        match first.map(str::trim).filter(|t| !t.is_empty()) {
            Some(text) => self.heard(text, now),
            None => self.listen(),
        }
    }

    /// True while the microphone listens for a message.
    pub fn listening(&self) -> bool {
        self.detector.is_some()
    }

    /// True while a message waits for its reply.
    pub fn waiting(&self) -> bool {
        self.waiting_since.is_some()
    }

    pub fn last_heard(&self) -> Option<&str> {
        self.heard.as_deref()
    }

    pub fn pill(&self, reading: bool) -> Pill {
        if self.detector.is_some() {
            Pill::Listening
        } else if self.waiting_since.is_some() {
            Pill::Waiting { reading, heard: self.heard.clone() }
        } else {
            Pill::Transcribing
        }
    }

    fn listen(&mut self) -> Vec<Step> {
        self.detector = Some(TurnDetector::new(self.end_pause, self.silence));
        self.waiting_since = None;
        vec![Step::Listen]
    }

    /// The microphone's samples: their loudness and length in seconds. The end of a message stops the recording; a turn with nothing
    /// said for the silence limit ends the conversation.
    pub fn samples(&mut self, level: f32, seconds: f64) -> Vec<Step> {
        let Some(detector) = self.detector.as_mut() else { return vec![] };
        match detector.feed(level, seconds) {
            Some(Turn::EndMessage) => {
                self.detector = None;
                vec![Step::StopRecording]
            }
            Some(Turn::GiveUp) => self.end(),
            None => vec![],
        }
    }

    /// The host transcribed the message. Text goes to the chat and the reply is awaited. A transcript with no words sends nothing, and
    /// the microphone opens again once things are quiet.
    pub fn heard(&mut self, text: &str, now: Instant) -> Vec<Step> {
        let text = text.trim();
        self.detector = None;
        self.waiting_since = Some(now);
        if text.is_empty() {
            return vec![];
        }
        self.heard = Some(text.to_string());
        vec![Step::Send(text.to_string())]
    }

    /// The jobs the chat started, as lines to say. Call it with the lines `JobUpdates::changed` made.
    pub fn jobs_seen(&mut self, lines: Vec<String>) {
        self.to_say.extend(lines);
    }

    /// Called on every tick of the window. `chat_running` is true while the agent writes, `reading` while the pet speaks, `dictating`
    /// while a recording is made or transcribed. `watch_jobs` is the setting that says job updates are spoken.
    pub fn tick(&mut self, now: Instant, chat_running: bool, reading: bool, dictating: bool, watch_jobs: bool) -> Vec<Step> {
        let mut steps = Vec::new();
        if watch_jobs && self.jobs_checked.is_none_or(|at| now.duration_since(at) > JOBS_EVERY) {
            self.jobs_checked = Some(now);
            steps.push(Step::CheckJobs);
        }
        // A job's line never cuts a reply off: it waits until nothing is read or written.
        if !reading && !chat_running {
            if let Some(line) = self.to_say.pop_front() {
                steps.push(Step::Say(line));
                return steps;
            }
        }
        if let Some(since) = self.waiting_since {
            if !(chat_running || reading || dictating) && now.duration_since(since) > LISTEN_AGAIN_AFTER {
                steps.extend(self.listen());
            }
        }
        steps
    }

    /// Esc, the pill's button, the shortcut again, or a failure ends it.
    pub fn end(&mut self) -> Vec<Step> {
        *self = Self::new(self.end_pause, self.silence);
        vec![Step::End]
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_key_edge_fires_once_per_press_and_not_for_a_key_held_from_the_start() {
        let mut held_at_start = KeyEdge::new(true);
        assert!(!held_at_start.rose(true), "held before the watch began");
        assert!(!held_at_start.rose(false));
        assert!(held_at_start.rose(true), "a new press counts");
        assert!(!held_at_start.rose(true), "still held");
        let mut fresh = KeyEdge::new(false);
        assert!(!fresh.rose(false));
        assert!(fresh.rose(true));
        assert!(!fresh.rose(true));
    }

    /// A fake voice link: records what the window was told to do.
    struct Rig {
        talk: SpokenConversation,
        now: Instant,
        sent: Vec<String>,
        said: Vec<String>,
        mic_open: bool,
        ended: bool,
    }

    impl Rig {
        fn new() -> Self {
            Self { talk: SpokenConversation::new(0.5, 5.0), now: Instant::now(), sent: vec![], said: vec![], mic_open: false, ended: false }
        }

        fn run(&mut self, steps: Vec<Step>) {
            for step in steps {
                match step {
                    Step::Listen => self.mic_open = true,
                    Step::StopRecording => self.mic_open = false,
                    Step::Send(text) => self.sent.push(text),
                    Step::Say(line) => self.said.push(line),
                    Step::CheckJobs => {}
                    Step::End => {
                        self.mic_open = false;
                        self.ended = true;
                    }
                }
            }
        }

        fn advance(&mut self, ms: u64) {
            self.now += Duration::from_millis(ms);
        }

        fn speak_until_the_message_ends(&mut self) {
            for _ in 0..10 {
                let steps = self.talk.samples(0.8, 0.1);
                self.run(steps);
            }
            for _ in 0..10 {
                let steps = self.talk.samples(0.0, 0.1);
                self.run(steps);
            }
        }
    }

    #[test]
    fn the_pill_says_what_the_mac_says() {
        assert_eq!(Pill::Listening.title(), "Listening\u{2026}");
        assert_eq!(Pill::Transcribing.title(), "Got it\u{2026}");
        assert_eq!(Pill::Waiting { reading: false, heard: None }.title(), "Waiting for the reply\u{2026}");
        assert_eq!(Pill::Waiting { reading: true, heard: None }.title(), "Reading\u{2026}");
    }

    #[test]
    fn the_first_press_opens_the_microphone() {
        let mut rig = Rig::new();
        let steps = rig.talk.start(None, rig.now);
        rig.run(steps);
        assert!(rig.mic_open);
        assert_eq!(rig.talk.pill(false), Pill::Listening);
    }

    #[test]
    fn words_after_the_wake_phrase_are_the_first_message() {
        let mut rig = Rig::new();
        let steps = rig.talk.start(Some("  what is on today "), rig.now);
        rig.run(steps);
        assert_eq!(rig.sent, ["what is on today"]);
        assert!(!rig.mic_open);
        assert!(rig.talk.waiting());
    }

    #[test]
    fn an_utterance_is_sent_once_and_the_pet_listens_again_after_the_reply() {
        let mut rig = Rig::new();
        let steps = rig.talk.start(None, rig.now);
        rig.run(steps);
        rig.speak_until_the_message_ends();
        assert!(!rig.mic_open, "the pause ended the message and the recording stopped");
        let steps = rig.talk.heard("open my tasks", rig.now);
        rig.run(steps);
        assert_eq!(rig.sent, ["open my tasks"]);
        assert_eq!(rig.talk.pill(false), Pill::Waiting { reading: false, heard: Some("open my tasks".into()) });
        // The agent writes, then the pet reads: the microphone stays closed.
        rig.advance(2_000);
        let steps = rig.talk.tick(rig.now, true, false, false, false);
        assert!(steps.is_empty());
        let steps = rig.talk.tick(rig.now, false, true, false, false);
        assert!(steps.is_empty());
        // Quiet for longer than the delay: listening resumes, and nothing is sent twice.
        rig.advance(900);
        let steps = rig.talk.tick(rig.now, false, false, false, false);
        rig.run(steps);
        assert!(rig.mic_open);
        assert_eq!(rig.sent.len(), 1);
    }

    #[test]
    fn the_microphone_does_not_open_before_the_pause_after_the_reply() {
        let mut rig = Rig::new();
        let steps = rig.talk.heard("hello", rig.now);
        rig.run(steps);
        rig.advance(300);
        assert!(rig.talk.tick(rig.now, false, false, false, false).is_empty());
    }

    #[test]
    fn a_transcript_with_no_words_sends_nothing_and_listens_again() {
        let mut rig = Rig::new();
        let steps = rig.talk.heard("   ", rig.now);
        rig.run(steps);
        assert!(rig.sent.is_empty());
        rig.advance(900);
        let steps = rig.talk.tick(rig.now, false, false, false, false);
        rig.run(steps);
        assert!(rig.mic_open);
    }

    #[test]
    fn esc_ends_the_conversation_and_nothing_more_happens() {
        let mut rig = Rig::new();
        let steps = rig.talk.start(None, rig.now);
        rig.run(steps);
        let steps = rig.talk.end();
        rig.run(steps);
        assert!(rig.ended);
        assert!(!rig.mic_open);
        rig.advance(10_000);
        assert!(rig.talk.tick(rig.now, false, false, false, false).is_empty());
        assert!(!rig.talk.waiting() && !rig.talk.listening());
    }

    #[test]
    fn silence_for_the_limit_ends_the_conversation() {
        let mut rig = Rig::new();
        let steps = rig.talk.start(None, rig.now);
        rig.run(steps);
        for _ in 0..60 {
            let steps = rig.talk.samples(0.0, 0.1);
            rig.run(steps);
        }
        assert!(rig.ended);
    }

    #[test]
    fn a_job_line_waits_until_nothing_is_read_or_written_and_is_said_once() {
        let mut rig = Rig::new();
        let steps = rig.talk.heard("start the report", rig.now);
        rig.run(steps);
        rig.talk.jobs_seen(vec!["The report is done.".into()]);
        rig.advance(100);
        let steps = rig.talk.tick(rig.now, true, false, false, true);
        assert_eq!(steps, [Step::CheckJobs], "the reply is still being written");
        rig.advance(100);
        let steps = rig.talk.tick(rig.now, false, true, false, true);
        assert!(steps.is_empty(), "the reply is being read");
        rig.advance(100);
        let steps = rig.talk.tick(rig.now, false, false, false, true);
        assert_eq!(steps, [Step::Say("The report is done.".into())]);
        rig.advance(100);
        assert!(rig.talk.tick(rig.now, false, false, false, true).iter().all(|s| !matches!(s, Step::Say(_))));
    }

    #[test]
    fn jobs_are_looked_at_every_three_seconds_and_only_when_the_setting_is_on() {
        let mut rig = Rig::new();
        let steps = rig.talk.start(None, rig.now);
        rig.run(steps);
        assert_eq!(rig.talk.tick(rig.now, false, false, false, true), [Step::CheckJobs]);
        rig.advance(1_000);
        assert!(rig.talk.tick(rig.now, false, false, false, true).is_empty());
        rig.advance(2_500);
        assert_eq!(rig.talk.tick(rig.now, false, false, false, true), [Step::CheckJobs]);
        rig.advance(10_000);
        assert!(rig.talk.tick(rig.now, false, false, false, false).is_empty());
    }
}
