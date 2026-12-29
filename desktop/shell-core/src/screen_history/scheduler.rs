//! When a capture is due: the timings of `CaptureScheduler.swift`, so this computer reads its screen as often as the server reads its own.
//! A signal sets a short settle time, and the capture runs when that time passes with nothing newer. With nothing going on, a capture is
//! taken every 10 s, and the gap doubles after each idle capture that found nothing new, up to 300 s. Battery doubles the gap and its
//! cap, and Low Power Mode quadruples them. Nothing here reads a clock: the caller passes `now` in seconds.

/// What happened on the computer that may be worth a capture. Key events carry no key.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Signal {
    AppSwitch,
    WindowFocus,
    Key,
    Scroll,
    Click,
}

/// Why a capture was taken, as the server stores it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Trigger {
    AppSwitch,
    WindowFocus,
    TypingPause,
    ScrollStop,
    Click,
    Idle,
}

impl Trigger {
    pub fn name(self) -> &'static str {
        match self {
            Trigger::AppSwitch => "app_switch",
            Trigger::WindowFocus => "window_focus",
            Trigger::TypingPause => "typing_pause",
            Trigger::ScrollStop => "scroll_stop",
            Trigger::Click => "click",
            Trigger::Idle => "idle",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Timing {
    pub app_switch: f64,
    pub window_focus: f64,
    pub typing_pause: f64,
    pub scroll_stop: f64,
    pub click: f64,
    pub idle: f64,
    pub max_idle: f64,
    pub min_gap: f64,
}

impl Default for Timing {
    fn default() -> Self {
        Self { app_switch: 0.3, window_focus: 0.3, typing_pause: 0.5, scroll_stop: 0.4, click: 0.2, idle: 10.0, max_idle: 300.0, min_gap: 0.2 }
    }
}

/// The power state's effect on the idle gap: 1 on AC, 2 on battery, 4 in Low Power Mode.
pub fn power_multiplier(on_battery: bool, low_power_mode: bool) -> f64 {
    if low_power_mode {
        4.0
    } else if on_battery {
        2.0
    } else {
        1.0
    }
}

#[derive(Debug, Clone)]
pub struct Scheduler {
    timing: Timing,
    due: Option<(f64, Trigger)>,
    last_capture: Option<f64>,
    anchor: Option<f64>,
    unchanged_idle: u32,
    last_trigger: Option<Trigger>,
    /// Multiplies the idle gap and its cap.
    pub multiplier: f64,
}

impl Scheduler {
    pub fn new(timing: Timing) -> Self {
        Self { timing, due: None, last_capture: None, anchor: None, unchanged_idle: 0, last_trigger: None, multiplier: 1.0 }
    }

    pub fn timing(&self) -> &Timing {
        &self.timing
    }

    /// Seconds between the last capture and the next idle one.
    pub fn idle_gap(&self) -> f64 {
        let scale = self.multiplier.max(1.0);
        (self.timing.idle * scale * 2f64.powi(self.unchanged_idle as i32)).min(self.timing.max_idle * scale)
    }

    /// Records a signal. A key or a scroll replaces a pending capture of the same kind with a later one. Any other signal keeps the
    /// earlier of the two, so a click during typing does not postpone the capture the typing already earned.
    pub fn signal(&mut self, signal: Signal, now: f64) {
        let (delay, trigger) = match signal {
            Signal::AppSwitch => (self.timing.app_switch, Trigger::AppSwitch),
            Signal::WindowFocus => (self.timing.window_focus, Trigger::WindowFocus),
            Signal::Key => (self.timing.typing_pause, Trigger::TypingPause),
            Signal::Scroll => (self.timing.scroll_stop, Trigger::ScrollStop),
            Signal::Click => (self.timing.click, Trigger::Click),
        };
        let candidate = (now + delay, trigger);
        self.anchor.get_or_insert(now);
        self.unchanged_idle = 0;
        match self.due {
            None => self.due = Some(candidate),
            Some((_, pending)) if pending == trigger => self.due = Some(candidate),
            Some((at, _)) if candidate.0 < at => self.due = Some(candidate),
            Some(_) => {}
        }
    }

    /// When the next capture is due, for arming a timer.
    pub fn next_due(&self, now: f64) -> f64 {
        let idle_at = self.last_capture.or(self.anchor).unwrap_or(now) + self.idle_gap();
        let mut at = self.due.map_or(idle_at, |(at, _)| at);
        if let Some(last) = self.last_capture {
            at = at.max(last + self.timing.min_gap);
        }
        at
    }

    /// The trigger of a capture that is due now. Calling it again before the next signal returns `None` until the idle time passes.
    pub fn poll(&mut self, now: f64) -> Option<Trigger> {
        self.anchor.get_or_insert(now);
        if self.last_capture.is_some_and(|last| now < last + self.timing.min_gap) {
            return None;
        }
        if let Some((at, trigger)) = self.due {
            if now >= at {
                self.due = None;
                self.last_capture = Some(now);
                self.last_trigger = Some(trigger);
                return Some(trigger);
            }
        }
        let idle_at = self.last_capture.or(self.anchor).unwrap_or(now) + self.idle_gap();
        if self.due.is_none() && now >= idle_at {
            self.last_capture = Some(now);
            self.last_trigger = Some(Trigger::Idle);
            return Some(Trigger::Idle);
        }
        None
    }

    /// Reports what the capture found. New text sets the idle gap back to its base. An idle capture that found nothing new doubles it.
    pub fn captured(&mut self, changed: bool) {
        if changed {
            self.unchanged_idle = 0;
        } else if self.last_trigger == Some(Trigger::Idle) {
            self.unchanged_idle += 1;
        }
    }

    pub fn reset(&mut self) {
        self.due = None;
        self.last_capture = None;
        self.anchor = None;
        self.unchanged_idle = 0;
        self.last_trigger = None;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fresh() -> Scheduler {
        Scheduler::new(Timing::default())
    }

    #[test]
    fn the_settle_times_are_the_servers() {
        for (signal, trigger, wait) in [
            (Signal::AppSwitch, Trigger::AppSwitch, 0.3),
            (Signal::WindowFocus, Trigger::WindowFocus, 0.3),
            (Signal::Key, Trigger::TypingPause, 0.5),
            (Signal::Scroll, Trigger::ScrollStop, 0.4),
            (Signal::Click, Trigger::Click, 0.2),
        ] {
            let mut s = fresh();
            s.signal(signal, 100.0);
            assert_eq!(s.poll(100.0 + wait - 0.01), None, "{trigger:?} waits {wait} s");
            assert_eq!(s.poll(100.0 + wait + 0.01), Some(trigger));
        }
    }

    #[test]
    fn typing_pushes_the_capture_back_and_a_click_does_not() {
        let mut s = fresh();
        s.signal(Signal::Key, 0.0);
        s.signal(Signal::Key, 0.4);
        assert_eq!(s.poll(0.6), None, "the second key moved the capture to 0.9");
        s.signal(Signal::Click, 0.5);
        assert_eq!(s.poll(0.71), Some(Trigger::Click), "a click is earlier than the typing pause and takes the capture");
    }

    #[test]
    fn an_idle_screen_is_read_every_ten_seconds_then_less_often_up_to_five_minutes() {
        let mut s = fresh();
        assert_eq!(s.poll(0.0), None);
        assert_eq!(s.poll(9.9), None);
        assert_eq!(s.poll(10.0), Some(Trigger::Idle));
        s.captured(false);
        assert_eq!(s.idle_gap(), 20.0);
        assert_eq!(s.poll(29.9), None);
        assert_eq!(s.poll(30.0), Some(Trigger::Idle));
        s.captured(false);
        assert_eq!(s.idle_gap(), 40.0);
        for _ in 0..10 {
            s.captured(false);
            s.last_trigger = Some(Trigger::Idle);
            s.captured(false);
        }
        assert_eq!(s.idle_gap(), 300.0);
    }

    #[test]
    fn new_text_or_a_signal_sets_the_idle_gap_back() {
        let mut s = fresh();
        s.poll(0.0);
        s.poll(10.0);
        s.captured(false);
        assert_eq!(s.idle_gap(), 20.0);
        s.signal(Signal::Click, 11.0);
        assert_eq!(s.idle_gap(), 10.0);
        s.poll(11.3);
        s.captured(true);
        assert_eq!(s.idle_gap(), 10.0);
    }

    #[test]
    fn battery_doubles_the_gap_and_its_cap_and_low_power_mode_quadruples_them() {
        assert_eq!(power_multiplier(false, false), 1.0);
        assert_eq!(power_multiplier(true, false), 2.0);
        assert_eq!(power_multiplier(true, true), 4.0);
        assert_eq!(power_multiplier(false, true), 4.0);
        let mut s = fresh();
        s.multiplier = 2.0;
        assert_eq!(s.idle_gap(), 20.0);
        s.multiplier = 4.0;
        assert_eq!(s.idle_gap(), 40.0);
        s.unchanged_idle = 20;
        assert_eq!(s.idle_gap(), 1200.0, "the cap scales too");
        let mut battery = fresh();
        battery.multiplier = 2.0;
        battery.poll(0.0);
        assert_eq!(battery.poll(19.9), None);
        assert_eq!(battery.poll(20.0), Some(Trigger::Idle));
    }

    #[test]
    fn two_captures_are_never_closer_than_the_minimum_gap() {
        let mut s = fresh();
        s.signal(Signal::Click, 0.0);
        assert_eq!(s.poll(0.2), Some(Trigger::Click));
        s.signal(Signal::AppSwitch, 0.2);
        s.signal(Signal::Click, 0.2);
        assert_eq!(s.poll(0.35), None);
        assert_eq!(s.poll(0.5), Some(Trigger::Click));
    }
}
