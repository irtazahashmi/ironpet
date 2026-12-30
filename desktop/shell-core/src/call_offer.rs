//! The offer to record a call (S2). It decides when to ask and never records: the person's click does, through `OfferHost`.
//!
//! One offer shows at a time. Declining, or no answer for 60 seconds, closes it and records nothing: no capture opens and no chunk or
//! folder is made. That call is not offered again until its app has let go of the microphone. A second call app that starts while an
//! offer shows waits, and gets its own offer when the first closes, if its call still runs.

use std::collections::BTreeSet;

/// How long an offer stays up with no answer.
pub const OFFER_TIMEOUT_SECS: f64 = 60.0;

/// What the offer does in the world. The app shows a bubble beside the pet, and a system notification only when the pet window is
/// hidden. `start_recording` is the only call that records.
pub trait OfferHost {
    fn show(&mut self, app_id: &str, app_name: &str);
    fn close(&mut self);
    fn start_recording(&mut self, app_id: &str);
}

#[derive(Debug, Clone, PartialEq)]
struct Showing {
    id: String,
    since: f64,
}

#[derive(Debug, Default)]
pub struct CallOffers {
    showing: Option<Showing>,
    /// Calls that began while another offer showed, in order, with their names.
    waiting: Vec<(String, String)>,
    /// Calls the person declined or ignored. Cleared when the app lets go of the microphone.
    snoozed: BTreeSet<String>,
    /// The app whose call is being recorded.
    recording: Option<String>,
}

impl CallOffers {
    pub fn new() -> Self {
        Self::default()
    }

    /// The app of the offer that shows now.
    pub fn showing(&self) -> Option<&str> {
        self.showing.as_ref().map(|s| s.id.as_str())
    }

    /// A call app took the microphone. `enabled` is Meetings on and "Offer to record calls" on. `busy` is a recording being set up,
    /// recorded or sent off.
    pub fn call_started(&mut self, host: &mut dyn OfferHost, now: f64, enabled: bool, busy: bool, id: &str, name: &str) {
        if !enabled || busy || self.recording.is_some() || self.snoozed.contains(id) {
            return;
        }
        if self.showing.as_ref().is_some_and(|s| s.id == id) || self.waiting.iter().any(|(w, _)| w == id) {
            return;
        }
        if self.showing.is_some() {
            self.waiting.push((id.into(), name.into()));
            return;
        }
        self.show(host, now, id, name);
    }

    /// The app let go of the microphone.
    pub fn call_ended(&mut self, host: &mut dyn OfferHost, now: f64, id: &str) {
        self.snoozed.remove(id);
        self.waiting.retain(|(w, _)| w != id);
        if self.recording.as_deref() == Some(id) {
            self.recording = None;
        }
        if self.showing.as_ref().is_some_and(|s| s.id == id) {
            self.showing = None;
            host.close();
            self.show_next(host, now);
        }
    }

    /// The person pressed Record.
    pub fn accepted(&mut self, host: &mut dyn OfferHost) {
        let Some(offer) = self.showing.take() else { return };
        host.close();
        self.waiting.clear();
        self.recording = Some(offer.id.clone());
        host.start_recording(&offer.id);
    }

    /// The person pressed Not now, or closed the offer.
    pub fn declined(&mut self, host: &mut dyn OfferHost, now: f64) {
        let Some(offer) = self.showing.take() else { return };
        self.snoozed.insert(offer.id);
        host.close();
        self.show_next(host, now);
    }

    /// Call about once a second while an offer shows. Closes an offer nobody answered.
    pub fn tick(&mut self, host: &mut dyn OfferHost, now: f64) {
        if self.showing.as_ref().is_some_and(|s| now - s.since >= OFFER_TIMEOUT_SECS) {
            self.declined(host, now);
        }
    }

    /// The recording ended or never began, so a later call may be offered.
    pub fn recording_stopped(&mut self) {
        self.recording = None;
    }

    fn show(&mut self, host: &mut dyn OfferHost, now: f64, id: &str, name: &str) {
        self.showing = Some(Showing { id: id.into(), since: now });
        host.show(id, name);
    }

    fn show_next(&mut self, host: &mut dyn OfferHost, now: f64) {
        if self.waiting.is_empty() {
            return;
        }
        let (id, name) = self.waiting.remove(0);
        self.show(host, now, &id, &name);
    }
}

/// The question on the offer, after the Mac's: "Looks like a call in Zoom. Record it?"
pub fn offer_text(app_name: &str) -> String {
    format!("Looks like a call in {app_name}. Record it?")
}
