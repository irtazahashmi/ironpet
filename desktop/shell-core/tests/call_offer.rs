//! The offer to record (S2) and the choice of audio when one app cannot be recorded (S8).

use ironpet_shell_core::call_offer::{offer_text, CallOffers, OfferHost, OFFER_TIMEOUT_SECS};
use ironpet_shell_core::capture_plan::{decide, Os, Source, System, WINDOWS_PROCESS_LOOPBACK_BUILD};

#[derive(Default)]
struct Fake {
    shown: Vec<String>,
    closed: usize,
    recorded: Vec<String>,
}

impl OfferHost for Fake {
    fn show(&mut self, app_id: &str, _name: &str) {
        self.shown.push(app_id.into());
    }
    fn close(&mut self) {
        self.closed += 1;
    }
    fn start_recording(&mut self, app_id: &str) {
        self.recorded.push(app_id.into());
    }
}

fn start(o: &mut CallOffers, h: &mut Fake, now: f64, id: &str) {
    o.call_started(h, now, true, false, id, id);
}

#[test]
fn a_call_shows_one_offer_and_recording_waits_for_the_click() {
    let (mut o, mut h) = (CallOffers::new(), Fake::default());
    start(&mut o, &mut h, 0.0, "zoom");
    assert_eq!(h.shown, ["zoom"]);
    assert!(h.recorded.is_empty(), "showing the offer records nothing");
    o.accepted(&mut h);
    assert_eq!(h.recorded, ["zoom"]);
    assert_eq!(o.showing(), None);
}

#[test]
fn declining_records_nothing_and_the_same_call_is_not_offered_again() {
    let (mut o, mut h) = (CallOffers::new(), Fake::default());
    start(&mut o, &mut h, 0.0, "zoom");
    o.declined(&mut h, 5.0);
    start(&mut o, &mut h, 6.0, "zoom");
    assert!(h.recorded.is_empty());
    assert_eq!(h.shown, ["zoom"], "the declined call gets no second offer");
    // The next call of that app, after it let go of the microphone, is offered.
    o.call_ended(&mut h, 30.0, "zoom");
    start(&mut o, &mut h, 40.0, "zoom");
    assert_eq!(h.shown, ["zoom", "zoom"]);
    assert!(h.recorded.is_empty());
}

#[test]
fn no_answer_for_sixty_seconds_closes_the_offer_and_records_nothing() {
    let (mut o, mut h) = (CallOffers::new(), Fake::default());
    start(&mut o, &mut h, 100.0, "teams");
    o.tick(&mut h, 100.0 + OFFER_TIMEOUT_SECS - 0.5);
    assert_eq!(o.showing(), Some("teams"), "still open at 59.5 seconds");
    o.tick(&mut h, 100.0 + OFFER_TIMEOUT_SECS);
    assert_eq!(o.showing(), None);
    assert_eq!((h.closed, h.recorded.len()), (1, 0));
    start(&mut o, &mut h, 170.0, "teams");
    assert_eq!(h.shown.len(), 1, "an ignored call is not offered again either");
}

#[test]
fn a_second_call_app_waits_while_an_offer_shows_and_is_offered_after_it() {
    let (mut o, mut h) = (CallOffers::new(), Fake::default());
    start(&mut o, &mut h, 0.0, "zoom");
    start(&mut o, &mut h, 3.0, "teams");
    start(&mut o, &mut h, 4.0, "teams");
    assert_eq!(h.shown, ["zoom"], "one offer at a time, and none doubled");
    o.declined(&mut h, 10.0);
    assert_eq!(h.shown, ["zoom", "teams"]);
    assert_eq!(o.showing(), Some("teams"));
    assert!(h.recorded.is_empty());
}

#[test]
fn a_waiting_call_that_ends_is_never_offered() {
    let (mut o, mut h) = (CallOffers::new(), Fake::default());
    start(&mut o, &mut h, 0.0, "zoom");
    start(&mut o, &mut h, 1.0, "teams");
    o.call_ended(&mut h, 2.0, "teams");
    o.declined(&mut h, 3.0);
    assert_eq!(h.shown, ["zoom"]);
}

#[test]
fn a_call_that_ends_before_the_answer_closes_its_offer() {
    let (mut o, mut h) = (CallOffers::new(), Fake::default());
    start(&mut o, &mut h, 0.0, "zoom");
    o.call_ended(&mut h, 20.0, "zoom");
    assert_eq!((o.showing(), h.closed, h.recorded.len()), (None, 1, 0));
}

#[test]
fn nothing_is_offered_when_meetings_are_off_or_a_recording_is_busy_or_running() {
    let (mut o, mut h) = (CallOffers::new(), Fake::default());
    o.call_started(&mut h, 0.0, false, false, "zoom", "Zoom");
    o.call_started(&mut h, 1.0, true, true, "zoom", "Zoom");
    assert!(h.shown.is_empty());
    start(&mut o, &mut h, 2.0, "zoom");
    o.accepted(&mut h);
    start(&mut o, &mut h, 3.0, "teams");
    assert_eq!(h.shown, ["zoom"], "a recording is running");
    o.recording_stopped();
    start(&mut o, &mut h, 4.0, "teams");
    assert_eq!(h.shown, ["zoom", "teams"]);
}

