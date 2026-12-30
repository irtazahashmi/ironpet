use std::cell::{Cell, RefCell};
use std::rc::Rc;

use super::*;

struct Screen {
    app: RefCell<Option<FrontApp>>,
    title: RefCell<Option<String>>,
    url: RefCell<Option<String>>,
    root: RefCell<ScreenNode>,
    ages: Cell<InputAges>,
    reads: Cell<usize>,
    locked: Cell<bool>,
    trusted: Cell<bool>,
    reason: RefCell<Option<String>>,
}

type Shared = Rc<Screen>;

struct Source(Shared);

impl ScreenSource for Source {
    fn trusted(&self) -> bool {
        self.0.trusted.get()
    }
    fn unavailable_reason(&self) -> Option<String> {
        self.0.reason.borrow().clone()
    }
    fn locked(&self) -> bool {
        self.0.locked.get()
    }
    fn frontmost(&self) -> Option<FrontApp> {
        self.0.app.borrow().clone()
    }
    fn front_title(&self) -> Option<String> {
        self.0.title.borrow().clone()
    }
    fn input_ages(&self) -> InputAges {
        self.0.ages.get()
    }
    fn read_focused_window(&self, app: &FrontApp) -> Option<WindowRead> {
        self.0.reads.set(self.0.reads.get() + 1);
        Some(WindowRead { app: app.clone(), title: self.0.title.borrow().clone(), url: self.0.url.borrow().clone(), root: self.0.root.borrow().clone() })
    }
}

#[derive(Clone, Default)]
struct FakeHost {
    up: Rc<Cell<bool>>,
    taken: Rc<RefCell<Vec<Capture>>>,
    spans: Rc<RefCell<Vec<ActiveSpan>>>,
    calls: Rc<Cell<usize>>,
}

impl Host for FakeHost {
    fn send(&self, batch: &[Capture], spans: &[ActiveSpan]) -> Result<(), SendError> {
        self.calls.set(self.calls.get() + 1);
        if !self.up.get() {
            return Err(SendError::Unreachable("no answer".into()));
        }
        self.taken.borrow_mut().extend(batch.iter().cloned());
        self.spans.borrow_mut().extend(spans.iter().cloned());
        Ok(())
    }
}

fn screen(bundle: &str, name: &str, title: &str, lines: &[&str]) -> Shared {
    let children = lines.iter().map(|l| ScreenNode::with_value("StaticText", l)).collect();
    Rc::new(Screen {
        app: RefCell::new(Some(FrontApp { bundle_id: bundle.into(), name: name.into() })),
        title: RefCell::new(Some(title.into())),
        url: RefCell::new(None),
        root: RefCell::new(ScreenNode::new("Window").with_children(children)),
        ages: Cell::new(InputAges::default()),
        reads: Cell::new(0),
        locked: Cell::new(false),
        trusted: Cell::new(true),
        reason: RefCell::new(None),
    })
}

fn runner(screen: &Shared, host: &FakeHost) -> Runner<Source, FakeHost> {
    host.up.set(true);
    Runner::new(Source(screen.clone()), host.clone(), Privacy::default())
}

/// Runs `seconds` of one-second passes from `from`.
fn run(runner: &mut Runner<Source, FakeHost>, from: u64, seconds: u64) {
    for t in from..from + seconds {
        runner.tick(t as f64, 1_800_000_000 + t, "2027-01-15T08:00:00Z");
    }
}

fn sent_text(host: &FakeHost) -> String {
    host.taken.borrow().iter().flat_map(|c| c.lines.iter().chain(c.input_lines.iter()).cloned().chain([c.title.clone(), c.app_id.clone()])).collect::<Vec<_>>().join("\n")
}

