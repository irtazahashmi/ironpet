//! Desktop mode on the desktop app's side: the shortcut turns it on, the microphone then stays open between requests, and every
//! finished sentence becomes a request with no second press. A port of the Mac's `DesktopMode`, `DesktopModeOff` and
//! `DesktopMicWatchdog`. It is a state machine with no microphone and no clock of its own, in the style of `wake_word`: events go in
//! (with the time they happened, in seconds on any steady clock) and actions come out. The app opens the microphone, posts to the
//! server and reads the keyboard.
//!
//! The server owns the mode. It stops a running task when the mode turns off, and turns the mode off itself for a call, a meeting
//! recording, a locked screen and a change in Settings. The app sees that as a view with `mode_on` false.

use crate::turn_detector::level;
use crate::voice_activity::{Cut, Tuning, UtteranceCutter, SAMPLE_RATE};

/// Two Escs within this many seconds turn the mode off. The Mac's `DesktopMode.escWindow`.
pub const ESC_WINDOW: f64 = 1.5;
/// How long without a buffer counts as silence. The Mac's `DesktopMicWatchdog.silence`.
pub const MIC_SILENCE: f64 = 2.1;
/// The pause after a sentence that ends it, until the setting says otherwise: `desktopControl.agentEndPauseSeconds`.
pub const DEFAULT_END_PAUSE: f64 = 1.1;
/// A request shorter than this has no words in it: 0.3 s of 16 kHz samples.
pub const MIN_SAMPLES: usize = 4_800;
/// How long after a line the app read aloud the room still returns it, so nothing is sent for this long. The Mac's `DesktopEchoGuard.tail`.
pub const ECHO_TAIL: f64 = 2.0;
/// The sound kept from just before a task ends, so a request that starts as it ends keeps its first syllable.
pub const PRE_ROLL: f64 = 0.5;

/// Why the app turns the mode off. `tag` is what `POST /v1/desktop-agent/mode` takes as `reason`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OffReason {
    Shortcut,
    EscTwice,
    CloseButton,
    /// The user pressed the Spoken shortcut, so a conversation holds the microphone.
    VoiceShortcut,
    /// A conversation started with the wake phrase.
    VoiceMode,
    MicFailed,
    MicStalled,
    /// This computer started recording a meeting. The server turns the mode off for its own recorder by itself.
    Meeting,
}

impl OffReason {
    pub fn tag(self) -> &'static str {
        match self {
            OffReason::Shortcut => "shortcut",
            OffReason::EscTwice => "esc-twice",
            OffReason::CloseButton => "close-button",
            OffReason::VoiceShortcut => "voice-shortcut",
            OffReason::VoiceMode => "voice-mode",
            OffReason::MicFailed => "mic-failed",
            OffReason::MicStalled => "mic-stalled",
            OffReason::Meeting => "meeting",
        }
    }
}

/// What the app does.
#[derive(Debug, Clone, PartialEq)]
pub enum Action {
    /// Open the microphone.
    OpenMic,
    /// Close the microphone.
    CloseMic,
    /// Close the microphone and open it again, because it stopped delivering sound.
    RestartMic,
    /// `POST /v1/desktop-agent/mode` with `on: true`.
    PostOn,
    /// `POST /v1/desktop-agent/mode` with `on: false` and this reason. The server stops a running task.
    TurnOff(OffReason),
    /// `POST /v1/desktop-agent/start` with this sentence as a WAV.
    Send(Vec<i16>),
    /// `POST /v1/desktop-agent/start` with these words, which the wake phrase heard after "Hey <companion>".
    SendText(String),
    /// `POST /v1/desktop-agent/heard` with this sentence as a WAV: it was said while a task runs, asks or waits paused. The server stops
    /// the task on a stop word, pauses it on a wait word and drops anything else.
    SendHeard(Vec<i16>),
    /// Read the line of this id aloud: fetch `POST /v1/desktop-agent/speech/:id`, play it, then tell the machine with `line_ended`.
    Play(i64),
    /// `POST /v1/desktop-agent/stop` with `by: esc`.
    StopByEsc,
    /// Fade the drawing out.
    ClearInk,
    /// `POST /v1/desktop-agent/resume`.
    Resume,
}

/// What the machine reads from the server's view.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct ModeView {
    pub mode_on: bool,
    /// A task runs, asks or waits paused: sound heard now is not a request.
    pub busy: bool,
    /// A paused request that the shortcut continues.
    pub paused_resumable: bool,
    /// Marks of the `draw` tool show.
    pub ink: bool,
    /// The id of the line the server asks the app to read aloud.
    pub speak: Option<i64>,
}

