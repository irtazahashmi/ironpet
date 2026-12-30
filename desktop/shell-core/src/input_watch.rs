//! The user's own mouse and keyboard on the computer a remote voice agent run acts on. With a server on another computer, the run
//! pauses when the user moves the mouse, clicks, scrolls or presses a key here, and stops on Esc twice, as a run on the server's own
//! computer does. The server cannot see this computer's input, so the app watches it and posts one event per change to
//! `POST /v1/desktop-agent/input`.
//!
//! This module is platform neutral. A platform hook (the Mac's event tap in the app, the Windows hook of #1306) only reports what it
//! saw as a [`Raw`] and feeds the same [`Relay`] and [`Sender`]. What leaves this computer is an event kind and, for a pointer move,
//! a distance in points. It never carries a key code but Esc, a typed character or a pointer position.

use std::sync::mpsc::{sync_channel, SyncSender, TrySendError};
use std::time::Duration;

use serde_json::json;

use crate::client::{Client, ClientError};
use crate::desktop_agent::{AgentModel, Mode};
use crate::voice_agent_here::Decision;

/// The value ironpet puts in the user-data field of every system event it posts itself, so a watch tells them from the user's. The
/// same value as `DesktopInputGuard.ownEventMarker` on the server.
pub const OWN_EVENT_MARKER: i64 = 0x4952_4F4E;

/// At most one `mouse_moved` goes out per this long. Moves in between add to the next one.
pub const MOUSE_INTERVAL: Duration = Duration::from_millis(250);

/// Two Esc presses this close together stop the run. The same as `DesktopInputGuard.doubleEscape`. The app decides it, because two
/// posts over a network can arrive further apart than this.
pub const DOUBLE_ESCAPE: Duration = Duration::from_millis(600);

/// Whether the event is one this app posted itself, from its user-data field.
pub fn is_own_event(user_data: i64) -> bool {
    user_data == OWN_EVENT_MARKER
}

/// What a platform hook saw of the user's own input.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Raw {
    /// A key press that is not Esc. The code is not kept.
    Key,
    Escape,
    MouseDown,
    Scroll,
    /// The pointer moved this many points since the last event.
    MouseMoved(f64),
}

/// What is posted. The route's `event` and `distance`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Event {
    Key,
    Escape,
    EscTwice,
    MouseDown,
    Scroll,
    MouseMoved { distance: f64 },
}

impl Event {
    /// The route's `event` value.
    pub fn name(&self) -> &'static str {
        match self {
            Event::Key => "key",
            Event::Escape => "escape",
            Event::EscTwice => "esc_twice",
            Event::MouseDown => "mouse_down",
            Event::Scroll => "scroll",
            Event::MouseMoved { .. } => "mouse_moved",
        }
    }

    /// The request body: the kind, and a distance for a pointer move only.
    pub fn body(&self) -> serde_json::Value {
        match self {
            Event::MouseMoved { distance } => json!({ "event": self.name(), "distance": distance }),
            _ => json!({ "event": self.name() }),
        }
    }
}

/// Turns what a hook saw into what is posted: drops this app's own events, posts a pointer move at most once per
/// [`MOUSE_INTERVAL`], posts a click, a key, a scroll and Esc at once, and turns two Esc presses within [`DOUBLE_ESCAPE`] into one
/// `esc_twice`. Times are on any clock that only moves forward, so a test passes its own.
#[derive(Debug, Default)]
pub struct Relay {
    last_escape: Option<Duration>,
    last_move_post: Option<Duration>,
    pending_distance: f64,
}

impl Relay {
    pub fn new() -> Self {
        Self::default()
    }

    /// `user_data` is the event's user-data field, or 0 where the platform has none.
    pub fn feed(&mut self, raw: Raw, user_data: i64, at: Duration) -> Option<Event> {
        if is_own_event(user_data) {
            return None;
        }
        match raw {
            Raw::Key => Some(Event::Key),
            Raw::MouseDown => Some(Event::MouseDown),
            Raw::Scroll => Some(Event::Scroll),
            Raw::Escape => {
                if self.last_escape.is_some_and(|before| at.saturating_sub(before) < DOUBLE_ESCAPE) {
                    self.last_escape = None;
                    Some(Event::EscTwice)
                } else {
                    self.last_escape = Some(at);
                    Some(Event::Escape)
                }
            }
            Raw::MouseMoved(distance) => {
                if distance.is_finite() && distance > 0.0 {
                    self.pending_distance += distance;
                }
                let due = self.last_move_post.is_none_or(|before| at.saturating_sub(before) >= MOUSE_INTERVAL);
                if self.pending_distance <= 0.0 || !due {
                    return None;
                }
                let travelled = std::mem::take(&mut self.pending_distance);
                self.last_move_post = Some(at);
                Some(Event::MouseMoved { distance: travelled })
            }
        }
    }

