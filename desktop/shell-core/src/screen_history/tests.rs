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
}

type Shared = Rc<Screen>;

struct Source(Shared);

impl ScreenSource for Source {
    fn trusted(&self) -> bool {
        true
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
    calls: Rc<Cell<usize>>,
}

impl Host for FakeHost {
    fn send(&self, batch: &[Capture]) -> Result<(), SendError> {
        self.calls.set(self.calls.get() + 1);
        if !self.up.get() {
            return Err(SendError::Unreachable("no answer".into()));
        }
        self.taken.borrow_mut().extend(batch.iter().cloned());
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

// S3, S4
#[test]
fn the_app_reads_only_with_the_switch_on_and_a_server_on_another_computer() {
    assert_eq!(decide(false, false, true, true), Decision::Off, "the switch is off by default");
    assert_eq!(decide(false, true, true, true), Decision::Capture);
    assert_eq!(decide(false, true, false, true), Decision::Off, "a system that cannot read windows");
    assert_eq!(decide(false, true, true, false), Decision::Off, "the server's own Screen capture is off or this device may not send");
    assert_eq!(decide(true, true, true, true), Decision::ServerCaptures, "a server on this computer captures for itself");
    assert_eq!(decide(true, false, true, true), Decision::ServerCaptures);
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

#[test]
fn a_window_with_no_readable_text_is_skipped_and_counted() {
    let s = screen("com.example.canvas", "Canvas", "Drawing", &[]);
    let host = FakeHost::default();
    let mut r = runner(&s, &host);
    run(&mut r, 0, 15);
    assert!(host.taken.borrow().is_empty());
    let stats = r.stats();
    // The app switch at the start and the idle read at ten seconds each found nothing.
    assert_eq!(stats.unreadable_last_hour(1_800_000_020), 2);
    assert!(stats.summary(1_800_000_020).contains("2 windows skipped in the last hour"));
}
