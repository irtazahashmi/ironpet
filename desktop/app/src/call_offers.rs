//! The offer to record a call on Windows and Linux. While Meetings and "Offer to record calls" are on, `call_watch` tells this module
//! which call app took the microphone. `call_offer::CallOffers` decides when to ask, and this module shows the card beside the pet (a
//! system notification when the pet window is hidden) and starts the recording when the person presses Record. Nothing records before
//! that press, and nothing runs while the switches are off: the watcher thread exists only while they are on.
//!
//! When the app's own audio cannot be recorded (S8), or the one-time notice was not confirmed yet, pressing Record shows a second card
//! instead. The recording starts only after the person chose.

use std::cell::RefCell;
use std::rc::Rc;
use std::sync::mpsc::{channel, Receiver, Sender};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use gpui::{App, Entity};
use ironpet_shell_core::call_apps::app_by_id;
use ironpet_shell_core::call_offer::{offer_text, CallOffers, OfferHost};
use ironpet_shell_core::capture_plan::Source;
use ironpet_shell_core::device_tools::notify::Notify;
use ironpet_shell_core::meeting_recorder::{press_start, route, switch_store, Press as StartPress, RouteInputs};

use crate::call_offer_view::{self as view, Card, Press, Slot};
use crate::call_watch::Watch;
use crate::meeting_client::{self, Start, StartError};
use crate::state::AppState;
use crate::windows::Windows;

/// How often the switches in Settings, Meetings are read from the server. The watcher itself waits for the system.
const SETTINGS_EVERY: Duration = Duration::from_secs(15);

#[derive(Default, Clone)]
struct Config {
    enabled: bool,
    ignored: Vec<String>,
}

enum Action {
    Show(String, String),
    Close,
    Start(String),
}

#[derive(Default)]
struct Queue(Vec<Action>);

impl OfferHost for Queue {
    fn show(&mut self, app_id: &str, app_name: &str) {
        self.0.push(Action::Show(app_id.into(), app_name.into()));
    }
    fn close(&mut self) {
        self.0.push(Action::Close);
    }
    fn start_recording(&mut self, app_id: &str) {
        self.0.push(Action::Start(app_id.into()));
    }
}

/// What a start attempt led to.
enum Outcome {
    Started,
    NeedsConsent,
    Choose { line: String, offers: Vec<Source> },
    Failed(String),
}