/// Notices a microphone that is open but delivers no sound. An engine that lost its input after a route change keeps running, so
/// nothing else sees it. One restart is tried, a second silence is a failure. The Mac's `DesktopMicWatchdog`.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct MicWatchdog {
    restarted: bool,
    checked_from: Option<f64>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Verdict {
    Ok,
    Restart,
    Fail,
}

impl MicWatchdog {
    /// `last_sample` is when the last buffer arrived, `None` when none has since the microphone opened. `opened_at` is when it opened.
    pub fn check(&mut self, open: bool, opened_at: Option<f64>, last_sample: Option<f64>, now: f64) -> Verdict {
        if !open {
            self.restarted = false;
            self.checked_from = None;
            return Verdict::Ok;
        }
        if let (Some(last), Some(from)) = (last_sample, self.checked_from) {
            if last > from {
                // Sound came back after the restart.
                self.restarted = false;
                self.checked_from = None;
            }
        }
        let reference = [last_sample, opened_at, self.checked_from].into_iter().flatten().fold(f64::NEG_INFINITY, f64::max);
        if now - reference < MIC_SILENCE {
            return Verdict::Ok;
        }
        if self.restarted {
            return Verdict::Fail;
        }
        self.restarted = true;
        self.checked_from = Some(now);
        Verdict::Restart
    }
}

/// The mode's state. `on` means the app wants the microphone open.
#[derive(Debug, Clone)]
pub struct DesktopMode {
    on: bool,
    /// The server said the mode is on, by a view or by the answer to `PostOn`. A view that says off before that is an older one.
    confirmed: bool,
    /// The mode was on at some point in this run, so a server that says on at the first view is left over from an earlier run.
    seen_on: bool,
    busy: bool,
    last_esc: Option<f64>,
    cutter: UtteranceCutter,
    /// The newest sound heard while a task runs, kept for `PRE_ROLL`.
    pre_roll: Vec<i16>,
    watchdog: MicWatchdog,
    opened_at: Option<f64>,
    last_sample: Option<f64>,
    /// The server takes sentences heard while a task runs (`POST /v1/desktop-agent/heard`).
    heard_supported: bool,
    /// A line is being read aloud, so the microphone hears the app itself.
    playing: bool,
    /// When the last line ended, plus `ECHO_TAIL`.
    quiet_until: Option<f64>,
    /// The id of the newest line the view carried. The first view of a run only records it, because it is a line from before this run.
    last_line: Option<i64>,
    viewed: bool,
}

impl Default for DesktopMode {
    fn default() -> Self {
        Self::new(DEFAULT_END_PAUSE)
    }
}

impl DesktopMode {
    /// `end_pause` is the quiet after a sentence that ends it: `desktopControl.agentEndPauseSeconds`.
    pub fn new(end_pause: f64) -> Self {
        Self {
            on: false,
            confirmed: false,
            seen_on: false,
            busy: false,
            last_esc: None,
            cutter: UtteranceCutter::new(Self::tuning(end_pause)),
            pre_roll: Vec::new(),
            watchdog: MicWatchdog::default(),
            opened_at: None,
            last_sample: None,
            heard_supported: false,
            playing: false,
            quiet_until: None,
            last_line: None,
            viewed: false,
        }
    }

    fn tuning(end_pause: f64) -> Tuning {
        Tuning { hangover: end_pause.clamp(0.3, 5.0), ..Tuning::WAKE_WORD }
    }

    /// The setting changed. It applies to the next sentence.
    pub fn set_end_pause(&mut self, end_pause: f64) {
        self.cutter.activity.tuning = Self::tuning(end_pause);
    }

    /// Whether the server takes sentences heard while a task runs. Without it they are dropped, as before.
    pub fn set_heard_supported(&mut self, supported: bool) {
        self.heard_supported = supported;
    }

    /// A line was read aloud to its end (`played`), or could not be played. The microphone stays closed to sound for `ECHO_TAIL` after
    /// a line that played, because the room returns it.
    pub fn line_ended(&mut self, now: f64, played: bool) {
        self.playing = false;
        self.quiet_until = played.then_some(now + ECHO_TAIL);
    }

    /// The app's own voice is on, or was a moment ago: nothing heard now is the user's.
    fn hears_itself(&self, now: f64) -> bool {
        self.playing || self.quiet_until.is_some_and(|until| now < until)
    }

    /// The microphone is open for the mode.
    pub fn is_on(&self) -> bool {
        self.on
    }