// S2, S7
#[test]
fn the_app_reads_only_with_the_switch_on_and_a_server_on_another_computer() {
    assert_eq!(decide_on(true, false, false, true, true), Decision::Off, "the switch is off by default");
    assert_eq!(decide_on(true, false, true, true, true), Decision::Capture);
    assert_eq!(decide_on(true, false, true, false, true), Decision::Off, "a system that cannot read windows");
    assert_eq!(decide_on(true, false, true, true, false), Decision::Off, "the server's own Screen capture is off or this device may not send");
    // A server on this Mac captures for itself, and the app reads nothing.
    assert_eq!(decide_on(true, true, true, true, true), Decision::ServerCaptures);
    assert_eq!(decide_on(true, true, false, true, true), Decision::ServerCaptures);
}

// S7
#[test]
fn a_server_on_this_windows_or_linux_computer_is_read_for_when_its_screen_capture_setting_is_on() {
    assert_eq!(decide_on(false, true, false, true, true), Decision::Capture, "the per-pairing switch is not asked");
    assert_eq!(decide_on(false, true, false, true, false), Decision::Off, "the server's Screen capture setting is off");
    assert_eq!(decide_on(false, true, true, false, true), Decision::Off, "a system that cannot read windows");
    // Another computer keeps the rule of the Mac: the switch and the server's setting.
    assert_eq!(decide_on(false, false, false, true, true), Decision::Off);
    assert_eq!(decide_on(false, false, true, true, true), Decision::Capture);
    // The compiled rule is the Mac's on a Mac and the other one elsewhere.
    assert_eq!(decide(true, false, true, true), if cfg!(target_os = "macos") { Decision::ServerCaptures } else { Decision::Capture });
}

#[test]
fn the_switch_is_off_without_a_file_and_after_pairing_with_another_server() {
    let dir = tempfile::tempdir().unwrap();
    let store = switch_store(dir.path());
    let pairing = |id: &str| Pairing {
        base_url: "https://studio.example:1".into(),
        token: "tok-123456".into(),
        device_id: "dev".into(),
        node_id: None,
        host_name: Some("Studio".into()),
        fingerprint: None,
        pairing_id: Some(id.into()),
    };
    assert!(!switch_is_on(&store, &pairing("one")));
    store.set(&pairing_key(&pairing("one")).unwrap(), true).unwrap();
    assert!(switch_is_on(&store, &pairing("one")));
    assert!(!switch_is_on(&store, &pairing("two")), "another pairing finds it off");
}

// S1
#[test]
fn text_on_the_screen_reaches_the_server_once() {
    let s = screen("com.example.notes", "Notes", "Budget", &["Quarterly marmalade budget"]);
    let host = FakeHost::default();
    let mut r = runner(&s, &host);
    run(&mut r, 0, 60);
    let taken = host.taken.borrow();
    assert_eq!(taken.len(), 1, "the idle reads that found the same text send nothing more");
    assert_eq!(taken[0].lines, vec!["Quarterly marmalade budget"]);
    assert_eq!(taken[0].app_id, "com.example.notes");
    assert_eq!(taken[0].to_json()["trigger"], "app_switch", "the first window in front is an app switch");
}

// S2
#[test]
fn nothing_private_reaches_the_outbox() {
    let mut secure = ScreenNode::with_value("TextField", "made-up-password-value");
    secure.subrole = Some("SecureTextField".into());
    let cases: Vec<(&str, &str, &str, Option<&str>, ScreenNode)> = vec![
        ("com.example.bank", "Bank", "Sign in", None, ScreenNode::new("Window").with_children(vec![ScreenNode::with_value("StaticText", "made-up visible"), secure])),
        ("com.example.secret", "Secret", "Notes", None, ScreenNode::new("Window").with_children(vec![ScreenNode::with_value("StaticText", "made-up excluded text")])),
        ("com.1password.1password", "Vault", "Vault", None, ScreenNode::new("Window").with_children(vec![ScreenNode::with_value("StaticText", "made-up vault text")])),
        ("com.google.chrome", "Chrome", "Shopping - Incognito", Some("https://example.com"), ScreenNode::new("Window").with_children(vec![ScreenNode::with_value("StaticText", "made-up private page")])),
        ("com.apple.safari", "Safari", "Vault", Some("https://my.1password.com/vault"), ScreenNode::new("Window").with_children(vec![ScreenNode::with_value("StaticText", "made-up host text")])),
    ];
    for (bundle, name, title, url, root) in cases {
        let s = screen(bundle, name, title, &[]);
        *s.root.borrow_mut() = root;
        *s.url.borrow_mut() = url.map(str::to_string);
        let host = FakeHost::default();
        let mut r = runner(&s, &host);
        r.privacy.set_excluded(&["com.example.secret".to_string()]);
        run(&mut r, 0, 40);
        let text = sent_text(&host) + &r.outbox().entries().map(|c| c.lines.join("\n")).collect::<String>();
        for secret in ["made-up-password-value", "made-up excluded text", "made-up vault text", "made-up private page", "made-up host text"] {
            assert!(!text.contains(secret), "{bundle}: {secret} must never be sent");
        }
        if bundle == "com.example.bank" {
            assert!(text.contains("made-up visible"), "the visible text of a window with a password field is still sent");
        }
    }
}