    /// The pointer travel that was held back, once [`MOUSE_INTERVAL`] has passed since the last post. A hook calls it on a timer, so the
    /// end of a quick move is not lost when no further move event comes.
    pub fn flush(&mut self, at: Duration) -> Option<Event> {
        self.feed(Raw::MouseMoved(0.0), 0, at)
    }

    /// Forgets what is in progress, when the watch stops.
    pub fn reset(&mut self) {
        *self = Self::default();
    }
}

/// Whether this computer watches its own input now. It does while the run this device owns thinks, acts, is paused or asks, or while
/// marks show, and the voice agent acts on this computer for a server elsewhere. A run of another device, no run, a server on this
/// computer and a switch that is off watch nothing.
pub fn watch_wanted(decision: Decision, model: &AgentModel) -> bool {
    decision == Decision::ThisComputer && run_is_mine(model)
}

/// Whether the view shows a run this device owns that thinks, acts, is paused or asks, or marks of it. The cheap half of
/// [`watch_wanted`]: it reads no setting.
pub fn run_is_mine(model: &AgentModel) -> bool {
    model.view().owner.as_deref() == Some("you")
        && (matches!(model.view().mode, Mode::Working | Mode::Asking | Mode::Paused) || model.ink().is_some())
}

impl Client {
    /// `POST /v1/desktop-agent/input`: what the user did here. The server answers 204 when no run of this device is on, which is no error.
    pub fn desktop_agent_input(&self, event: &Event) -> Result<(), ClientError> {
        match self.post::<serde_json::Value>("/v1/desktop-agent/input", event.body()) {
            Ok(_) | Err(ClientError::Decode(_)) => Ok(()),
            Err(error) => Err(error),
        }
    }
}

/// Posts events in order on one thread, so a hook never waits for the network. A full queue drops the new event.
pub struct Sender {
    queue: SyncSender<Event>,
}

impl Sender {
    /// `post` sends one event. It runs on the sender's own thread, which ends when the sender is dropped.
    pub fn start(mut post: impl FnMut(&Event) + Send + 'static) -> Sender {
        let (queue, events) = sync_channel::<Event>(64);
        std::thread::Builder::new()
            .name("input-watch-sender".into())
            .spawn(move || {
                while let Ok(event) = events.recv() {
                    post(&event);
                }
            })
            .ok();
        Sender { queue }
    }

    /// A sender that posts to the paired server.
    pub fn to_server(client: std::sync::Arc<Client>) -> Sender {
        Sender::start(move |event| {
            let _ = client.desktop_agent_input(event);
        })
    }