    /// Whether an Esc at `now` would still count as the second one.
    pub fn esc_pending(&self, now: f64) -> bool {
        self.last_esc.is_some_and(|at| now - at <= ESC_WINDOW)
    }

    /// Whether Esc has anything to do now: a task to stop, a drawing to clear, or a second Esc that would turn the mode off. While the
    /// mode only listens it has not, so the key is not watched and the app in front keeps it.
    pub fn esc_wanted(&self, now: f64, view: &ModeView) -> bool {
        self.on && (view.busy || view.ink || self.esc_pending(now))
    }

    fn start(&mut self, now: f64) -> Vec<Action> {
        self.on = true;
        self.busy = false;
        self.seen_on = true;
        self.confirmed = false;
        self.last_esc = None;
        self.cutter.reset();
        self.pre_roll.clear();
        self.watchdog = MicWatchdog::default();
        self.opened_at = Some(now);
        self.last_sample = None;
        vec![Action::OpenMic, Action::PostOn]
    }

    fn stop(&mut self) {
        self.on = false;
        self.confirmed = false;
        self.last_esc = None;
        self.cutter.reset();
        self.pre_roll.clear();
        self.watchdog = MicWatchdog::default();
        self.opened_at = None;
        self.last_sample = None;
        self.playing = false;
        self.quiet_until = None;
    }

    fn off(&mut self, reason: OffReason) -> Vec<Action> {
        if !self.on {
            return vec![];
        }
        self.stop();
        vec![Action::CloseMic, Action::TurnOff(reason)]
    }

    /// The Desktop agent shortcut. Off turns the mode on. On, a paused request that can resume resumes, and any other press turns the
    /// mode off, which stops a running task. `view` is the server's last view.
    pub fn press(&mut self, now: f64, view: &ModeView) -> Vec<Action> {
        if !self.on {
            return self.start(now);
        }
        if view.paused_resumable {
            return vec![Action::Resume];
        }
        self.off(OffReason::Shortcut)
    }

    /// "Hey <companion>" was heard, with the words after it (empty when there were none). Off turns the mode on, as the shortcut does,
    /// because the machine ignores a mode the server turned on. The words become the first request. With the mode on already, they
    /// are sent as a request and nothing else changes.
    pub fn wake(&mut self, now: f64, rest: &str) -> Vec<Action> {
        let mut actions = if self.on { vec![] } else { self.start(now) };
        let words = rest.trim();
        if !words.is_empty() {
            actions.push(Action::SendText(words.to_string()));
        }
        actions
    }

    /// The x on the avatar.
    pub fn close_button(&mut self) -> Vec<Action> {
        self.off(OffReason::CloseButton)
    }

    /// One press of Esc. A task that runs stops, and a second Esc within `ESC_WINDOW` turns the mode off. With nothing running, a drawing
    /// is cleared, and that does not count towards the second Esc.
    pub fn esc(&mut self, now: f64, view: &ModeView) -> Vec<Action> {
        if !self.on {
            return vec![];
        }
        if self.esc_pending(now) {
            return self.off(OffReason::EscTwice);
        }
        if view.busy {
            self.last_esc = Some(now);
            return vec![Action::StopByEsc];
        }
        if view.ink {
            return vec![Action::ClearInk];
        }
        vec![]
    }

    /// The server's view changed.
    pub fn view_changed(&mut self, view: &ModeView) -> Vec<Action> {
        let mut actions = Vec::new();
        if let Some(id) = view.speak {
            // A line the app has not read yet. The first view of a run carries a line from before it, which is not read.
            if self.viewed && self.last_line != Some(id) {
                self.playing = true;
                self.quiet_until = None;
                self.cutter.reset();
                self.pre_roll.clear();
                actions.push(Action::Play(id));
            }
            self.last_line = Some(id);
        }
        self.viewed = true;
        if view.mode_on {
            if self.on {
                self.confirmed = true;
            } else if !self.seen_on {
                // The first view of this run says the mode is on: an earlier run left it, with nobody to listen. It ends quietly.
                self.seen_on = true;
                actions.push(Action::TurnOff(OffReason::Shortcut));
            }
        } else if self.on && self.confirmed {
            // The server turned it off: a call, a meeting, a locked screen, Settings, or it restarted. Nothing to post.
            self.stop();
            actions.push(Action::CloseMic);
        }
        if self.on {
            self.set_busy(view.busy);
        }
        actions
    }