// S5
#[test]
fn captures_wait_while_the_server_is_away_and_go_when_it_is_back() {
    let s = screen("com.example.notes", "Notes", "Budget", &["first line"]);
    let host = FakeHost::default();
    let mut r = runner(&s, &host);
    host.up.set(false);
    run(&mut r, 0, 20);
    assert_eq!(r.stats().waiting, 1);
    assert!(host.taken.borrow().is_empty());
    assert!(r.stats().last_error.is_some());
    host.up.set(true);
    run(&mut r, 20, 140);
    assert_eq!(host.taken.borrow().len(), 1);
    assert_eq!(r.stats().waiting, 0);
}

#[test]
fn the_outbox_is_bounded_and_counts_what_it_dropped() {
    let mut outbox = Outbox::with_bound(3);
    for n in 0..5 {
        outbox.push(Capture { at: "t".into(), app_id: "a".into(), app_name: "A".into(), title: format!("w{n}"), url: None, trigger: "idle".into(), lines: vec![n.to_string()], input_lines: vec![] });
    }
    assert_eq!(outbox.len(), 3);
    assert_eq!(outbox.dropped(), 2);
    assert_eq!(outbox.entries().map(|c| c.title.as_str()).collect::<Vec<_>>(), vec!["w2", "w3", "w4"], "the oldest went first");
    let stats = Stats { dropped: 2, waiting: 3, ..Stats::default() };
    assert_eq!(stats.summary(0), "3 waiting to be sent, 2 dropped because the server could not be reached.");
}

#[test]
fn the_retry_waits_longer_each_time_up_to_two_minutes() {
    let s = screen("com.example.notes", "Notes", "Budget", &["a line"]);
    let host = FakeHost::default();
    let mut r = runner(&s, &host);
    host.up.set(false);
    run(&mut r, 0, 600);
    assert!(host.calls.get() <= 12, "{} calls in ten minutes", host.calls.get());
    assert!(host.calls.get() >= 5);
}

// S7
#[test]
fn an_idle_screen_is_read_no_faster_than_the_servers_scheduler_and_sends_nothing_new() {
    let s = screen("com.example.notes", "Notes", "Budget", &["same text"]);
    let host = FakeHost::default();
    let mut r = runner(&s, &host);
    run(&mut r, 0, 600);
    // Reads at 10, 30, 70, 150, 310 and 600 would be the server's: 10 s, then the gap doubles up to 300 s.
    assert!(s.reads.get() <= 6, "{} reads in ten minutes", s.reads.get());
    assert_eq!(host.taken.borrow().len(), 1);
}

#[test]
fn battery_makes_the_idle_reads_rarer() {
    let on_ac = screen("com.example.notes", "Notes", "Budget", &["same text"]);
    let on_battery = screen("com.example.notes", "Notes", "Budget", &["same text"]);
    let mut a = runner(&on_ac, &FakeHost::default());
    let mut b = runner(&on_battery, &FakeHost::default());
    b.set_power(true, false);
    run(&mut a, 0, 300);
    run(&mut b, 0, 300);
    assert!(on_battery.reads.get() < on_ac.reads.get());
}