struct Ctl {
    offers: CallOffers,
    watch: Option<Watch>,
    events: Receiver<(&'static str, bool)>,
    tx: Sender<(&'static str, bool)>,
    config: Arc<Mutex<Config>>,
    read_at: Option<Instant>,
    slot: Slot,
    began: Instant,
    /// The app the open card is about.
    current: Option<String>,
    presses: Rc<RefCell<Vec<Press>>>,
    was_recording: bool,
}

/// Starts the loop. One call from `main`, on Windows and Linux.
pub fn start(cx: &mut App, state: &Entity<AppState>, windows: Rc<RefCell<Windows>>, notifier: Arc<dyn Notify>) {
    let (tx, events) = channel();
    let ctl = Rc::new(RefCell::new(Ctl {
        offers: CallOffers::new(),
        watch: None,
        events,
        tx,
        config: Arc::new(Mutex::new(Config::default())),
        read_at: None,
        slot: Rc::new(RefCell::new(None)),
        began: Instant::now(),
        current: None,
        presses: Rc::new(RefCell::new(Vec::new())),
        was_recording: false,
    }));
    let state = state.clone();
    cx.spawn(async move |cx| loop {
        let setup = cx.update(|cx| state.read(cx).setup.clone());
        let mut quick = false;
        if let Some(setup) = setup {
            // 1. The switches, read from the server now and then.
            let due = ctl.borrow().read_at.is_none_or(|at| at.elapsed() >= SETTINGS_EVERY);
            if due {
                ctl.borrow_mut().read_at = Some(Instant::now());
                let client = setup.client.clone();
                let read = cx.background_executor().spawn(async move { client.settings().ok() }).await;
                if let Some(json) = read {
                    let meetings = json.get("meetings");
                    let flag = |name: &str| meetings.and_then(|m| m.get(name)).and_then(|v| v.as_bool()).unwrap_or(false);
                    let ignored = meetings
                        .and_then(|m| m.get("ignoredMicApps"))
                        .and_then(|v| v.as_array())
                        .map(|list| list.iter().filter_map(|v| v.as_str().map(str::to_string)).collect())
                        .unwrap_or_default();
                    // A server on another computer takes recordings from this one only when the #1357 switch is on. Without it Record would refuse.
                    let allowed = setup.same_computer()
                        || ironpet_shell_core::device_tools::service::global()
                            .pairing_key()
                            .zip(ironpet_shell_core::pairing::PairingStore::default_path().and_then(|path| path.parent().map(|p| p.to_path_buf())))
                            .is_some_and(|(key, dir)| switch_store(&dir).is_on(&key));
                    let on = flag("enabled") && flag("offerToRecordCalls") && allowed;
                    let config = ctl.borrow().config.clone();
                    *config.lock().unwrap() = Config { enabled: on, ignored };
                }
            }
            let enabled = ctl.borrow().config.lock().unwrap().enabled;
            {
                let mut c = ctl.borrow_mut();
                if enabled && c.watch.is_none() {
                    let tx = c.tx.clone();
                    let config = c.config.clone();
                    c.watch = Some(Watch::start(
                        Arc::new(move || config.lock().unwrap().ignored.clone()),
                        move |app, began| {
                            let _ = tx.send((app.id, began));
                        },
                    ));
                } else if !enabled {
                    if let Some(watch) = c.watch.take() {
                        watch.stop();
                    }
                }
            }
            // 2. What the watcher saw, and the offers' own clock.
            let actions = {
                let mut c = ctl.borrow_mut();
                let mut queue = Queue::default();
                let now = c.began.elapsed().as_secs_f64();
                let recording = meeting_client::recording();
                if c.was_recording && !recording {
                    c.offers.recording_stopped();
                }
                c.was_recording = recording;
                let mut seen = Vec::new();
                while let Ok(event) = c.events.try_recv() {
                    seen.push(event);
                }
                for (id, began) in seen {
                    let Some(app) = app_by_id(id) else { continue };
                    if began {
                        c.offers.call_started(&mut queue, now, enabled, recording, id, app.name);
                    } else {
                        c.offers.call_ended(&mut queue, now, id);
                    }
                }
                c.offers.tick(&mut queue, now);
                let presses: Vec<Press> = std::mem::take(&mut *c.presses.borrow_mut());
                for press in presses {
                    match (press, c.current.clone()) {
                        (Press::NotNow, _) => {
                            c.offers.declined(&mut queue, now);
                            queue.0.push(Action::Close);
                            c.current = None;
                        }
                        (Press::Record, Some(id)) => {
                            if c.offers.showing().is_some() {
                                c.offers.accepted(&mut queue);
                            } else {
                                // The notice was confirmed: the offer is gone already, so this is the same start again.
                                setup.settings.update(|s| s.meeting_consent_shown = true);
                                queue.0.push(Action::Start(id));
                            }
                        }
                        (Press::Use(source), Some(id)) => queue.0.push(Action::Start(format!("{id}\u{1}{}", source_key(source)))),
                        _ => {}
                    }
                }
                queue.0
            };
            // 3. Apply them.
            for action in actions {
                match action {
                    Action::Show(id, name) => {
                        let shown = cx.update(|cx| state.read(cx).pet_shown);
                        if shown {
                            ctl.borrow_mut().current = Some(id);
                            let pet = pet_bounds(&cx, &windows);
                            cx.update(|cx| show(cx, &ctl, pet, Card::Offer { app_name: name }));
                            quick = true;
                        } else {
                            // The pet window is hidden, so there is nothing to put a card beside.
                            notifier.show("ironpet", &format!("{} Press Start meeting transcript in Settings, Meetings to record it.", offer_text(&name)));
                        }
                    }
                    Action::Close => {
                        let slot = ctl.borrow().slot.clone();
                        cx.update(|cx| view::close(cx, &slot));
                    }
                    Action::Start(spec) => {
                        let (id, choice) = split_spec(&spec);
                        let outcome = begin(&cx, &setup, &id, choice).await;
                        let pet = pet_bounds(&cx, &windows);
                        let card = match outcome {
                            Outcome::Started => {
                                let slot = ctl.borrow().slot.clone();
                                cx.update(|cx| view::close(cx, &slot));
                                ctl.borrow_mut().current = None;
                                continue;
                            }
                            Outcome::NeedsConsent => {
                                ctl.borrow_mut().offers.recording_stopped();
                                Card::Consent { app_name: app_by_id(&id).map(|a| a.name.to_string()).unwrap_or_default() }
                            }
                            Outcome::Choose { line, offers } => {
                                ctl.borrow_mut().offers.recording_stopped();
                                Card::Choose { line, offers }
                            }
                            Outcome::Failed(text) => {
                                ctl.borrow_mut().offers.recording_stopped();
                                Card::Choose { line: text, offers: Vec::new() }
                            }
                        };
                        ctl.borrow_mut().current = Some(id);
                        cx.update(|cx| show(cx, &ctl, pet, card));
                        quick = true;
                    }
                }
            }
        }
        let busy = ctl.borrow().slot.borrow().is_some();
        cx.background_executor().timer(if quick || busy { Duration::from_millis(250) } else { Duration::from_secs(1) }).await;
    })
    .detach();
}

fn source_key(source: Source) -> &'static str {
    match source {
        Source::App => "app",
        Source::AllSystemAudio => "all",
        Source::Microphone => "mic",
    }
}

fn split_spec(spec: &str) -> (String, Option<Source>) {
    match spec.split_once('\u{1}') {
        Some((id, "all")) => (id.to_string(), Some(Source::AllSystemAudio)),
        Some((id, "mic")) => (id.to_string(), Some(Source::Microphone)),
        Some((id, _)) => (id.to_string(), None),
        None => (spec.to_string(), None),
    }
}

fn show(cx: &mut App, ctl: &Rc<RefCell<Ctl>>, pet: Option<gpui::Bounds<gpui::Pixels>>, card: Card) {
    let (slot, presses) = {
        let c = ctl.borrow();
        (c.slot.clone(), c.presses.clone())
    };
    view::show(cx, &slot, pet, card, move |press, _, _| presses.borrow_mut().push(press));
}

fn pet_bounds(cx: &gpui::AsyncApp, windows: &Rc<RefCell<Windows>>) -> Option<gpui::Bounds<gpui::Pixels>> {
    let handle = windows.borrow().pet?;
    cx.update(|cx| handle.update(cx, |_, window, _| window.bounds()).ok())
}

/// Starts the recording for `id` through the same decision as the Start button: who records, the notice, then the devices.
async fn begin(cx: &gpui::AsyncApp, setup: &crate::state::Setup, id: &str, choice: Option<Source>) -> Outcome {
    let setup = setup.clone();
    let id = id.to_string();
    cx.background_executor()
        .spawn(async move {
            let Some(key) = ironpet_shell_core::device_tools::service::global().pairing_key() else {
                return Outcome::Failed("There is no pairing to record for.".into());
            };
            let live = setup.client.meeting_live().ok();
            let switch_on = ironpet_shell_core::pairing::PairingStore::default_path()
                .and_then(|path| path.parent().map(|p| switch_store(p).is_on(&key)))
                .unwrap_or(false);
            let found = route(RouteInputs {
                same_computer: setup.same_computer(),
                server_records_itself: false,
                switch_on,
                server_state_known: live.is_some(),
                server_takes_tracks: live.as_ref().is_some_and(|l| l.client_recording),
            });
            let shown = setup.settings.load().meeting_consent_shown;
            match press_start(found, &setup.host_name, shown) {
                StartPress::Refuse(text) => Outcome::Failed(text),
                StartPress::NeedsConsent => Outcome::NeedsConsent,
                StartPress::Start(_) => {
                    let request = Start {
                        client: setup.client.clone(),
                        key,
                        server_name: setup.host_name.clone(),
                        app: Some(id),
                        running: meeting_client::running_apps(),
                        choice,
                    };
                    match meeting_client::start(request) {
                        Ok(()) => Outcome::Started,
                        Err(StartError::Choose { line, offers }) => Outcome::Choose { line, offers },
                        Err(StartError::Message(text)) => Outcome::Failed(text),
                    }
                }
            }
        })
        .await
}