    fn set_busy(&mut self, busy: bool) {
        if self.busy == busy {
            return;
        }
        self.busy = busy;
        if !busy {
            // Sound heard while the task ran was not a request. Listening starts again from the last moments before the end.
            self.cutter.reset();
            let kept = std::mem::take(&mut self.pre_roll);
            for frame in kept.chunks(SAMPLE_RATE as usize / 100) {
                let _ = self.cutter.feed(frame, level(frame));
            }
        }
    }

    /// The server answered `PostOn`.
    pub fn post_on_done(&mut self, ok: bool) -> Vec<Action> {
        if !self.on {
            return vec![];
        }
        if ok {
            self.confirmed = true;
            return vec![];
        }
        // Refused (Desktop control is off, no server): the mode never started.
        self.stop();
        vec![Action::CloseMic]
    }

    /// The microphone is open (again). Sound is expected from now on.
    pub fn mic_opened(&mut self, now: f64) {
        self.opened_at = Some(now);
        self.last_sample = None;
    }

    /// The microphone broke.
    pub fn mic_failed(&mut self) -> Vec<Action> {
        self.off(OffReason::MicFailed)
    }

    /// The connection to the server is gone, so nothing can post and the server's mode ended with it.
    pub fn connection_lost(&mut self) -> Vec<Action> {
        if !self.on {
            return vec![];
        }
        self.stop();
        vec![Action::CloseMic]
    }

    /// The app quits.
    pub fn quit(&mut self) -> Vec<Action> {
        self.off(OffReason::CloseButton)
    }

    /// A spoken conversation started, so it holds the microphone and the two never listen together. `by_user` is the Spoken shortcut,
    /// else the wake phrase or a toggle.
    pub fn conversation_started(&mut self, by_user: bool) -> Vec<Action> {
        self.off(if by_user { OffReason::VoiceShortcut } else { OffReason::VoiceMode })
    }

    /// Sound from the microphone. A sentence that ends while no task runs becomes a request. A sentence that ends while a task runs,
    /// asks or is paused goes to the server as heard (`SendHeard`) when it takes them, and is dropped when it does not. Nothing is sent
    /// while a line the app reads aloud plays, or for `ECHO_TAIL` after it: that sound is the app's own voice.
    pub fn audio(&mut self, samples: &[i16], now: f64) -> Vec<Action> {
        if !self.on {
            return vec![];
        }
        self.last_sample = Some(now);
        if self.hears_itself(now) {
            self.cutter.reset();
            self.pre_roll.clear();
            return vec![];
        }
        if self.busy {
            self.pre_roll.extend_from_slice(samples);
            let keep = (PRE_ROLL * f64::from(SAMPLE_RATE)) as usize;
            if self.pre_roll.len() > keep {
                self.pre_roll.drain(..self.pre_roll.len() - keep);
            }
            if self.heard_supported {
                if let Some(Cut::Finished(sentence)) = self.cutter.feed(samples, level(samples)) {
                    if sentence.len() >= MIN_SAMPLES {
                        return vec![Action::SendHeard(sentence)];
                    }
                }
            }
            return vec![];
        }
        match self.cutter.feed(samples, level(samples)) {
            Some(Cut::Finished(sentence)) if sentence.len() >= MIN_SAMPLES => vec![Action::Send(sentence)],
            _ => vec![],
        }
    }