#[test]
fn typing_makes_one_capture_after_the_pause_and_changed_text_is_sent() {
    let s = screen("com.example.notes", "Notes", "Budget", &["draft one"]);
    let host = FakeHost::default();
    let mut r = runner(&s, &host);
    run(&mut r, 0, 3);
    let before = s.reads.get();
    *s.root.borrow_mut() = ScreenNode::new("Window").with_children(vec![ScreenNode::with_value("StaticText", "draft two")]);
    s.ages.set(InputAges { key: Some(0.1), ..InputAges::default() });
    run(&mut r, 3, 9);
    assert_eq!(s.reads.get(), before + 1);
    let taken = host.taken.borrow();
    assert_eq!(taken.last().unwrap().lines, vec!["draft two"]);
    assert_eq!(taken.last().unwrap().trigger, "typing_pause");
}

#[test]
fn a_locked_screen_reads_nothing() {
    let s = screen("com.example.notes", "Notes", "Budget", &["text"]);
    s.locked.set(true);
    let host = FakeHost::default();
    let mut r = runner(&s, &host);
    run(&mut r, 0, 60);
    assert_eq!(s.reads.get(), 0);
}

// S4
#[test]
fn a_window_with_no_readable_text_is_skipped_counted_and_named() {
    let s = screen("com.example.canvas", "Canvas", "Drawing", &[]);
    let host = FakeHost::default();
    let mut r = runner(&s, &host);
    run(&mut r, 0, 15);
    assert!(host.taken.borrow().is_empty(), "no empty capture is sent");
    assert_eq!(r.outbox().len(), 0, "and none is saved");
    let stats = r.stats();
    // The app switch at the start and the idle read at ten seconds each found nothing.
    assert_eq!(stats.unreadable_last_hour(1_800_000_020), 2);
    assert!(stats.summary(1_800_000_020).contains("2 windows skipped in the last hour"));
    assert_eq!(stats.unreadable_apps(1_800_000_020), vec!["Canvas"], "named once");
    assert_eq!(stats.unreadable_text(1_800_000_020).as_deref(), Some("No text could be read from Canvas in the last hour."));
}

// S4
#[test]
fn the_unreadable_list_is_newest_first_deduplicated_and_only_the_last_hour() {
    let at = |app: &str, name: &str, at: u64| Unreadable { app_id: app.into(), name: name.into(), at };
    let stats = Stats {
        unreadable: vec![at("old.exe", "Old", 1_000), at("paint.exe", "Paint", 5_000), at("notepad.exe", "Notepad", 5_100), at("paint.exe", "Paint", 5_200), at("calc.exe", "", 5_300)],
        ..Stats::default()
    };
    assert_eq!(stats.unreadable_apps(6_000), vec!["calc.exe", "Paint", "Notepad"]);
    assert_eq!(stats.unreadable_text(6_000).as_deref(), Some("No text could be read from calc.exe, Paint and Notepad in the last hour."));
    assert_eq!(stats.unreadable_text(1_000_000), None);
}

// S4
#[test]
fn the_unreadable_list_is_bounded() {
    let s = screen("com.example.canvas", "Canvas", "Drawing", &[]);
    let host = FakeHost::default();
    let mut r = runner(&s, &host);
    for n in 0..400 {
        r.stats.unreadable.push(Unreadable { app_id: format!("app{n}"), name: format!("App {n}"), at: 1_800_000_000 });
    }
    run(&mut r, 0, 15);
    assert!(r.stats().unreadable.len() <= 200 && r.stats().unreadable.len() >= 2);
}