#[test]
fn the_offer_reads_like_the_macs() {
    assert_eq!(offer_text("Zoom"), "Looks like a call in Zoom. Record it?");
}

// S8

fn linux(pipewire: bool, pulseaudio: bool, app_streams: usize) -> System {
    System { os: Os::Linux, pipewire, pulseaudio, app_streams }
}

#[test]
fn windows_from_build_20348_records_one_app() {
    let system = |build| System { os: Os::Windows { build }, pipewire: false, pulseaudio: false, app_streams: 0 };
    assert!(decide(&system(WINDOWS_PROCESS_LOOPBACK_BUILD), "Zoom").app_ok);
    assert!(decide(&system(22631), "Zoom").app_ok);
    let old = decide(&system(19045), "Zoom");
    assert!(!old.app_ok);
    assert_eq!(old.offers, [Source::AllSystemAudio, Source::Microphone]);
    let line = old.line.unwrap();
    assert!(line.contains("Zoom") && line.contains("20348") && !line.contains('\n'), "{line}");
}

#[test]
fn linux_with_pipewire_and_a_stream_records_one_app() {
    let ok = decide(&linux(true, true, 1), "Zoom");
    assert!((ok.app_ok, ok.line, ok.offers) == (true, None, vec![]));
}

#[test]
fn linux_without_pipewire_says_so_and_offers_what_works() {
    let pulse = decide(&linux(false, true, 0), "Zoom");
    assert!(!pulse.app_ok);
    assert!(pulse.line.unwrap().contains("PipeWire"));
    assert_eq!(pulse.offers, [Source::AllSystemAudio, Source::Microphone]);
    let none = decide(&linux(false, false, 0), "Zoom");
    assert_eq!(none.offers, [Source::Microphone], "no sound server, no system audio");
}

#[test]
fn an_app_with_no_stream_is_named_and_the_choices_stay() {
    let d = decide(&linux(true, false, 0), "Slack");
    assert!(!d.app_ok);
    assert!(d.line.as_deref().unwrap().starts_with("Slack is not playing"));
    assert_eq!(d.offers, [Source::AllSystemAudio, Source::Microphone]);
}

// The detector

use ironpet_shell_core::call_detector::{consent_in_use, CallDetector, CallEvent, DEBOUNCE_SECS};

fn run(d: &mut CallDetector, from: f64, to: f64, step: f64, holding: &[&str]) -> Vec<CallEvent> {
    let mut events = Vec::new();
    let mut t = from;
    while t <= to {
        events.extend(d.tick(t, holding));
        t += step;
    }
    events
}

#[test]
fn an_app_holding_the_microphone_for_ten_seconds_is_a_call() {
    let mut d = CallDetector::new();
    assert!(run(&mut d, 0.0, DEBOUNCE_SECS - 1.0, 3.0, &["zoom"]).is_empty());
    assert_eq!(run(&mut d, DEBOUNCE_SECS, DEBOUNCE_SECS, 3.0, &["zoom"]), [CallEvent::Started("zoom".into())]);
    assert!(run(&mut d, 11.0, 40.0, 3.0, &["zoom"]).is_empty(), "reported once");
    assert!(d.active().contains("zoom"));
}

#[test]
fn a_short_use_of_the_microphone_is_no_call() {
    let mut d = CallDetector::new();
    run(&mut d, 0.0, 6.0, 3.0, &["teams"]);
    assert!(run(&mut d, 9.0, 60.0, 3.0, &[]).is_empty());
    assert!(d.active().is_empty());
}

#[test]
fn a_call_ends_after_ten_seconds_of_letting_go_and_a_blip_does_not_end_it() {
    let mut d = CallDetector::new();
    run(&mut d, 0.0, 12.0, 3.0, &["zoom"]);
    assert!(d.tick(15.0, &[]).is_empty());
    assert!(d.tick(18.0, &["zoom"]).is_empty(), "the app took the microphone again");
    assert!(d.tick(20.0, &[]).is_empty());
    assert_eq!(d.tick(31.0, &[]), [CallEvent::Ended("zoom".into())]);
    assert!(d.active().is_empty());
}

#[test]
fn reset_forgets_calls_without_reporting_an_end() {
    let mut d = CallDetector::new();
    run(&mut d, 0.0, 12.0, 3.0, &["zoom"]);
    d.reset();
    assert!(d.tick(20.0, &[]).is_empty());
    assert!(d.active().is_empty());
}

#[test]
fn a_consent_entry_without_a_stop_time_is_in_use() {
    assert!(consent_in_use(133_000_000_000_000_000, 0));
    assert!(!consent_in_use(133_000_000_000_000_000, 133_000_000_100_000_000));
    assert!(!consent_in_use(0, 0), "an entry that never used the microphone is not in use");
}