    /// A look at the microphone, a few times a second.
    pub fn tick(&mut self, now: f64) -> Vec<Action> {
        if !self.on {
            return vec![];
        }
        match self.watchdog.check(true, self.opened_at, self.last_sample, now) {
            Verdict::Ok => vec![],
            Verdict::Restart => vec![Action::RestartMic],
            Verdict::Fail => self.off(OffReason::MicStalled),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn idle() -> ModeView {
        ModeView { mode_on: true, ..Default::default() }
    }

    fn busy() -> ModeView {
        ModeView { mode_on: true, busy: true, ..Default::default() }
    }

    fn on() -> DesktopMode {
        let mut mode = DesktopMode::default();
        assert_eq!(mode.press(0.0, &ModeView::default()), vec![Action::OpenMic, Action::PostOn]);
        mode.post_on_done(true);
        mode.view_changed(&idle());
        mode
    }

    #[test]
    fn the_wake_phrase_turns_the_mode_on_and_sends_the_words_after_it_as_the_first_request() {
        let mut mode = DesktopMode::default();
        assert_eq!(
            mode.wake(0.0, " open my calendar "),
            vec![Action::OpenMic, Action::PostOn, Action::SendText("open my calendar".into())]
        );
        assert!(mode.is_on());
    }

    #[test]
    fn the_wake_phrase_alone_turns_the_mode_on_and_listens() {
        let mut mode = DesktopMode::default();
        assert_eq!(mode.wake(0.0, ""), vec![Action::OpenMic, Action::PostOn]);
    }

    #[test]
    fn the_wake_phrase_with_the_mode_on_sends_only_the_words() {
        let mut mode = on();
        assert_eq!(mode.wake(5.0, "open my calendar"), vec![Action::SendText("open my calendar".into())]);
        assert_eq!(mode.wake(6.0, ""), vec![]);
        assert!(mode.is_on());
    }

    /// One sentence: quiet, 0.6 s of speech, then the end pause and a little more. Each call is one 10 ms frame.
    fn say(mode: &mut DesktopMode, now: &mut f64) -> Vec<Action> {
        let quiet = vec![1i16; 160];
        let loud = vec![12000i16; 160];
        let mut out = Vec::new();
        for (frame, frames) in [(&quiet, 50), (&loud, 60), (&quiet, 200)] {
            for _ in 0..frames {
                *now += 0.01;
                out.extend(mode.audio(frame, *now));
            }
        }
        out
    }

    fn sends(actions: &[Action]) -> usize {
        actions.iter().filter(|a| matches!(a, Action::Send(_))).count()
    }

    fn heards(actions: &[Action]) -> usize {
        actions.iter().filter(|a| matches!(a, Action::SendHeard(_))).count()
    }

    fn plays(actions: &[Action]) -> Vec<i64> {
        actions.iter().filter_map(|a| if let Action::Play(id) = a { Some(*id) } else { None }).collect()
    }

    fn speaking(id: i64, busy: bool) -> ModeView {
        ModeView { mode_on: true, busy, speak: Some(id), ..Default::default() }
    }

    fn talking() -> DesktopMode {
        let mut mode = on();
        mode.set_heard_supported(true);
        mode
    }

    #[test]
    fn the_shortcut_turns_the_mode_on_and_opens_the_microphone() {
        let mut mode = DesktopMode::default();
        assert!(!mode.is_on());
        assert_eq!(mode.press(5.0, &ModeView::default()), vec![Action::OpenMic, Action::PostOn]);
        assert!(mode.is_on());
    }

    #[test]
    fn two_sentences_one_after_the_other_are_two_requests_with_no_second_press() {
        let mut mode = on();
        let mut now = 0.0;
        assert_eq!(sends(&say(&mut mode, &mut now)), 1);
        // The server works on it, then finishes.
        assert!(mode.view_changed(&busy()).is_empty());
        assert!(mode.view_changed(&ModeView { mode_on: true, ..Default::default() }).is_empty());
        assert_eq!(sends(&say(&mut mode, &mut now)), 1);
        assert!(mode.is_on(), "no press turned it off");
    }

    #[test]
    fn a_sentence_heard_while_a_task_runs_is_dropped_by_a_server_that_does_not_take_it() {
        let mut mode = on();
        let mut now = 0.0;
        mode.view_changed(&busy());
        let heard = say(&mut mode, &mut now);
        assert_eq!((sends(&heard), heards(&heard)), (0, 0));
        mode.view_changed(&idle());
        assert_eq!(sends(&say(&mut mode, &mut now)), 1, "the next one runs");
    }

    #[test]
    fn a_sentence_heard_while_a_task_runs_asks_or_waits_paused_is_sent_as_heard() {
        let mut mode = talking();
        let mut now = 0.0;
        mode.view_changed(&busy());
        let heard = say(&mut mode, &mut now);
        assert_eq!((sends(&heard), heards(&heard)), (0, 1), "a heard sentence is not a request");
        mode.view_changed(&idle());
        let request = say(&mut mode, &mut now);
        assert_eq!((sends(&request), heards(&request)), (1, 0), "while the view is idle it is still a request");
        assert!(mode.is_on());
    }

    #[test]
    fn a_heard_sentence_shorter_than_a_third_of_a_second_is_not_sent() {
        let mut mode = talking();
        mode.view_changed(&busy());
        let (mut now, mut sent) = (0.0, 0);
        for (frame, frames) in [(vec![1i16; 160], 50), (vec![12000i16; 160], 14), (vec![1i16; 160], 200)] {
            for _ in 0..frames {
                now += 0.01;
                sent += heards(&mode.audio(&frame, now));
            }
        }
        assert_eq!(sent, 0);
    }

    #[test]
    fn with_the_mode_off_nothing_is_sent_while_a_task_runs() {
        let mut mode = DesktopMode::default();
        mode.set_heard_supported(true);
        let mut now = 0.0;
        mode.view_changed(&busy());
        let heard = say(&mut mode, &mut now);
        assert!(heard.is_empty(), "the microphone belongs to the mode, and the mode is off: {heard:?}");
        assert!(!mode.is_on());
    }

    #[test]
    fn a_new_line_in_the_view_gives_one_play_and_the_same_line_twice_gives_one() {
        let mut mode = talking();
        assert_eq!(plays(&mode.view_changed(&speaking(7, false))), vec![7]);
        assert!(plays(&mode.view_changed(&speaking(7, false))).is_empty(), "the next view still carries the line");
        assert!(plays(&mode.view_changed(&speaking(7, true))).is_empty());
        assert!(plays(&mode.view_changed(&idle())).is_empty(), "the line leaves the view");
        assert_eq!(plays(&mode.view_changed(&speaking(8, false))), vec![8]);
    }

    #[test]
    fn a_line_from_before_this_run_is_not_read() {
        let mut mode = DesktopMode::default();
        assert!(plays(&mode.view_changed(&speaking(3, false))).is_empty());
        assert_eq!(plays(&mode.view_changed(&speaking(4, false))), vec![4]);
    }

    #[test]
    fn a_line_is_read_with_the_mode_off_too() {
        let mut mode = DesktopMode::default();
        mode.view_changed(&ModeView::default());
        let view = ModeView { speak: Some(1), ..Default::default() };
        assert_eq!(plays(&mode.view_changed(&view)), vec![1]);
    }

    #[test]
    fn nothing_is_sent_while_a_line_plays_and_for_two_seconds_after_it() {
        for busy_view in [false, true] {
            let mut mode = talking();
            let mut now = 0.0;
            let view = |id| ModeView { mode_on: true, busy: busy_view, speak: id, ..Default::default() };
            mode.view_changed(&view(None));
            mode.view_changed(&view(Some(1)));
            let during = say(&mut mode, &mut now);
            assert!(during.is_empty(), "the app hears its own voice (busy {busy_view}): {during:?}");
            mode.line_ended(now, true);
            // The sentence that follows starts inside the tail, and what the room still returns is dropped with it.
            let tail = say(&mut mode, &mut now);
            assert!(tail.is_empty(), "the tail of the line (busy {busy_view}): {tail:?}");
            now += ECHO_TAIL;
            let after = say(&mut mode, &mut now);
            assert_eq!(sends(&after) + heards(&after), 1, "the user's own sentence goes after the tail (busy {busy_view})");
        }
    }

    #[test]
    fn a_line_that_could_not_be_played_leaves_no_tail() {
        let mut mode = talking();
        let mut now = 0.0;
        mode.view_changed(&idle());
        mode.view_changed(&speaking(1, false));
        mode.line_ended(now, false);
        assert_eq!(sends(&say(&mut mode, &mut now)), 1);
    }

    #[test]
    fn turning_the_mode_off_forgets_a_line_that_still_plays() {
        let mut mode = talking();
        mode.view_changed(&idle());
        mode.view_changed(&speaking(1, false));
        mode.close_button();
        mode.press(0.0, &ModeView::default());
        mode.post_on_done(true);
        mode.view_changed(&idle());
        let mut now = 0.0;
        assert_eq!(sends(&say(&mut mode, &mut now)), 1, "a new run does not wait for a line of the old one");
    }

    #[test]
    fn a_sentence_shorter_than_a_third_of_a_second_is_ignored() {
        let mut mode = on();
        let mut now = 0.0;
        let quiet = vec![1i16; 160];
        let loud = vec![12000i16; 160];
        let mut sent = 0;
        for (frame, frames) in [(&quiet, 50), (&loud, 14), (&quiet, 200)] {
            for _ in 0..frames {
                now += 0.01;
                sent += sends(&mode.audio(frame, now));
            }
        }
        assert_eq!(sent, 0);
    }

    #[test]
    fn one_esc_while_busy_stops_the_task_and_keeps_listening() {
        let mut mode = on();
        mode.view_changed(&busy());
        assert_eq!(mode.esc(10.0, &busy()), vec![Action::StopByEsc]);
        assert!(mode.is_on());
        assert!(!mode.audio(&[1; 160], 10.1).iter().any(|a| *a == Action::CloseMic), "the microphone stays open");
    }

    #[test]
    fn two_escs_within_the_window_stop_the_task_and_turn_the_mode_off() {
        let mut mode = on();
        mode.view_changed(&busy());
        assert_eq!(mode.esc(10.0, &busy()), vec![Action::StopByEsc]);
        assert_eq!(mode.esc(11.0, &busy()), vec![Action::CloseMic, Action::TurnOff(OffReason::EscTwice)]);
        assert!(!mode.is_on());
    }

    #[test]
    fn two_escs_after_the_window_are_two_stops() {
        let mut mode = on();
        mode.view_changed(&busy());
        assert_eq!(mode.esc(10.0, &busy()), vec![Action::StopByEsc]);
        assert_eq!(mode.esc(11.6, &busy()), vec![Action::StopByEsc]);
        assert!(mode.is_on());
    }

    #[test]
    fn the_second_esc_counts_after_the_task_already_stopped() {
        let mut mode = on();
        mode.view_changed(&busy());
        assert_eq!(mode.esc(10.0, &busy()), vec![Action::StopByEsc]);
        mode.view_changed(&idle());
        assert!(mode.esc_wanted(10.5, &idle()), "the window keeps the key watched");
        assert!(!mode.esc_wanted(11.6, &idle()), "and lets go of it after");
        assert_eq!(mode.esc(11.0, &idle()), vec![Action::CloseMic, Action::TurnOff(OffReason::EscTwice)]);
    }

    #[test]
    fn esc_with_only_ink_clears_it_and_does_not_count_towards_the_second_esc() {
        let mut mode = on();
        let ink = ModeView { mode_on: true, ink: true, ..Default::default() };
        assert_eq!(mode.esc(10.0, &ink), vec![Action::ClearInk]);
        assert!(!mode.esc_pending(10.1));
        mode.view_changed(&busy());
        assert_eq!(mode.esc(10.5, &busy()), vec![Action::StopByEsc], "a stop, not the second Esc");
        assert!(mode.is_on());
    }

    #[test]
    fn esc_is_not_watched_while_the_mode_only_listens() {
        let mut mode = on();
        assert!(!mode.esc_wanted(1.0, &idle()));
        assert!(mode.esc(1.0, &idle()).is_empty());
        assert!(mode.esc_wanted(1.0, &busy()));
        let ink = ModeView { mode_on: true, ink: true, ..Default::default() };
        assert!(mode.esc_wanted(1.0, &ink));
        assert!(!DesktopMode::default().esc_wanted(1.0, &busy()), "with the mode off the mic is not the mode's");
    }

    #[test]
    fn the_shortcut_again_turns_the_mode_off_and_closes_the_microphone() {
        let mut mode = on();
        assert_eq!(mode.press(20.0, &idle()), vec![Action::CloseMic, Action::TurnOff(OffReason::Shortcut)]);
        assert!(!mode.is_on());
        mode.view_changed(&busy());
        let mut mode = on();
        mode.view_changed(&busy());
        assert_eq!(mode.press(20.0, &busy()), vec![Action::CloseMic, Action::TurnOff(OffReason::Shortcut)], "it stops a running task through the server");
    }

    #[test]
    fn a_paused_request_that_can_resume_resumes_before_the_shortcut_turns_the_mode_off() {
        let mut mode = on();
        let paused = ModeView { mode_on: true, busy: true, paused_resumable: true, ..Default::default() };
        assert_eq!(mode.press(20.0, &paused), vec![Action::Resume]);
        assert!(mode.is_on());
        assert_eq!(mode.press(21.0, &busy()), vec![Action::CloseMic, Action::TurnOff(OffReason::Shortcut)]);
    }

    #[test]
    fn the_x_turns_the_mode_off_and_closes_the_microphone() {
        let mut mode = on();
        assert_eq!(mode.close_button(), vec![Action::CloseMic, Action::TurnOff(OffReason::CloseButton)]);
        assert!(mode.close_button().is_empty(), "a second x has nothing to close");
    }

    #[test]
    fn a_view_that_says_off_after_the_server_confirmed_closes_the_microphone_and_sends_nothing() {
        let mut mode = on();
        let actions = mode.view_changed(&ModeView::default());
        assert_eq!(actions, vec![Action::CloseMic]);
        assert!(!mode.is_on());
        assert!(mode.view_changed(&ModeView::default()).is_empty());
    }

    #[test]
    fn an_older_view_that_says_off_before_the_server_answered_does_not_end_the_mode() {
        let mut mode = DesktopMode::default();
        mode.press(0.0, &ModeView::default());
        assert!(mode.view_changed(&ModeView::default()).is_empty());
        assert!(mode.is_on());
        mode.post_on_done(true);
        assert_eq!(mode.view_changed(&ModeView::default()), vec![Action::CloseMic]);
    }

    #[test]
    fn a_refused_on_closes_the_microphone_again() {
        let mut mode = DesktopMode::default();
        mode.press(0.0, &ModeView::default());
        assert_eq!(mode.post_on_done(false), vec![Action::CloseMic]);
        assert!(!mode.is_on());
    }

    #[test]
    fn a_conversation_turns_the_mode_off_with_the_reason_the_way_it_started() {
        let mut mode = on();
        assert_eq!(mode.conversation_started(true), vec![Action::CloseMic, Action::TurnOff(OffReason::VoiceShortcut)]);
        let mut mode = on();
        assert_eq!(mode.conversation_started(false), vec![Action::CloseMic, Action::TurnOff(OffReason::VoiceMode)]);
        assert!(DesktopMode::default().conversation_started(true).is_empty());
    }

    #[test]
    fn a_lost_connection_and_quitting_close_the_microphone() {
        let mut mode = on();
        assert_eq!(mode.connection_lost(), vec![Action::CloseMic]);
        assert!(!mode.is_on());
        let mut mode = on();
        assert_eq!(mode.quit(), vec![Action::CloseMic, Action::TurnOff(OffReason::CloseButton)]);
        let mut mode = on();
        assert_eq!(mode.mic_failed(), vec![Action::CloseMic, Action::TurnOff(OffReason::MicFailed)]);
    }

    #[test]
    fn a_mode_left_on_by_an_earlier_run_is_turned_off_quietly_once() {
        let mut mode = DesktopMode::default();
        assert_eq!(mode.view_changed(&idle()), vec![Action::TurnOff(OffReason::Shortcut)]);
        assert!(mode.view_changed(&idle()).is_empty());
    }

    #[test]
    fn two_seconds_of_silence_restarts_the_microphone_and_a_second_silence_fails() {
        let mut dog = MicWatchdog::default();
        assert_eq!(dog.check(true, Some(0.0), None, 2.0), Verdict::Ok);
        assert_eq!(dog.check(true, Some(0.0), None, 2.1), Verdict::Restart);
        assert_eq!(dog.check(true, Some(2.2), None, 4.0), Verdict::Ok);
        assert_eq!(dog.check(true, Some(2.2), None, 4.4), Verdict::Fail);
    }

    #[test]
    fn a_buffer_after_the_restart_resets_the_watchdog() {
        let mut dog = MicWatchdog::default();
        assert_eq!(dog.check(true, Some(0.0), None, 2.1), Verdict::Restart);
        assert_eq!(dog.check(true, Some(2.1), Some(2.5), 2.6), Verdict::Ok);
        assert_eq!(dog.check(true, Some(2.1), Some(2.5), 4.6), Verdict::Ok);
        assert_eq!(dog.check(true, Some(2.1), Some(2.5), 4.7), Verdict::Restart, "a new silence restarts again, it does not fail");
        assert_eq!(dog.check(false, None, None, 9.0), Verdict::Ok);
    }

    #[test]
    fn a_silent_microphone_restarts_once_then_turns_the_mode_off() {
        let mut mode = on();
        assert!(mode.tick(1.0).is_empty());
        assert_eq!(mode.tick(2.2), vec![Action::RestartMic]);
        mode.mic_opened(2.3);
        assert!(mode.tick(4.0).is_empty());
        assert_eq!(mode.tick(4.5), vec![Action::CloseMic, Action::TurnOff(OffReason::MicStalled)]);
        assert!(!mode.is_on());
    }

    #[test]
    fn sound_keeps_the_watchdog_quiet() {
        let mut mode = on();
        for step in 1..=100 {
            let now = step as f64 * 0.1;
            mode.audio(&[1; 160], now);
            assert!(mode.tick(now).is_empty());
        }
    }

    #[test]
    fn every_reason_has_the_tag_the_server_takes() {
        let tags: Vec<_> = [
            OffReason::Shortcut,
            OffReason::EscTwice,
            OffReason::CloseButton,
            OffReason::VoiceShortcut,
            OffReason::VoiceMode,
            OffReason::MicFailed,
            OffReason::MicStalled,
            OffReason::Meeting,
        ]
        .iter()
        .map(|r| r.tag())
        .collect();
        assert_eq!(tags, ["shortcut", "esc-twice", "close-button", "voice-shortcut", "voice-mode", "mic-failed", "mic-stalled", "meeting"]);
    }
}