    pub fn send(&self, event: Event) {
        match self.queue.try_send(event) {
            Ok(()) | Err(TrySendError::Full(_)) | Err(TrySendError::Disconnected(_)) => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::desktop_agent::View;

    fn at(ms: u64) -> Duration {
        Duration::from_millis(ms)
    }

    fn model(json: &str) -> AgentModel {
        let mut model = AgentModel::new();
        model.apply(serde_json::from_str::<View>(json).unwrap());
        model
    }

    // S1 and S7: the right event for each input.

    #[test]
    fn a_click_a_key_a_scroll_and_escape_post_at_once() {
        let mut relay = Relay::new();
        assert_eq!(relay.feed(Raw::MouseDown, 0, at(0)), Some(Event::MouseDown));
        assert_eq!(relay.feed(Raw::MouseDown, 0, at(1)), Some(Event::MouseDown), "no debounce on a click");
        assert_eq!(relay.feed(Raw::Key, 0, at(2)), Some(Event::Key));
        assert_eq!(relay.feed(Raw::Scroll, 0, at(3)), Some(Event::Scroll));
        assert_eq!(relay.feed(Raw::Escape, 0, at(4)), Some(Event::Escape));
    }

    #[test]
    fn a_burst_of_pointer_moves_posts_once_per_250_ms_and_the_rest_adds_up() {
        let mut relay = Relay::new();
        assert_eq!(relay.feed(Raw::MouseMoved(10.0), 0, at(0)), Some(Event::MouseMoved { distance: 10.0 }));
        for ms in (10..250).step_by(10) {
            assert_eq!(relay.feed(Raw::MouseMoved(2.0), 0, at(ms)), None, "{ms} ms");
        }
        // 24 moves of 2 points were held back.
        assert_eq!(relay.feed(Raw::MouseMoved(2.0), 0, at(250)), Some(Event::MouseMoved { distance: 50.0 }));
        assert_eq!(relay.feed(Raw::MouseMoved(5.0), 0, at(300)), None);
        assert_eq!(relay.feed(Raw::MouseMoved(5.0), 0, at(499)), None);
        assert_eq!(relay.feed(Raw::MouseMoved(5.0), 0, at(500)), Some(Event::MouseMoved { distance: 15.0 }));
    }

    #[test]
    fn the_end_of_a_quick_move_is_posted_by_the_flush() {
        let mut relay = Relay::new();
        assert_eq!(relay.feed(Raw::MouseMoved(5.0), 0, at(0)), Some(Event::MouseMoved { distance: 5.0 }));
        assert_eq!(relay.feed(Raw::MouseMoved(60.0), 0, at(100)), None, "held back");
        assert_eq!(relay.flush(at(200)), None, "not due yet");
        assert_eq!(relay.flush(at(250)), Some(Event::MouseMoved { distance: 60.0 }));
        assert_eq!(relay.flush(at(900)), None, "nothing left to post");
    }

    #[test]
    fn a_move_of_nothing_posts_nothing() {
        let mut relay = Relay::new();
        assert_eq!(relay.feed(Raw::MouseMoved(0.0), 0, at(0)), None);
        assert_eq!(relay.feed(Raw::MouseMoved(f64::NAN), 0, at(1000)), None);
        assert_eq!(relay.feed(Raw::MouseMoved(3.0), 0, at(1001)), Some(Event::MouseMoved { distance: 3.0 }));
    }

    #[test]
    fn a_click_does_not_wait_for_the_pointer_debounce() {
        let mut relay = Relay::new();
        assert!(relay.feed(Raw::MouseMoved(9.0), 0, at(0)).is_some());
        assert_eq!(relay.feed(Raw::MouseDown, 0, at(10)), Some(Event::MouseDown));
    }

    // S2: the double press.

    #[test]
    fn two_escapes_within_0_6_seconds_post_esc_twice_once() {
        let mut relay = Relay::new();
        assert_eq!(relay.feed(Raw::Escape, 0, at(1000)), Some(Event::Escape));
        assert_eq!(relay.feed(Raw::Escape, 0, at(1599)), Some(Event::EscTwice));
        // The pair is used up: the next press starts a new one.
        assert_eq!(relay.feed(Raw::Escape, 0, at(1600)), Some(Event::Escape));
    }

    #[test]
    fn two_escapes_further_apart_are_two_single_presses() {
        let mut relay = Relay::new();
        assert_eq!(relay.feed(Raw::Escape, 0, at(0)), Some(Event::Escape));
        assert_eq!(relay.feed(Raw::Escape, 0, at(600)), Some(Event::Escape));
        assert_eq!(relay.feed(Raw::Escape, 0, at(1200)), Some(Event::Escape));
    }

    #[test]
    fn a_reset_forgets_the_first_escape() {
        let mut relay = Relay::new();
        relay.feed(Raw::Escape, 0, at(0));
        relay.reset();
        assert_eq!(relay.feed(Raw::Escape, 0, at(100)), Some(Event::Escape));
    }

    // S3: the app's own events.

    #[test]
    fn an_event_the_app_posted_itself_is_dropped() {
        let mut relay = Relay::new();
        for raw in [Raw::Key, Raw::Escape, Raw::MouseDown, Raw::Scroll, Raw::MouseMoved(80.0)] {
            assert_eq!(relay.feed(raw, OWN_EVENT_MARKER, at(0)), None, "{raw:?}");
        }
        assert_eq!(relay.feed(Raw::MouseMoved(80.0), 7, at(1)), Some(Event::MouseMoved { distance: 80.0 }), "another value is the user's");
        assert_eq!(OWN_EVENT_MARKER, 0x4952_4F4E);
    }

    #[test]
    fn an_own_escape_does_not_count_towards_a_double_press() {
        let mut relay = Relay::new();
        relay.feed(Raw::Escape, OWN_EVENT_MARKER, at(0));
        assert_eq!(relay.feed(Raw::Escape, 0, at(100)), Some(Event::Escape));
    }

    // What leaves the computer.

    #[test]
    fn the_body_has_the_kind_and_for_a_move_a_distance_and_nothing_else() {
        assert_eq!(Event::Key.body(), json!({ "event": "key" }));
        assert_eq!(Event::Escape.body(), json!({ "event": "escape" }));
        assert_eq!(Event::EscTwice.body(), json!({ "event": "esc_twice" }));
        assert_eq!(Event::MouseDown.body(), json!({ "event": "mouse_down" }));
        assert_eq!(Event::Scroll.body(), json!({ "event": "scroll" }));
        assert_eq!(Event::MouseMoved { distance: 12.5 }.body(), json!({ "event": "mouse_moved", "distance": 12.5 }));
    }

    // S6: when the watch is on.

    #[test]
    fn the_watch_is_on_only_for_a_run_this_device_owns_while_it_works_asks_is_paused_or_shows_marks() {
        let on = Decision::ThisComputer;
        for mode in ["working", "asking", "paused"] {
            assert!(watch_wanted(on, &model(&format!(r#"{{"mode":"{mode}","owner":"you"}}"#))), "{mode}");
        }
        assert!(watch_wanted(on, &model(r#"{"mode":"idle","owner":"you","ink":{"id":1,"shapes":[],"message":"Here"}}"#)), "marks show");
        for mode in ["idle", "listening", "finished", "failed"] {
            assert!(!watch_wanted(on, &model(&format!(r#"{{"mode":"{mode}","owner":"you"}}"#))), "{mode} watches nothing");
        }
    }

    #[test]
    fn another_devices_run_no_owner_and_the_other_decisions_watch_nothing() {
        let working = r#"{"mode":"working","owner":"you"}"#;
        assert!(!watch_wanted(Decision::Server, &model(working)), "the server is on this computer");
        assert!(!watch_wanted(Decision::VoiceSwitchOff, &model(working)));
        assert!(!watch_wanted(Decision::DesktopControlOff, &model(working)));
        assert!(!watch_wanted(Decision::ThisComputer, &model(r#"{"mode":"working","owner":"other"}"#)));
        assert!(!watch_wanted(Decision::ThisComputer, &model(r#"{"mode":"working"}"#)), "a server that names no owner");
        // A run of another device is blanked before it reaches the model.
        let other: View = serde_json::from_str(r#"{"mode":"working","owner":"other"}"#).unwrap();
        assert!(!watch_wanted(Decision::ThisComputer, &model_of(other.for_this_computer())));
        assert!(!watch_wanted(Decision::ThisComputer, &AgentModel::new()));
    }

    fn model_of(view: View) -> AgentModel {
        let mut model = AgentModel::new();
        model.apply(view);
        model
    }

    // The sender and the call.

    #[test]
    fn the_sender_posts_in_order_on_its_own_thread() {
        let (tx, rx) = std::sync::mpsc::channel();
        let sender = Sender::start(move |event| tx.send(*event).unwrap());
        for event in [Event::Key, Event::MouseDown, Event::EscTwice] {
            sender.send(event);
        }
        let got: Vec<Event> = (0..3).map(|_| rx.recv_timeout(Duration::from_secs(2)).unwrap()).collect();
        assert_eq!(got, vec![Event::Key, Event::MouseDown, Event::EscTwice]);
    }

    #[test]
    fn the_call_posts_the_route_with_the_body_and_takes_a_204() {
        use crate::client::fake::serve;
        let fake = serve(vec![(200, r#"{"accepted":true}"#), (204, "")]);
        let client = Client::new(&fake.url, Some("t".into()));
        client.desktop_agent_input(&Event::MouseMoved { distance: 9.0 }).unwrap();
        client.desktop_agent_input(&Event::Key).unwrap();
        let seen = fake.seen.lock().unwrap();
        assert!(seen[0].line.starts_with("POST /v1/desktop-agent/input"), "{}", seen[0].line);
        assert!(seen[0].body.contains(r#""event":"mouse_moved""#) && seen[0].body.contains(r#""distance":9.0"#), "{}", seen[0].body);
        assert!(seen[1].body.contains(r#""event":"key""#), "{}", seen[1].body);
    }
}