// S8
#[test]
fn a_system_that_cannot_read_windows_says_why_and_reads_nothing() {
    let s = screen("com.example.notes", "Notes", "Budget", &["text"]);
    s.trusted.set(false);
    *s.reason.borrow_mut() = Some("This session has no accessibility bus.".into());
    let host = FakeHost::default();
    let mut r = runner(&s, &host);
    run(&mut r, 0, 30);
    assert_eq!(s.reads.get(), 0);
    assert!(host.taken.borrow().is_empty());
    assert_eq!(r.stats().summary(1_800_000_030), "This session has no accessibility bus.");
}

// S2
#[test]
fn a_paused_server_gets_nothing_read_and_no_time_counted() {
    let s = screen("com.example.notes", "Notes", "Budget", &["text"]);
    s.ages.set(InputAges { key: Some(0.1), ..InputAges::default() });
    let host = FakeHost::default();
    let mut r = runner(&s, &host);
    r.set_paused(true);
    run(&mut r, 0, 30);
    assert_eq!(s.reads.get(), 0);
    assert!(host.taken.borrow().is_empty() && host.spans.borrow().is_empty());
}

fn typing_screen(app: &str, name: &str, title: &str, lines: &[&str]) -> Shared {
    let s = screen(app, name, title, lines);
    s.ages.set(InputAges { key: Some(5.0), scroll: None, click: None });
    s
}

/// Types for `seconds`: the key age is smaller than on the pass before, which is a new key press.
fn type_for(runner: &mut Runner<Source, FakeHost>, s: &Shared, from: u64, seconds: u64) {
    for (n, t) in (from..from + seconds).enumerate() {
        s.ages.set(InputAges { key: Some(0.5 / (1.0 + n as f64)), ..InputAges::default() });
        runner.tick(t as f64, 1_800_000_000 + t, "2027-01-15T08:00:00Z");
    }
}

// S6
#[test]
fn active_time_goes_out_with_the_captures_as_one_span_and_the_span_ends_at_the_last_input() {
    let s = typing_screen("msedge.exe", "Edge", "Hotels", &["Hotel Aurora 184 EUR per night"]);
    *s.url.borrow_mut() = Some("https://example.com/hotels".into());
    let host = FakeHost::default();
    let mut r = runner(&s, &host).with_span_ids(Box::new(|| "run-1".to_string()));
    type_for(&mut r, &s, 0, 40);
    // Quiet for longer than the idle limit: the span ended at the last input.
    s.ages.set(InputAges { key: Some(2000.0), ..InputAges::default() });
    run(&mut r, 40, 400);
    let spans = host.spans.borrow();
    let last = spans.last().expect("a span was sent");
    assert_eq!(last.id, "run-1");
    assert_eq!((last.app_id.as_str(), last.title.as_str(), last.url.as_deref()), ("msedge.exe", "Hotels", Some("https://example.com/hotels")));
    assert!(last.end - last.start >= 35.0 && last.end - last.start <= 40.0, "{} s", last.end - last.start);
    assert!(spans.iter().all(|s| s.id == "run-1"), "an open span is rewritten under its id, never repeated under another");
    assert_eq!(host.taken.borrow().len(), 1);
    assert_eq!(r.stats().spans_waiting, 0);
}

// S3, S6
#[test]
fn excluded_apps_and_private_windows_never_open_a_span() {
    let cases = [("keepass.exe", "KeePass", "Database", None), ("msedge.exe", "Edge", "Bank - InPrivate", Some("https://example.com/")), ("chrome.exe", "Chrome", "Docs", Some("https://my.1password.com/v"))];
    for (app, name, title, url) in cases {
        let s = typing_screen(app, name, title, &["made-up text"]);
        *s.url.borrow_mut() = url.map(str::to_string);
        let host = FakeHost::default();
        let mut r = runner(&s, &host);
        type_for(&mut r, &s, 0, 30);
        r.finish(30.0, 1_800_000_030);
        assert!(host.spans.borrow().is_empty(), "{app}: no span");
        assert!(host.taken.borrow().is_empty(), "{app}: no capture");
    }
}

