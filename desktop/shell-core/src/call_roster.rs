//! What one read of a call window shows, and who it says is speaking. Pure logic: the readers of the accessibility trees (UI Automation
//! on Windows, AT-SPI on Linux) live in the app and hand over `CallNode` trees. Ported from the Mac's `CallRoster.swift` and
//! `SpeakerTimeline.swift`, with the same rules, so a call is named the same way on every system.

use std::collections::BTreeSet;

/// One element of a call window's accessibility tree, reduced to what the parsers read. The readers map the system's role names to the
/// ones the parsers use: `Window`, `Group`, `MenuItem`, `StaticText`, `WebArea`.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct CallNode {
    pub role: String,
    pub title: Option<String>,
    pub value: Option<String>,
    /// The web page's CSS classes for the element, kept only for the groups inside a tile.
    pub dom_classes: Vec<String>,
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
    pub children: Vec<CallNode>,
}

impl CallNode {
    pub fn new(role: &str) -> Self {
        CallNode { role: role.into(), ..Default::default() }
    }

    pub fn frame(&self) -> CallFrame {
        CallFrame { x: self.x, y: self.y, width: self.width, height: self.height }
    }

    pub fn has_class(&self, class: &str) -> bool {
        self.dom_classes.iter().any(|c| c == class)
    }

    /// Whether this node or one below it passes `test`.
    pub fn contains(&self, test: &dyn Fn(&CallNode) -> bool) -> bool {
        test(self) || self.children.iter().any(|c| c.contains(test))
    }

    /// Calls `body` for this node and every node below it, parents first.
    pub fn visit(&self, body: &mut dyn FnMut(&CallNode)) {
        body(self);
        for child in &self.children {
            child.visit(body);
        }
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct CallFrame {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl CallFrame {
    pub fn area(&self) -> f64 {
        self.width * self.height
    }
}

/// One participant tile of a call window. The name is exactly what the app shows: no case or diacritic folding.
#[derive(Debug, Clone, PartialEq)]
pub struct CallTile {
    pub name: String,
    pub mic_on: bool,
    pub frame: CallFrame,
}

/// What one read of a call window shows: the tiles and who the local user is. It keeps names, microphone state and tile sizes only.
#[derive(Debug, Clone, PartialEq)]
pub struct CallRoster {
    pub tiles: Vec<CallTile>,
    /// The name the app shows for the user of this computer. None when the window does not say.
    pub local_name: Option<String>,
    pub window_frame: Option<CallFrame>,
    /// The names of the tiles the app marks as speaking, for an app that marks the speaker (Teams, Google Meet).
    pub marked_speakers: Option<Vec<String>>,
}

impl CallRoster {
    /// The one remote participant the window clearly shows as speaking, or None. None whenever the window is ambiguous.
    pub fn active_speaker(&self) -> Option<String> {
        if let Some(marked) = &self.marked_speakers {
            // One marked person who is not the user. Two different people marked, or none, name no one.
            let local = self.local_name.as_ref()?;
            let names: BTreeSet<&String> = marked.iter().collect();
            if self.tiles.is_empty() || names.len() != 1 {
                return None;
            }
            let name = names.into_iter().next()?;
            return (name != local).then(|| name.clone());
        }
        // An app that marks nobody (Zoom) names no one on these systems: its speaker frame needs a picture of the screen.
        None
    }
}

/// Who a call app showed as speaking, second by second, in seconds from the start of the meeting. It keeps names and times only.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct SpeakerTimeline {
    samples: Vec<(f64, Option<String>)>,
}

impl SpeakerTimeline {
    /// A sample says who was shown at its time, until the next sample or this long, whichever comes first. A longer gap is time the
    /// window could not be read.
    pub const SAMPLE_LIFE: f64 = 2.0;

    pub fn new() -> Self {
        Self::default()
    }

    /// Adds a sample. `name` is None when no one clearly speaks or the window could not be read. A sample not later than the last is
    /// dropped.
    pub fn record(&mut self, time: f64, speaker: Option<&str>) {
        if self.samples.last().is_some_and(|(last, _)| time <= *last) {
            return;
        }
        self.samples.push((time, speaker.map(str::to_string)));
    }

    pub fn len(&self) -> usize {
        self.samples.len()
    }

    pub fn is_empty(&self) -> bool {
        self.samples.is_empty()
    }

    /// The samples as the body of `complete`: `[{"t": seconds, "name": "..."}]`, without the samples that show nobody.
    pub fn to_wire(&self) -> Vec<(f64, String)> {
        self.samples.iter().filter_map(|(t, n)| n.clone().map(|n| (*t, n))).collect()
    }

    /// Seconds each name was shown between `start` and `end`.
    pub fn seconds(&self, start: f64, end: f64) -> Vec<(String, f64)> {
        let mut result: Vec<(String, f64)> = Vec::new();
        for (index, (time, name)) in self.samples.iter().enumerate() {
            let Some(name) = name else { continue };
            let next = self.samples.get(index + 1).map_or(f64::INFINITY, |s| s.0);
            let until = next.min(time + Self::SAMPLE_LIFE);
            let overlap = until.min(end) - time.max(start);
            if overlap > 0.0 {
                match result.iter_mut().find(|(n, _)| n == name) {
                    Some(entry) => entry.1 += overlap,
                    None => result.push((name.clone(), overlap)),
                }
            }
        }
        result
    }
}

/// Picks the call participant a voice belongs to, from when the voice spoke and who the call app showed at those times.
pub struct CallVoiceNaming;

impl CallVoiceNaming {
    /// A name needs at least this many seconds of evidence.
    pub const MINIMUM_SECONDS: f64 = 2.0;

    /// The name shown for more than half of the voice's speaking time, or None. Time with no clear speaker counts against every name.
    pub fn name(turns: &[(f64, f64)], timeline: &SpeakerTimeline) -> Option<String> {
        let total: f64 = turns.iter().map(|(a, b)| b - a).sum();
        if total <= 0.0 {
            return None;
        }
        let mut shown: Vec<(String, f64)> = Vec::new();
        for (start, end) in turns {
            for (name, seconds) in timeline.seconds(*start, *end) {
                match shown.iter_mut().find(|(n, _)| *n == name) {
                    Some(entry) => entry.1 += seconds,
                    None => shown.push((name, seconds)),
                }
            }
        }
        let best = shown.into_iter().max_by(|a, b| a.1.total_cmp(&b.1))?;
        (best.1 >= Self::MINIMUM_SECONDS && best.1 > total / 2.0).then_some(best.0)
    }
}