// S6
#[test]
fn a_system_that_does_not_say_when_the_last_key_was_pressed_counts_changed_text_as_activity() {
    let s = screen("org.example.editor", "Editor", "Notes", &["first"]);
    let host = FakeHost::default();
    let mut r = runner(&s, &host);
    run(&mut r, 0, 5);
    *s.root.borrow_mut() = ScreenNode::new("Window").with_children(vec![ScreenNode::with_value("StaticText", "second")]);
    run(&mut r, 5, 40);
    r.finish(45.0, 1_800_000_045);
    assert!(!host.spans.borrow().is_empty(), "the app switch and the changed text show that someone is there");
}

// S5
#[test]
fn captures_and_spans_wait_while_the_server_is_away_and_each_goes_once_when_it_is_back() {
    let s = typing_screen("msedge.exe", "Edge", "Hotels", &["Hotel Aurora 184 EUR per night"]);
    *s.url.borrow_mut() = Some("https://example.com/hotels".into());
    let host = FakeHost::default();
    let mut r = runner(&s, &host).with_span_ids(Box::new(|| "run-1".to_string()));
    host.up.set(false);
    type_for(&mut r, &s, 0, 30);
    r.finish(30.0, 1_800_000_030);
    assert!(host.taken.borrow().is_empty() && host.spans.borrow().is_empty());
    assert_eq!(r.stats().waiting, 1);
    assert_eq!(r.stats().spans_waiting, 1);
    host.up.set(true);
    run(&mut r, 400, 200);
    assert_eq!(host.taken.borrow().len(), 1, "the capture went once");
    assert_eq!(host.spans.borrow().iter().filter(|span| span.id == "run-1").count(), 1, "the closed span went once");
    assert_eq!(r.stats().waiting + r.stats().spans_waiting, 0);
}

// S5
#[test]
fn the_span_outbox_is_bounded_and_keeps_an_open_span() {
    use active::SpanEvent;
    let span = |n: u32, end: f64| ActiveSpan { id: format!("s{n}"), start: 0.0, end, app_id: "a".into(), app_name: "A".into(), title: "t".into(), url: None };
    let mut outbox = SpanOutbox::with_bound(3);
    outbox.record(SpanEvent { span: span(0, 10.0), closed: false });
    for n in 1..5 {
        outbox.record(SpanEvent { span: span(n, 10.0), closed: true });
    }
    assert_eq!(outbox.len(), 3);
    assert_eq!(outbox.dropped(), 2);
    assert!(outbox.batch().iter().any(|s| s.id == "s0"), "the open span is the one being lived and stays");
    // A rewrite of the same id does not add an entry.
    outbox.record(SpanEvent { span: span(0, 20.0), closed: false });
    assert_eq!(outbox.len(), 3);
    let batch = outbox.batch();
    outbox.sent(&batch);
    assert_eq!(outbox.len(), 0, "an open span that was sent waits for its next growth, and closed ones left");
    outbox.record(SpanEvent { span: span(0, 30.0), closed: false });
    assert_eq!(outbox.len(), 1);
}

// S1
#[test]
fn a_made_up_window_with_a_hotel_price_is_posted_with_its_app_title_and_time() {
    let s = screen("msedge.exe", "Microsoft Edge", "Hotels in Lisbon", &["Hotel Aurora 184 EUR per night"]);
    *s.url.borrow_mut() = Some("https://example.com/hotels".into());
    let host = FakeHost::default();
    let mut r = runner(&s, &host);
    run(&mut r, 0, 10);
    let taken = host.taken.borrow();
    assert_eq!(taken.len(), 1);
    let body = server::body(&taken, &[]);
    let capture = &body["captures"][0];
    assert_eq!(capture["lines"], serde_json::json!(["Hotel Aurora 184 EUR per night"]));
    assert_eq!((capture["app_id"].as_str(), capture["app_name"].as_str()), (Some("msedge.exe"), Some("Microsoft Edge")));
    assert_eq!((capture["title"].as_str(), capture["url"].as_str()), (Some("Hotels in Lisbon"), Some("https://example.com/hotels")));
    assert_eq!(capture["at"], "2027-01-15T08:00:00Z");
}
